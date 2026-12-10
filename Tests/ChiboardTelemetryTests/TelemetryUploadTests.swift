import CryptoKit
import Foundation
import os
import XCTest
@testable import ChiboardTelemetry

/// Tests the collector transport with a stub collector. No request leaves the Mac.
/// The test makes the signing key, and the Keychain does not keep it.
final class TelemetryUploadTests: XCTestCase {
    private var root: URL!
    private let installationID = UUID()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChiboardTelemetryUploadTests")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        StubCollector.reset()
    }

    override func tearDownWithError() throws {
        StubCollector.reset()
        try? FileManager.default.removeItem(at: root)
    }

    func testUploadsFinishBeforeTheWaitReturns() throws {
        StubCollector.respond = { _ in .status(202) }
        StubCollector.delay = 0.2
        let backend = try makeBackend()
        backend.report(record(.modelReady))
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(StubCollector.received.count, 1)
        XCTAssertEqual(queued(), 0, "an accepted record leaves the queue")
        backend.stop()
    }

    /// A collector that does not answer cannot delay the exit of the process for longer than the timeout.
    func testTheWaitForUploadsIsBounded() throws {
        StubCollector.respond = { _ in .status(202) }
        StubCollector.delay = 2
        let backend = try makeBackend()
        backend.report(record(.modelReady))
        backend.flush()
        waitUntil { StubCollector.received.count == 1 }
        let started = Date()
        backend.waitForUploads(until: .now() + 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        backend.discard()
    }

    /// Refused records stay in the queue for a later flush and do not delay the other records.
    /// The sort order of their files has no effect.
    func testRefusedRecordsDoNotHoldUpTheQueue() throws {
        StubCollector.respond = { event in
            event["milestone"] == TelemetrySetupMilestone.modelReady.rawValue ? .status(400) : .status(202)
        }
        let backend = try makeBackend(refusalHold: 0.5)
        for _ in 0..<5 { backend.report(record(.modelReady)) }
        backend.report(record(.tutorialComplete))
        backend.report(record(.documentsComplete))
        backend.flush()
        waitUntil { StubCollector.received.count >= 7 && self.queued() == 5 }
        backend.waitForUploads(until: .now() + 5)
        let sent = StubCollector.received.compactMap { $0["milestone"] }
        XCTAssertEqual(
            sent.filter { $0 != TelemetrySetupMilestone.modelReady.rawValue }.sorted(),
            ["documents_complete", "tutorial_complete"])
        XCTAssertEqual(sent.count, 7, "a refused record is not tried again at once")
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(StubCollector.received.count, 7, "nor at a flush before its hold ends")
        XCTAssertEqual(queued(), 5)

        // When the hold ends, a flush tries them again, and a collector that accepts them takes them.
        Thread.sleep(forTimeInterval: 0.6)
        StubCollector.respond = { _ in .status(202) }
        backend.flush()
        waitUntil { self.queued() == 0 }
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(queued(), 0)
        backend.stop()
    }

    /// Without a network, as at login before Wi-Fi connects, the queue tries again soon.
    /// It does not wait for the regular flush, which occurs each half hour.
    func testAnUnreachableCollectorIsTriedAgainSoon() throws {
        let failures = OSAllocatedUnfairLock(initialState: 1)
        StubCollector.respond = { _ in
            let fails = failures.withLock { left in
                defer { left = max(0, left - 1) }
                return left > 0
            }
            if fails {
                return .failure(URLError(.notConnectedToInternet))
            }
            return .status(202)
        }
        let backend = try makeBackend(firstRetryDelay: 0.2)
        backend.report(record(.privacyPreferenceSaved))
        backend.flush()
        waitUntil { self.queued() == 0 }
        XCTAssertEqual(StubCollector.received.count, 2)
        XCTAssertEqual(queued(), 0)
        backend.stop()
    }

    /// If the upload fails after the flush, the record must stay in the queue.
    func testAFlushDuringAnUploadKeepsTheRecord() throws {
        StubCollector.respond = { _ in .failure(URLError(.networkConnectionLost)) }
        StubCollector.delay = 0.3
        let backend = try makeBackend()
        backend.report(record(.restartComplete))
        backend.flush()
        waitUntil { StubCollector.received.count == 1 }
        backend.flush()
        XCTAssertEqual(queued(), 1)
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(StubCollector.received.count, 1, "the record is sent once at a time")
        XCTAssertEqual(queued(), 1, "a failed upload leaves the record queued")
        backend.stop()
    }

    func testARefusalIsNotRetriedSoon() throws {
        StubCollector.respond = { _ in .status(400) }
        let backend = try makeBackend(firstRetryDelay: 0.1)
        backend.report(record(.modelReady))
        backend.flush()
        waitUntil { StubCollector.received.count == 1 }
        backend.waitForUploads(until: .now() + 5)
        Thread.sleep(forTimeInterval: 0.4)
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(StubCollector.received.count, 1)
        XCTAssertEqual(queued(), 1)
        backend.stop()
    }

    func testARecordIsSignedWhenSentNotWhenQueued() throws {
        StubCollector.respond = { _ in .status(503) }
        let backend = try makeBackend(firstRetryDelay: 1.2)
        backend.report(record(.modelReady))
        backend.flush()
        waitUntil { StubCollector.received.count == 1 }
        backend.waitForUploads(until: .now() + 5)
        let queue = root.appendingPathComponent("engine/Queue")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(stored.contains("signature"), "the queue keeps the record unsigned")
        XCTAssertFalse(stored.contains("public_key"))

        // The retry, one second or more later, signs it again.
        StubCollector.respond = { _ in .status(202) }
        waitUntil { self.queued() == 0 }
        let envelopes = StubCollector.envelopes
        guard envelopes.count == 2 else { return XCTFail("expected one retry, got \(envelopes.count - 1)") }
        XCTAssertEqual(
            envelopes[0]["batch_id"] as? String, envelopes[1]["batch_id"] as? String,
            "a retry is the same batch to the collector")
        XCTAssertGreaterThan(try XCTUnwrap(envelopes[1]["sent_at"] as? Int), try XCTUnwrap(envelopes[0]["sent_at"] as? Int))
        XCTAssertEqual(envelopes[1]["installation_id"] as? String, installationID.uuidString.lowercased())
        backend.stop()
    }

    func testARecordQueuedUnderAnotherIdentifierIsDropped() throws {
        StubCollector.respond = { _ in .status(202) }
        let queue = root.appendingPathComponent("engine/Queue", isDirectory: true)
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let batchID = UUID().uuidString.lowercased()
        try JSONSerialization.data(withJSONObject: [
            "batchID": batchID, "installationID": UUID().uuidString.lowercased(),
            "events": [record(.modelReady).event],
        ]).write(to: queue.appendingPathComponent(batchID + ".json"))
        let backend = try makeBackend()
        waitUntil { self.queued() == 0 }
        XCTAssertTrue(StubCollector.received.isEmpty)
        backend.stop()
    }

    /// Even a process that ran all week deletes the record.
    func testARecordOlderThanAWeekIsNotSent() throws {
        StubCollector.respond = { _ in .status(202) }
        let backend = try makeBackend()
        backend.report(record(.modelReady))
        let queue = root.appendingPathComponent("engine/Queue")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes(
            [.creationDate: Date().addingTimeInterval(-8 * 86_400)],
            ofItemAtPath: file.path)
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertTrue(StubCollector.received.isEmpty)
        XCTAssertEqual(queued(), 0)
        backend.stop()
    }

    func testARecordAnotherProcessIsSendingIsLeftToIt() throws {
        StubCollector.respond = { _ in .status(202) }
        let backend = try makeBackend(firstRetryDelay: 0.3)
        let queue = root.appendingPathComponent("engine/Queue")
        backend.report(record(.modelReady))
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        let other = open(file.path, O_RDONLY | O_EXLOCK)
        XCTAssertGreaterThanOrEqual(other, 0)
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertTrue(StubCollector.received.isEmpty)
        close(other)
        Thread.sleep(forTimeInterval: 0.4)
        backend.flush()
        waitUntil { self.queued() == 0 }
        XCTAssertEqual(StubCollector.received.count, 1)
        backend.stop()
    }

    /// Sharing turned off in a different process stops uploads before this process gets the notification.
    func testNothingIsSentOnceSharingIsOff() throws {
        StubCollector.respond = { _ in .status(202) }
        let sharing = OSAllocatedUnfairLock(initialState: true)
        let id = installationID
        let backend = try makeBackend(currentInstallationID: { sharing.withLock { $0 } ? id : nil })
        sharing.withLock { $0 = false }
        backend.report(record(.modelReady))
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(StubCollector.received.isEmpty)
        backend.stop()
    }

    /// While Setup is open, it sends its own recent records.
    func testTheEngineSendsSetupsOlderRecords() throws {
        StubCollector.respond = { _ in .status(202) }
        try queueInSetup(.tutorialComplete)
        let recent = try makeBackend(siblingRecordAge: 3600)
        recent.flush()
        recent.waitForUploads(until: .now() + 5)
        XCTAssertTrue(StubCollector.received.isEmpty)
        XCTAssertEqual(queued("setup"), 1)
        recent.stop()

        let later = try makeBackend(siblingRecordAge: 0)
        waitUntil { self.queued("setup") == 0 }
        XCTAssertEqual(StubCollector.received.map { $0["milestone"] }, ["tutorial_complete"])
        later.stop()
    }

    /// A rate-limited record waits for the retry, even while the collector accepts other records.
    func testARateLimitedRecordWaitsForTheRetry() throws {
        StubCollector.respond = { event in
            event["milestone"] == TelemetrySetupMilestone.modelReady.rawValue ? .status(429) : .status(202)
        }
        let backend = try makeBackend()
        backend.report(record(.modelReady))
        for _ in 0..<4 { backend.report(record(.tutorialComplete)) }
        backend.flush()
        waitUntil { self.queued() == 1 }
        backend.waitForUploads(until: .now() + 5)
        // A new record goes immediately. The rate-limited record still waits for its retry.
        backend.report(record(.documentsComplete))
        backend.flush()
        waitUntil { self.queued() == 1 }
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(StubCollector.received.filter { $0["milestone"] == "model_ready" }.count, 1)
        backend.stop()
    }

    // MARK: Helpers

    private func makeBackend(
        firstRetryDelay: TimeInterval = 60,
        siblingRecordAge: TimeInterval = 3600,
        refusalHold: TimeInterval = 3600,
        currentInstallationID: (@Sendable () -> UUID?)? = nil
    ) throws -> CollectorTelemetryBackend {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubCollector.self]
        let key = Curve25519.Signing.PrivateKey()
        let backend = CollectorTelemetryBackend(
            session: URLSession(configuration: configuration),
            firstRetryDelay: firstRetryDelay,
            siblingRecordAge: siblingRecordAge,
            refusalHold: refusalHold,
            loadSigningKey: { key }
        )
        let installationID = self.installationID
        let started = backend.start(
            configuration: .init(
                collectorURL: try XCTUnwrap(URL(string: "https://collector.example.invalid/events")),
                installationID: installationID,
                role: .engine,
                release: "1.2.3+45",
                environment: .test,
                cacheURL: root.appendingPathComponent("engine", isDirectory: true),
                siblingCacheURLs: [root.appendingPathComponent("setup", isDirectory: true)],
                currentInstallationID: currentInstallationID ?? { installationID }
            ))
        XCTAssertTrue(started)
        return backend
    }

    private func record(_ milestone: TelemetrySetupMilestone, release: String = "1.2.3+45") -> TelemetryRecord {
        TelemetryRecordFactory.make(
            event: .setupMilestone(milestone, result: .success),
            context: TelemetryRecordContext(
                role: .setup, release: release, macOSVersion: "14.6",
                environment: .test))
    }

    private func queued(_ role: String = "engine") -> Int {
        let queue = root.appendingPathComponent(role).appendingPathComponent("Queue", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: queue.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.count
    }

    /// Writes a record into the Setup queue, as the backend of Setup does.
    private func queueInSetup(_ milestone: TelemetrySetupMilestone) throws {
        let queue = root.appendingPathComponent("setup").appendingPathComponent("Queue", isDirectory: true)
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let batchID = UUID().uuidString.lowercased()
        let data = try JSONSerialization.data(withJSONObject: [
            "batchID": batchID, "installationID": installationID.uuidString.lowercased(),
            "events": [record(milestone).event],
        ])
        try data.write(to: queue.appendingPathComponent(batchID + ".json"))
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(condition(), "timed out")
    }
}

/// A stub collector. It answers each signed batch from its one event.
private final class StubCollector: URLProtocol {
    enum Response: Sendable {
        case status(Int)
        case failure(Error)
    }

    private struct Collector {
        var respond: @Sendable ([String: String]) -> Response = { _ in .status(202) }
        var received: [[String: String]] = []
        /// Each request body, as JSON.
        var envelopes: [Data] = []
        var delay: TimeInterval = 0
    }

    private static let collector = OSAllocatedUnfairLock(initialState: Collector())

    static var respond: @Sendable ([String: String]) -> Response {
        get { collector.withLock { $0.respond } }
        set { collector.withLock { $0.respond = newValue } }
    }
    static var delay: TimeInterval {
        get { collector.withLock { $0.delay } }
        set { collector.withLock { $0.delay = newValue } }
    }
    static var received: [[String: String]] { collector.withLock { $0.received } }
    static var envelopes: [[String: Any]] { collector.withLock { $0.envelopes }.map(object(in:)) }

    static func reset() {
        collector.withLock { $0 = Collector() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let stopped = OSAllocatedUnfairLock(initialState: false)

    override func startLoading() {
        let body = Self.body(of: request)
        let event = (Self.object(in: body)["events"] as? [[String: String]])?.first ?? [:]
        let (response, delay) = Self.collector.withLock { collector -> (Response, TimeInterval) in
            collector.received.append(event)
            collector.envelopes.append(body)
            return (collector.respond(event), collector.delay)
        }
        // `URLProtocol` is not `Sendable`.
        let loading = OSAllocatedUnfairLock(uncheckedState: self)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            loading.withLockUnchecked { $0.answer(response) }
        }
    }

    private func answer(_ response: Response) {
        // A cancelled request gives no answer, even after its test ended.
        guard stopped.withLock({ !$0 }) else { return }
        switch response {
        case let .status(code):
            let http = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func object(in body: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }
}
