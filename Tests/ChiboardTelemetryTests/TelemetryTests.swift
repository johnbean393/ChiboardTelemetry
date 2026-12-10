import Foundation
import os
import XCTest
@testable import ChiboardTelemetry

final class TelemetryTests: XCTestCase {
    func testUnsetConsentIsOffAndDoesNotCreateIdentifier() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        let backendCreations = OSAllocatedUnfairLock(initialState: 0)
        let client = TelemetryClient(
            consentStore: fixture.store,
            bundle: Bundle(for: TelemetryTests.self),
            processEnvironment: [
                "CHIBOARD_TELEMETRY_TEST_OVERRIDE": "1",
                "CHIBOARD_TELEMETRY_COLLECTOR_URL": "https://collector.example.invalid/events",
            ],
            now: { Date() },
            backendFactory: {
                backendCreations.withLock { $0 += 1 }
                return RecordingTelemetryBackend()
            }
        )

        XCTAssertEqual(fixture.store.state, .unset)
        XCTAssertFalse(fixture.store.state.permitsCollection)
        XCTAssertNil(fixture.store.installationIDCreatingIfNeeded())
        XCTAssertNil(fixture.installationID)
        client.start(role: .engine)
        client.record(.usage(.conversionsStarted))
        XCTAssertTrue(client.stop(timeout: 1))
        XCTAssertEqual(backendCreations.withLock { $0 }, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    func testConsentPersistsAndIdentifierResets() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }

        let first = try XCTUnwrap(fixture.store.setState(.enabled))
        XCTAssertEqual(fixture.store.state, .enabled)
        XCTAssertEqual(fixture.installationID, first)
        XCTAssertEqual(fixture.privacyNoticeVersion, 2)

        let reloaded = TelemetryConsentStore(
            defaults: fixture.defaults,
            cacheRootURL: fixture.cacheRoot
        )
        XCTAssertEqual(reloaded.installationIDCreatingIfNeeded(), first)

        reloaded.setState(.disabled)
        XCTAssertEqual(fixture.store.state, .disabled)
        XCTAssertNil(fixture.installationID)

        let second = try XCTUnwrap(reloaded.setState(.enabled))
        XCTAssertNotEqual(first, second)
    }

    func testDistributedOptOutStopsEveryRunningProcess() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let secondStore = TelemetryConsentStore(
            defaults: fixture.defaults,
            cacheRootURL: fixture.cacheRoot
        )
        let started = expectation(description: "both telemetry processes started")
        started.expectedFulfillmentCount = 2
        let stopped = expectation(description: "both telemetry processes stopped")
        stopped.expectedFulfillmentCount = 2
        let firstBackend = RecordingTelemetryBackend(
            onStart: { started.fulfill() },
            onStop: { stopped.fulfill() }
        )
        let secondBackend = RecordingTelemetryBackend(
            onStart: { started.fulfill() },
            onStop: { stopped.fulfill() }
        )
        let firstClient = makeEnabledClient(
            store: fixture.store,
            backend: firstBackend
        )
        let secondClient = makeEnabledClient(
            store: secondStore,
            backend: secondBackend
        )

        firstClient.start(role: .engine)
        secondClient.start(role: .shortcuts)
        wait(for: [started], timeout: 2)

        // This is a third process that changes the shared preference.
        // The two live clients must react to the distributed notification.
        fixture.store.setState(.disabled)
        wait(for: [stopped], timeout: 2)
        XCTAssertTrue(firstClient.stop(timeout: 1))
        XCTAssertTrue(secondClient.stop(timeout: 1))

        XCTAssertEqual(firstBackend.discardCount, 1)
        XCTAssertEqual(secondBackend.discardCount, 1)
        XCTAssertEqual(firstBackend.stopCount + secondBackend.stopCount, 0)
        XCTAssertNil(fixture.installationID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    func testMissingConfigurationIsANoOp() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let backendCreations = OSAllocatedUnfairLock(initialState: 0)
        let client = TelemetryClient(
            consentStore: fixture.store,
            bundle: Bundle(for: TelemetryTests.self),
            processEnvironment: ["CHIBOARD_TELEMETRY_TEST_OVERRIDE": "1"],
            now: { Date() },
            backendFactory: {
                backendCreations.withLock { $0 += 1 }
                return RecordingTelemetryBackend()
            }
        )

        client.start(role: .setup)
        XCTAssertTrue(client.stop(timeout: 1))

        XCTAssertEqual(backendCreations.withLock { $0 }, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    func testAllProcessRolesStartAndAggregateOnlyCounters() throws {
        for role in TelemetryProcessRole.allCases {
            let fixture = try makeFixture()
            defer { fixture.cleanUp() }
            fixture.store.setState(.enabled)
            let backend = RecordingTelemetryBackend()
            let client = makeEnabledClient(
                store: fixture.store,
                backend: backend,
                now: { Date(timeIntervalSince1970: 10_000) }
            )

            client.start(role: role)
            client.record(.usage(.conversionsStarted, count: 2))
            client.record(.usage(.candidateRequests))
            XCTAssertTrue(client.stop(timeout: 1))

            XCTAssertEqual(backend.configurations.map(\.role), [role])
            let siblings: [TelemetryProcessRole] = role == .engine ? [.setup, .shortcuts] : []
            XCTAssertEqual(backend.configurations.map(\.siblingCacheURLs), [siblings.map(fixture.store.cacheURL(for:))])
            XCTAssertEqual(backend.records.count, 1)
            XCTAssertEqual(backend.records.first?.name, .usageSummary)
            XCTAssertEqual(backend.value(for: .conversionsStarted), "2")
            XCTAssertEqual(backend.value(for: .candidateRequests), "1")
            XCTAssertEqual(backend.stopCount, 1)
        }
    }

    func testOptOutStopsBackendBeforePurgingIdentifierAndCache() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let cache = fixture.store.cacheURL(for: .engine)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("queued".utf8).write(to: cache.appendingPathComponent("report"))
        let backend = RecordingTelemetryBackend()
        let client = makeEnabledClient(store: fixture.store, backend: backend)

        client.start(role: .engine)
        client.record(.usage(.conversionsStarted))
        client.setConsent(.disabled)
        XCTAssertTrue(client.stop(timeout: 1))

        // After the user withdraws consent, nothing more goes, not even the queue.
        XCTAssertEqual(backend.discardCount, 1)
        XCTAssertEqual(backend.stopCount, 0)
        XCTAssertEqual(backend.flushCount, 0)
        XCTAssertTrue(backend.records.isEmpty)
        XCTAssertEqual(fixture.store.state, .disabled)
        XCTAssertNil(fixture.installationID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheRoot.path))
    }

    func testShutdownWaitIsBounded() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let backend = RecordingTelemetryBackend(stopDelay: 0.15)
        let client = makeEnabledClient(store: fixture.store, backend: backend)
        client.start(role: .shortcuts)
        client.record(.usage(.shortcutAttempts))

        let started = Date()
        XCTAssertFalse(client.stop(timeout: 0.01))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1)
        XCTAssertTrue(client.stop(timeout: 1))
    }

    /// A short-lived process, such as Setup, sends a record immediately.
    /// The next regular flush is half an hour later, and the process can end before it.
    func testDiscreteEventsAreSentAtOnce() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let backend = RecordingTelemetryBackend()
        let flushed = expectation(description: "flushed after the milestone")
        flushed.assertForOverFulfill = false
        let client = makeEnabledClient(store: fixture.store, backend: backend)
        client.start(role: .setup)
        client.record(.usage(.shortcutAttempts))
        backend.onFlush = { flushed.fulfill() }
        client.record(.setupMilestone(.modelReady, result: .success))
        wait(for: [flushed], timeout: 1)
        XCTAssertEqual(backend.calls, ["report", "flush"], "a counter waits for the summary; a milestone goes at once")
        backend.onFlush = nil
        XCTAssertTrue(client.stop(timeout: 1))
    }

    func testShutdownWaitsForUploadsWithinItsTimeout() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let backend = RecordingTelemetryBackend()
        let client = makeEnabledClient(store: fixture.store, backend: backend)
        client.start(role: .setup)
        client.record(.setupMilestone(.tutorialComplete, result: .success))
        let latest = DispatchTime.now() + 2
        XCTAssertTrue(client.stop(timeout: 2))
        XCTAssertEqual(backend.calls, ["report", "flush", "flush", "wait", "stop"])
        XCTAssertEqual(backend.uploadDeadlines.count, 1)
        XCTAssertLessThan(backend.uploadDeadlines[0], latest)
    }

    /// Sharing went off and on again before this process got the notification.
    func testANewIdentifierReplacesTheBackend() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        let first = try XCTUnwrap(fixture.installationID)
        let started = expectation(description: "first backend started")
        started.assertForOverFulfill = false
        let backend = RecordingTelemetryBackend(onStart: { started.fulfill() })
        let client = makeEnabledClient(store: fixture.store, backend: backend)
        client.start(role: .engine)
        wait(for: [started], timeout: 1)
        // A different process turned sharing off and on, which made a new identifier. This process has no notification yet.
        let second = UUID()
        fixture.defaults.set(second.uuidString.lowercased(), forKey: "telemetryInstallationID")
        client.start(role: .engine)
        XCTAssertTrue(client.stop(timeout: 1))
        XCTAssertEqual(backend.configurations.map(\.installationID), [first, second])
        XCTAssertEqual(backend.discardCount, 1)
    }

    func testSerializedEventSnapshots() throws {
        let context = TelemetryRecordContext(
            role: .engine,
            release: "1.2.3+45",
            macOSVersion: "14.6",
            environment: .production
        )
        let usage = TelemetryRecordFactory.make(
            event: .usageSummary(
                .init(
                    windowSeconds: 1_800,
                    conversionsStarted: 12,
                    conversionsApplied: 7,
                    conversionsFailed: 2,
                    conversionsRejected: 1,
                    conversionsStale: 4,
                    candidateRequests: 3,
                    candidateApplies: 2,
                    shortcutAttempts: 5,
                    shortcutSuccesses: 4
                )),
            context: context
        )
        XCTAssertEqual(
            usage.canonicalJSON,
            try fixtureJSON(named: "usage-summary")
        )

        let model = TelemetryRecordFactory.make(
            event: .modelLoadResult(
                success: false,
                backend: .metal,
                loadMilliseconds: 321,
                errorCode: .engineLoadFailed
            ),
            context: context
        )
        XCTAssertEqual(
            model.canonicalJSON,
            try fixtureJSON(named: "model-load-result")
        )

        let setup = TelemetryRecordFactory.make(
            event: .setupMilestone(.inputSourceEnabled, result: .success),
            context: context
        )
        XCTAssertEqual(
            setup.canonicalJSON,
            try fixtureJSON(named: "setup-milestone")
        )

        let crash = TelemetryRecord(
            name: .crash,
            fields: [
                .init(key: .schemaVersion, value: "3"),
                .init(key: .processRole, value: "engine"),
                .init(key: .release, value: "1.2.3+45"),
                .init(key: .macOSVersion, value: "14.6"),
                .init(key: .environment, value: "prod"),
                .init(key: .crashID, value: "123e4567-e89b-42d3-a456-426614174000"),
                .init(key: .signalName, value: "SIGABRT"),
                .init(key: .signalCode, value: "0"),
                .init(key: .rawSignature, value: String(repeating: "0", count: 64)),
                .init(key: .frameCount, value: "1"),
                .init(
                    key: .frames,
                    value: #"[{"image_kind":"app","image_offset":4096,"image_uuid":"123e4567-e89b-42d3-a456-426614174000"}]"#
                ),
            ])
        XCTAssertEqual(crash.canonicalJSON, try fixtureJSON(named: "crash"))

        let terms = TelemetryRecordFactory.make(
            event: .termSummary(
                .init([
                    .termsManualChinese: 1, .termsLearnedChinese: 3, .suggestionsPending: 1, .suggestionsAccepted: 3,
                    .suggestionsDismissed: 2, .termLength2: 3, .termLength3: 1, .termSyllables2: 3, .termSyllables3: 1,
                    .keyFormFullPinyin: 2, .keyFormInitials: 1, .keyFormUnknown: 1, .examplesPerTerm0: 1, .examplesPerTerm2: 3,
                    .exampleLength1To10: 4, .exampleLength11To20: 2, .snapshotEntries: 4, .snapshotTokensBucket: 1,
                    .correctionsCandidateChoice: 5, .correctionsReconversion: 1, .correctionsRetype: 2, .suggestionsCreated: 1,
                    .suggestionAccepts: 1, .suggestionDismissals: 1, .termDeletes: 1, .deleteAge8To30Days: 1, .fireKeyMatches: 9,
                    .fireAlreadyCorrect: 7, .fireMissed: 2, .snapshotBuilds: 6, .snapshotChanges: 2,
                ])), context: context)
        XCTAssertEqual(terms.canonicalJSON, try fixtureJSON(named: "term-summary"))
    }

    private static let dimensions = TelemetryEngineDimensions(
        modelMajor: 1, modelMinor: 2, modelRevision: 0, modelQuantization: 6, contract: 4,
        chipGeneration: 3, chipTier: .pro, memoryGigabytes: 36)

    private static let context = TelemetryRecordContext(
        role: .engine, release: "1.2.3+45", macOSVersion: "14.6", environment: .production)

    /// One record of each schema 3 event, with a few fields set.
    private static var summaryRecords: [(name: String, record: TelemetryRecord)] {
        let typing = TelemetryTypingSummary(
            counts: .init([
                .lines: 120, .commitReturn: 80, .commitKey: 30, .commitClick: 10, .charsHan: 1_400, .charsLatin: 60,
                .keysTyped: 3_900, .keysBackspace: 140, .lineChars6To10: 50, .lineChars11To20: 70, .linesCorrected: 14,
                .picksLine: 11, .picksDocument: 2, .retypes: 3, .pickRow2: 9, .pickRow3: 2, .fixDe: 2, .fixTa: 1,
                .fixWordKnown: 7, .fixWordUnknown: 3, .wordsFullPinyin: 600, .wordsInitials: 40, .keyGap100To150: 2_000,
                .contextChars101To500: 90, .linesContextNone: 5, .lookupCalls: 12, .keepsPicked: 11, .restores: 1,
                .switchedToLatin: 9,
            ]),
            appLines: [.wechat: 70, .safari: 20, .other: 30],
            correctedLines: [.chat: 9, .browser: 2, .other: 3])
        let performance = TelemetryCounts<TelemetryPerformanceMetric>([
            .convApplied: 3_100, .convStale: 420, .convCancelled: 380, .convFailed: 2, .convRejected: 6,
            .convShapePlain: 3_400, .convShapeIsland: 90, .convFailInvalidCompletion: 2, .e2e100To200: 2_000,
            .e2e200To350: 900, .e2e2000To5000: 4, .gen100To200: 2_600, .prefixReused: 3_050, .prefill1000To3000: 12,
            .tps40To80: 3_000, .promptTokens2048To4096: 2_800, .convWithScreenshot: 2_900, .keyEngineUnder5: 3_800,
            .keyEngine50To150: 3, .sessionsDiscarded: 1, .engineLaunches: 2, .watchdogRestarts: 1,
            .waiting200To350: 2_300, .waiting1000To2000: 600, .superseded0: 2_100, .superseded3To5: 700,
            .modelQueueUnder5: 2_700, .modelQueue300To1000: 40, .screen200To350: 2_500, .screen1000To2000: 30,
            .applyUnder5: 2_400, .apply50To150: 130,
        ])
        let config = TelemetryConfigSnapshot(
            region: .cn,
            values: [
                .settingConversionDelayMs: 50, .settingSwitchHUD: 1, .settingLookupCalls: 1,
                .settingTypingHistory: 1, .settingAppLanguageZh: 1, .settingFuzzyZZh: 1, .settingFuzzyNL: 1,
                .settingProfileJob: 1, .screenRecordingGranted: 1, .memoryPolicyFull: 1, .lookupToolsActive: 1,
                .visionActive: 1, .profilePrefillTps: 1_450, .profileDecodeTps: 96, .profileCandidateMs: 310,
                .poolEntriesBucket: 12_345, .installAgeDaysBucket: 45,
            ])
        let replay = TelemetryCounts<TelemetryReplayMetric>([
            .replayProtocol: 1, .replayLines: 100, .replayExact: 81, .replayChars: 1_180, .replayCharErrors: 31,
            .replayCorrectedLines: 12, .replayCorrectedExact: 5, .replayCorrectedChars: 150,
            .replayCorrectedCharErrors: 11, .replayOneCharOff: 13, .replayOtherModelLines: 40, .replayMsPerLine: 1_900,
        ])
        return [
            ("typing-summary", TelemetryRecordFactory.make(event: .typingSummary(dimensions, typing), context: context)),
            (
                "performance-summary",
                TelemetryRecordFactory.make(event: .performanceSummary(dimensions, performance), context: context)
            ),
            ("config-snapshot", TelemetryRecordFactory.make(event: .configSnapshot(dimensions, config), context: context)),
            ("replay-score", TelemetryRecordFactory.make(event: .replayScore(dimensions, replay), context: context)),
            (
                "model-download-result",
                TelemetryRecordFactory.make(
                    event: .modelDownloadResult(source: .mirror, result: .failed, seconds: 912, error: .network, background: true),
                    context: context)
            ),
            (
                "setup-milestone-documents",
                TelemetryRecordFactory.make(
                    event: .setupMilestone(.documentsComplete, result: .skipped), context: context)
            ),
        ]
    }

    func testSchema3EventSnapshots() throws {
        for (name, record) in Self.summaryRecords {
            // After an intentional change to a schema 3 event, set this to write its golden payload again for review.
            if ProcessInfo.processInfo.environment["CHIBOARD_TELEMETRY_WRITE_FIXTURES"] == "1" {
                try Data((record.canonicalJSON + "\n").utf8).write(to: fixtureURL(named: name))
            }
            XCTAssertEqual(record.canonicalJSON, try fixtureJSON(named: name), name)
        }
    }

    func testSchema3SummariesHaveExactNumericFieldSets() throws {
        let common: Set = ["event", "schema_version", "process_role", "release", "macos_version", "environment"]
        let dimensions: Set = [
            "model_major", "model_minor", "model_revision", "model_quant", "contract",
            "chip_generation", "chip_tier", "memory_gb",
        ]
        let day: Set = ["window_seconds"]
        let expected: [String: Set<String>] = [
            "typing-summary": common.union(dimensions).union(day)
                .union(TelemetryTypingMetric.allCases.map(\.rawValue))
                .union(TelemetryAppID.allCases.map(\.fieldName))
                .union(TelemetryAppCategory.allCases.map(\.fieldName)),
            "performance-summary": common.union(dimensions).union(day)
                .union(TelemetryPerformanceMetric.allCases.map(\.rawValue)),
            "config-snapshot": common.union(dimensions).union(day).union(["region"])
                .union(TelemetryConfigMetric.allCases.map(\.rawValue)),
            "replay-score": common.union(dimensions).union(TelemetryReplayMetric.allCases.map(\.rawValue)),
        ]
        let enumerated: Set = ["event", "process_role", "release", "macos_version", "environment", "chip_tier", "region"]
        for (name, record) in Self.summaryRecords {
            guard let fields = expected[name] else { continue }
            let data = try XCTUnwrap(record.canonicalJSON.data(using: .utf8))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(Set(object.keys), fields, name)
            XCTAssertEqual(object["schema_version"], "3")
            for (key, value) in object where !enumerated.contains(key) {
                XCTAssertTrue(!value.isEmpty && value.allSatisfy { $0.isASCII && $0.isNumber }, "\(name) \(key)")
            }
        }
        XCTAssertEqual(TelemetryAppID.allCases.count, 52)
        XCTAssertEqual(Set(TelemetryAppID.allCases.map(\.category)), Set(TelemetryAppCategory.allCases))
    }

    func testSchema3ValuesAreClampedToTheCollectorsBounds() {
        let dimensions = TelemetryEngineDimensions(
            modelMajor: -1, modelMinor: 200, modelRevision: 1031, modelQuantization: 7, contract: 6,
            chipGeneration: 4, chipTier: .max, memoryGigabytes: 18)
        XCTAssertEqual(dimensions.modelMajor, 0)
        XCTAssertEqual(dimensions.modelMinor, 99)
        XCTAssertEqual(dimensions.modelQuantization, 0)
        XCTAssertEqual(dimensions.contract, 0)
        // Q3_K_M, the quantization for Macs with the lowest memory bandwidth, keeps its number.
        for bits in [3, 4, 5, 6, 8] {
            XCTAssertEqual(
                TelemetryEngineDimensions(
                    modelMajor: 1, modelMinor: 2, modelRevision: 0, modelQuantization: bits, contract: 5,
                    chipGeneration: 1, chipTier: .base, memoryGigabytes: 8
                ).modelQuantization, bits)
        }
        XCTAssertEqual(dimensions.memoryGigabytes, 16)

        let counts = TelemetryCounts<TelemetryTypingMetric>([.lines: -3, .keysTyped: Int64.max])
        XCTAssertEqual(counts[.lines], 0)
        XCTAssertEqual(counts[.keysTyped], Int64(Int32.max))

        let config = TelemetryConfigSnapshot(
            region: .other,
            values: [
                .settingTraditional: 7, .settingConversionDelayMs: 900, .settingProfileJob: 5,
                .poolEntriesBucket: 999, .installAgeDaysBucket: 400,
            ])
        XCTAssertEqual(config.values[.settingTraditional], 1)
        XCTAssertEqual(config.values[.settingConversionDelayMs], 500)
        XCTAssertEqual(config.values[.settingProfileJob], 1)
        XCTAssertEqual(config.values[.poolEntriesBucket], 100)
        XCTAssertEqual(config.values[.installAgeDaysBucket], 365)

        let replay = TelemetryCounts<TelemetryReplayMetric>([.replayMsPerLine: 9_000_000, .replayProtocol: 500])
        XCTAssertEqual(replay[.replayMsPerLine], 600_000)
        XCTAssertEqual(replay[.replayProtocol], 99)

        let record = TelemetryRecordFactory.make(
            event: .modelDownloadResult(
                source: .primary, result: .success, seconds: 99_999_999, error: .none,
                background: false),
            context: Self.context)
        XCTAssertEqual(record.fields.first { $0.key == .seconds }?.value, "604800")
    }

    /// A user who opted in under the first notice sends no schema 3 events until they accept the current notice.
    func testSchema3IsSentOnlyUnderTheNoticeThatDescribesIt() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.setState(.enabled)
        fixture.defaults.set(1, forKey: "telemetryPrivacyNoticeVersion")
        XCTAssertTrue(fixture.store.needsNoticeReview)
        XCTAssertTrue(fixture.store.permits(noticeVersion: 1))
        XCTAssertFalse(fixture.store.permits(noticeVersion: 2))

        let events: [TelemetryEvent] = [
            .typingSummary(Self.dimensions, .init(counts: .init([.lines: 1]))),
            .performanceSummary(Self.dimensions, .init([.convApplied: 1])),
            .configSnapshot(Self.dimensions, .init(region: .cn, values: [:])),
            .replayScore(Self.dimensions, .init([.replayLines: 1])),
            .modelDownloadResult(source: .primary, result: .success, seconds: 1, error: .none, background: false),
            .setupMilestone(.documentsComplete, result: .success),
            .setupMilestone(.screenRecordingComplete, result: .success),
        ]
        let earlier = RecordingTelemetryBackend()
        let client = makeEnabledClient(store: fixture.store, backend: earlier)
        client.start(role: .engine)
        events.forEach(client.record)
        client.record(.termSummary(.init([.fireKeyMatches: 3])))
        client.record(.setupMilestone(.modelReady, result: .success))
        XCTAssertTrue(client.stop(timeout: 1))
        XCTAssertEqual(earlier.records.map(\.name), [.termSummary, .setupMilestone])

        let identifier = fixture.installationID
        fixture.store.acceptCurrentNotice()
        XCTAssertFalse(fixture.store.needsNoticeReview)
        XCTAssertEqual(fixture.privacyNoticeVersion, TelemetryConsentStore.currentNoticeVersion)
        XCTAssertEqual(fixture.installationID, identifier, "accepting the notice keeps the identifier")

        let current = RecordingTelemetryBackend()
        let accepted = makeEnabledClient(store: fixture.store, backend: current)
        accepted.start(role: .engine)
        events.forEach(accepted.record)
        XCTAssertTrue(accepted.stop(timeout: 1))
        XCTAssertEqual(
            current.records.map(\.name),
            [
                .typingSummary, .performanceSummary, .configSnapshot, .replayScore, .modelDownloadResult,
                .setupMilestone, .setupMilestone,
            ])
    }

    func testAcceptingTheNoticeDoesNothingWhileSharingIsOff() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        fixture.store.acceptCurrentNotice()
        XCTAssertEqual(fixture.store.state, .unset)
        XCTAssertNil(fixture.privacyNoticeVersion)
        XCTAssertFalse(fixture.store.needsNoticeReview)
        XCTAssertFalse(fixture.store.permits(noticeVersion: 1))
        fixture.store.setState(.disabled)
        fixture.store.acceptCurrentNotice()
        XCTAssertEqual(fixture.store.state, .disabled)
        XCTAssertNil(fixture.installationID)
    }

    func testTermSummaryIsNumericOnlyWithAnExactFieldSet() throws {
        let context = TelemetryRecordContext(
            role: .engine, release: "1.0+1", macOSVersion: "15.0",
            environment: .test)
        let record = TelemetryRecordFactory.make(
            event: .termSummary(.init([.fireKeyMatches: -4, .fireMissed: Int64.max, .snapshotEntries: 12])),
            context: context)
        let data = try XCTUnwrap(record.canonicalJSON.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        let common: Set = ["event", "schema_version", "process_role", "release", "macos_version", "environment"]
        XCTAssertEqual(Set(object.keys), common.union(["window_seconds"]).union(TelemetryTermMetric.allCases.map(\.rawValue)))
        XCTAssertEqual(object["event"], "term_summary")
        XCTAssertEqual(object["schema_version"], "3")
        XCTAssertEqual(object["window_seconds"], "86400")
        for metric in TelemetryTermMetric.allCases {
            let value = try XCTUnwrap(object[metric.rawValue])
            XCTAssertTrue(!value.isEmpty && value.allSatisfy(\.isASCII) && value.allSatisfy(\.isNumber), metric.rawValue)
        }
        XCTAssertEqual(object["fire_key_matches"], "0", "negative counts are clamped")
        XCTAssertEqual(object["fire_missed"], String(Int32.max), "counts stay within the collector's bound")
        XCTAssertEqual(object["snapshot_entries"], "12")
        XCTAssertEqual(TelemetryTermMetric.allCases.count, 62)
    }

    func testEventContractHasOnlyAllowlistedFieldsAndNoSensitiveNames() throws {
        let allowed = Set([
            "schema_version", "process_role", "release", "macos_version", "environment",
            "window_seconds", "conversions_started", "conversions_applied",
            "conversions_failed", "conversions_rejected", "conversions_stale",
            "candidate_requests", "candidate_applies", "shortcut_attempts",
            "shortcut_successes", "success", "backend", "load_milliseconds",
            "error_code", "milestone", "result", "event",
            "crash_id", "signal_name", "signal_code", "raw_signature",
            "frame_count", "frames",
            "model_major", "model_minor", "model_revision", "model_quant", "contract",
            "chip_generation", "chip_tier", "memory_gb", "region", "source", "seconds", "error", "background",
        ]).union(TelemetryTermMetric.allCases.map(\.rawValue))
            .union(TelemetryTypingMetric.allCases.map(\.rawValue))
            .union(TelemetryPerformanceMetric.allCases.map(\.rawValue))
            .union(TelemetryConfigMetric.allCases.map(\.rawValue))
            .union(TelemetryReplayMetric.allCases.map(\.rawValue))
            .union(TelemetryAppID.allCases.map(\.fieldName))
            .union(TelemetryAppCategory.allCases.map(\.fieldName))
        let banned = Set([
            "text", "typed_text", "pinyin", "context", "key_data", "path",
            "filename", "bundle_id", "client_bundle_id", "custom_term",
            "custom_term_id", "diagnostic", "log_message", "error_message",
            "username", "user_id", "url", "request", "response",
        ])
        let context = TelemetryRecordContext(
            role: .setup,
            release: "1.0+1",
            macOSVersion: "15.0",
            environment: .test
        )
        let records =
            [
                TelemetryRecordFactory.make(
                    event: .usageSummary(.init(conversionsStarted: 1)),
                    context: context
                ),
                TelemetryRecordFactory.make(
                    event: .modelLoadResult(
                        success: true,
                        backend: .cpu,
                        loadMilliseconds: 8,
                        errorCode: .none
                    ),
                    context: context
                ),
                TelemetryRecordFactory.make(
                    event: .setupMilestone(.tutorialComplete, result: .skipped),
                    context: context
                ),
                TelemetryRecordFactory.make(event: .termSummary(.init([.termsLearnedChinese: 2])), context: context),
            ] + Self.summaryRecords.map(\.record)

        XCTAssertEqual(
            Set(TelemetryRecordName.allCases),
            [
                .usageSummary, .modelLoadResult, .setupMilestone, .termSummary, .crash,
                .typingSummary, .performanceSummary, .configSnapshot, .replayScore, .modelDownloadResult,
            ])
        for record in records {
            let data = try XCTUnwrap(record.canonicalJSON.data(using: .utf8))
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: data) as? [String: String]
            )
            XCTAssertTrue(Set(object.keys).isSubset(of: allowed))
            XCTAssertTrue(Set(object.keys).isDisjoint(with: banned))
        }
    }

    func testReleaseAndOSValuesAreSanitized() {
        let context = TelemetryRecordContext(
            role: .setup,
            release: "secret/path",
            macOSVersion: "14.4 beta",
            environment: .test
        )
        XCTAssertEqual(context.release, "unknown")
        XCTAssertEqual(context.macOSVersion, "unknown")
    }

    func testBundledPrivacyNoticesAreLocalizedAndComplete() {
        let english = TelemetryPrivacyNotice.text(language: .english)
        let chinese = TelemetryPrivacyNotice.text(language: .simplifiedChinese)

        XCTAssertTrue(english.contains("anything you type"))
        XCTAssertTrue(english.contains("30 days"))
        XCTAssertTrue(english.contains("johnbean393@gmail.com"))
        XCTAssertTrue(chinese.contains("阿里云"))
        XCTAssertTrue(chinese.contains("输入内容"))
        XCTAssertTrue(chinese.contains("johnbean393@gmail.com"))
        XCTAssertNotNil(Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    }

    private func fixtureURL(named name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Contract/Fixtures", isDirectory: true)
            .appendingPathComponent(name)
            .appendingPathExtension("json")
    }

    private func fixtureJSON(named name: String) throws -> String {
        let data = try Data(contentsOf: fixtureURL(named: name))
        let object = try JSONSerialization.jsonObject(with: data)
        let canonical = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return try XCTUnwrap(String(data: canonical, encoding: .utf8))
    }

    private func makeEnabledClient(
        store: TelemetryConsentStore,
        backend: RecordingTelemetryBackend,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> TelemetryClient {
        TelemetryClient(
            consentStore: store,
            bundle: Bundle(for: TelemetryTests.self),
            processEnvironment: [
                "CHIBOARD_TELEMETRY_TEST_OVERRIDE": "1",
                "CHIBOARD_TELEMETRY_COLLECTOR_URL": "https://collector.example.invalid/events",
            ],
            now: now,
            backendFactory: { backend }
        )
    }

    private func makeFixture() throws -> TelemetryFixture {
        let suiteName = "com.chiboard.tests.telemetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChiboardTelemetryTests")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return TelemetryFixture(
            suiteName: suiteName,
            defaults: defaults,
            cacheRoot: root,
            store: TelemetryConsentStore(defaults: defaults, cacheRootURL: root)
        )
    }

    func testTermSummaryClampsToTheCollectorsBounds() {
        let summary = TelemetryTermSummary([
            .snapshotEntries: 65, .snapshotTokensBucket: 300, .manualAdds: -1,
            .fireMissed: Int64(Int32.max) + 1,
        ])
        XCTAssertEqual(summary[.snapshotEntries], 64)
        XCTAssertEqual(summary[.snapshotTokensBucket], 256)
        XCTAssertEqual(summary[.manualAdds], 0)
        XCTAssertEqual(summary[.fireMissed], Int64(Int32.max))
    }
}

private struct TelemetryFixture {
    let suiteName: String
    let defaults: UserDefaults
    let cacheRoot: URL
    let store: TelemetryConsentStore

    /// The pseudonymous identifier, as the store keeps it.
    var installationID: UUID? {
        defaults.string(forKey: "telemetryInstallationID").flatMap(UUID.init(uuidString:))
    }

    /// The privacy notice the user agreed to, as the store keeps it.
    var privacyNoticeVersion: Int? {
        defaults.object(forKey: "telemetryPrivacyNoticeVersion") as? Int
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: cacheRoot)
    }
}

/// The client's queue calls this backend, and the test reads it, so its record has a lock.
private final class RecordingTelemetryBackend: TelemetryBackend {
    private struct Recorded {
        var configurations: [TelemetryBackendConfiguration] = []
        var records: [TelemetryRecord] = []
        var flushCount = 0
        var stopCount = 0
        var discardCount = 0
        var calls: [String] = []
        var uploadDeadlines: [DispatchTime] = []
        var onFlush: (@Sendable () -> Void)?
    }

    private let stopDelay: TimeInterval
    private let onStart: (@Sendable () -> Void)?
    private let onStop: (@Sendable () -> Void)?
    private let recorded = OSAllocatedUnfairLock(uncheckedState: Recorded())

    var configurations: [TelemetryBackendConfiguration] { recorded.withLockUnchecked { $0.configurations } }
    var records: [TelemetryRecord] { recorded.withLockUnchecked { $0.records } }
    var flushCount: Int { recorded.withLockUnchecked { $0.flushCount } }
    var stopCount: Int { recorded.withLockUnchecked { $0.stopCount } }
    var discardCount: Int { recorded.withLockUnchecked { $0.discardCount } }
    /// The backend calls in order: "report", "flush", "wait", "stop", "discard".
    var calls: [String] { recorded.withLockUnchecked { $0.calls } }
    var uploadDeadlines: [DispatchTime] { recorded.withLockUnchecked { $0.uploadDeadlines } }
    var onFlush: (@Sendable () -> Void)? {
        get { recorded.withLockUnchecked { $0.onFlush } }
        set { recorded.withLockUnchecked { $0.onFlush = newValue } }
    }

    init(
        stopDelay: TimeInterval = 0,
        onStart: (@Sendable () -> Void)? = nil,
        onStop: (@Sendable () -> Void)? = nil
    ) {
        self.stopDelay = stopDelay
        self.onStart = onStart
        self.onStop = onStop
    }

    func start(configuration: TelemetryBackendConfiguration) -> Bool {
        recorded.withLockUnchecked { $0.configurations.append(configuration) }
        onStart?()
        return true
    }

    func report(_ record: TelemetryRecord) {
        recorded.withLockUnchecked {
            $0.records.append(record)
            $0.calls.append("report")
        }
    }

    func flush() {
        recorded.withLockUnchecked {
            $0.flushCount += 1
            $0.calls.append("flush")
        }
        onFlush?()
    }

    func stop() {
        if stopDelay > 0 { Thread.sleep(forTimeInterval: stopDelay) }
        recorded.withLockUnchecked {
            $0.stopCount += 1
            $0.calls.append("stop")
        }
        onStop?()
    }

    func discard() {
        recorded.withLockUnchecked {
            $0.discardCount += 1
            $0.calls.append("discard")
        }
        onStop?()
    }

    func waitForUploads(until deadline: DispatchTime) {
        recorded.withLockUnchecked {
            $0.uploadDeadlines.append(deadline)
            $0.calls.append("wait")
        }
    }

    func value(for key: TelemetryFieldKey) -> String? {
        records.last?.fields.first(where: { $0.key == key })?.value
    }
}

extension TelemetryRecord {
    /// The record as the contract fixtures write it: its fields and its event name, with sorted keys.
    var canonicalJSON: String {
        var object = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value) })
        object["event"] = name.rawValue
        let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
