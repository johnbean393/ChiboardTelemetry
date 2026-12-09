import CryptoKit
import Foundation
import XCTest
@testable import ChiboardTelemetry

/// The collector transport against a stubbed collector: no request leaves
/// the Mac, and the signing key is made for the test, not kept in the
/// Keychain.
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

    /// The wait is bounded: a collector that does not answer cannot hold up
    /// the process's exit for longer than it was given.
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

    /// Records the collector refuses, such as ones with a value it does not
    /// know yet, stay queued for a later flush without holding up the rest,
    /// whatever order their files sort in.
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
        XCTAssertEqual(sent.filter { $0 != TelemetrySetupMilestone.modelReady.rawValue }.sorted(),
                       ["documents_complete", "tutorial_complete"])
        XCTAssertEqual(sent.count, 7, "a refused record is not tried again at once")
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(StubCollector.received.count, 7, "nor at a flush before its hold ends")
        XCTAssertEqual(queued(), 5)

        // Once the hold ends, a flush tries them again; a collector that now accepts them takes them.
        Thread.sleep(forTimeInterval: 0.6)
        StubCollector.respond = { _ in .status(202) }
        backend.flush()
        waitUntil { self.queued() == 0 }
        backend.waitForUploads(until: .now() + 5)
        XCTAssertEqual(queued(), 0)
        backend.stop()
    }

    /// Without a network, as at login before Wi-Fi joins, the queue is tried
    /// again shortly, without waiting for the regular half-hourly flush.
    func testAnUnreachableCollectorIsTriedAgainSoon() throws {
        var failures = 1
        StubCollector.respond = { _ in
            if failures > 0 {
                failures -= 1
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

    /// A flush while a record is on its way leaves it alone: it used to
    /// delete the record's file, which lost it when that upload then failed.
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

    /// A record is signed when it is sent, so one that waited in the queue
    /// longer than the collector's day of clock leeway is still accepted.
    func testARecordIsSignedWhenSentNotWhenQueued() throws {
        StubCollector.respond = { _ in .status(503) }
        let backend = try makeBackend(firstRetryDelay: 1.2)
        backend.report(record(.modelReady))
        backend.flush()
        waitUntil { StubCollector.received.count == 1 }
        backend.waitForUploads(until: .now() + 5)
        let queue = root.appendingPathComponent("input_method/Queue")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(stored.contains("signature"), "the queue keeps the record unsigned")
        XCTAssertFalse(stored.contains("public_key"))

        // The retry, a second or more later, signs it again.
        StubCollector.respond = { _ in .status(202) }
        waitUntil { self.queued() == 0 }
        let envelopes = StubCollector.envelopes
        guard envelopes.count == 2 else { return XCTFail("expected one retry, got \(envelopes.count - 1)") }
        XCTAssertEqual(envelopes[0]["batch_id"] as? String, envelopes[1]["batch_id"] as? String,
                       "a retry is the same batch to the collector")
        XCTAssertGreaterThan(try XCTUnwrap(envelopes[1]["sent_at"] as? Int), try XCTUnwrap(envelopes[0]["sent_at"] as? Int))
        XCTAssertEqual(envelopes[1]["installation_id"] as? String, installationID.uuidString.lowercased())
        backend.stop()
    }

    /// A record an earlier build queued signed still goes as it was.
    func testARecordQueuedSignedByAnEarlierBuildIsSent() throws {
        StubCollector.respond = { _ in .status(202) }
        let queue = root.appendingPathComponent("input_method/Queue", isDirectory: true)
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let twoDaysAgo = Date().addingTimeInterval(-2 * 86_400)
        let batch = try TelemetrySignedBatch(records: [record(.tutorialComplete)], installationID: installationID,
                                             key: Curve25519.Signing.PrivateKey(), now: twoDaysAgo)
        let queuedEnvelope = ["signature": batch.signature, "body": batch.body.base64EncodedString()]
        try JSONSerialization.data(withJSONObject: queuedEnvelope)
            .write(to: queue.appendingPathComponent(batch.batchID.uuidString.lowercased() + ".json"))
        let backend = try makeBackend()
        waitUntil { self.queued() == 0 }
        XCTAssertEqual(StubCollector.received.first?["milestone"], "tutorial_complete")
        // Signed again with this moment's time, so a record older than the collector's day still goes.
        let envelope = try XCTUnwrap(StubCollector.envelopes.first)
        XCTAssertEqual(envelope["batch_id"] as? String, batch.batchID.uuidString.lowercased())
        let sentAt = try XCTUnwrap(envelope["sent_at"] as? Int)
        XCTAssertLessThan(abs(Double(sentAt) - Date().timeIntervalSince1970), 60)
        backend.stop()
    }

    /// A record an earlier build queued under another identifier is not sent.
    func testALegacyRecordUnderAnotherIdentifierIsDropped() throws {
        let queue = root.appendingPathComponent("input_method/Queue", isDirectory: true)
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let batch = try TelemetrySignedBatch(records: [record(.tutorialComplete)], installationID: UUID(),
                                             key: Curve25519.Signing.PrivateKey())
        try JSONSerialization.data(withJSONObject: ["signature": batch.signature,
                                                     "body": batch.body.base64EncodedString()])
            .write(to: queue.appendingPathComponent(batch.batchID.uuidString.lowercased() + ".json"))
        let backend = try makeBackend()
        waitUntil { self.queued() == 0 }
        XCTAssertTrue(StubCollector.received.isEmpty)
        backend.stop()
    }

    /// A record queued while sharing had another identifier, left over from
    /// before an opt-out, is never sent under the next opt-in's.
    func testARecordQueuedUnderAnotherIdentifierIsDropped() throws {
        StubCollector.respond = { _ in .status(202) }
        let queue = root.appendingPathComponent("input_method/Queue", isDirectory: true)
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

    /// A record older than a week is deleted, not sent, even by a process
    /// that has run all that time.
    func testARecordOlderThanAWeekIsNotSent() throws {
        StubCollector.respond = { _ in .status(202) }
        let backend = try makeBackend()
        backend.report(record(.modelReady))
        let queue = root.appendingPathComponent("input_method/Queue")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-8 * 86_400)],
                                              ofItemAtPath: file.path)
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        XCTAssertTrue(StubCollector.received.isEmpty)
        XCTAssertEqual(queued(), 0)
        backend.stop()
    }

    /// A record another process is sending, which holds its file's lock, is
    /// left to it.
    func testARecordAnotherProcessIsSendingIsLeftToIt() throws {
        StubCollector.respond = { _ in .status(202) }
        let backend = try makeBackend(firstRetryDelay: 0.3)
        let queue = root.appendingPathComponent("input_method/Queue")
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

    /// Sharing turned off in another process stops uploads before this one
    /// hears of it.
    func testNothingIsSentOnceSharingIsOff() throws {
        StubCollector.respond = { _ in .status(202) }
        var sharing = true
        let id = installationID
        let backend = try makeBackend(currentInstallationID: { sharing ? id : nil })
        sharing = false
        backend.report(record(.modelReady))
        backend.flush()
        backend.waitForUploads(until: .now() + 5)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(StubCollector.received.isEmpty)
        backend.stop()
    }

    /// The input method sends what Setup left in its queue once it is a few
    /// minutes old; Setup, while it is open, sends its own recent records.
    func testTheInputMethodSendsSetupsOlderRecords() throws {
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

    /// A rate-limited record waits for the retry, even while others are
    /// accepted around it.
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
        // A new record goes at once; the rate-limited one still waits for its retry.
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
        currentInstallationID: (() -> UUID?)? = nil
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
        let started = backend.start(configuration: .init(
            collectorURL: try XCTUnwrap(URL(string: "https://collector.example.invalid/events")),
            installationID: installationID,
            role: .inputMethod,
            release: "1.2.3+45",
            environment: .test,
            cacheURL: root.appendingPathComponent("input_method", isDirectory: true),
            siblingCacheURLs: [root.appendingPathComponent("setup", isDirectory: true)],
            currentInstallationID: currentInstallationID ?? { installationID }
        ))
        XCTAssertTrue(started)
        return backend
    }

    private func record(_ milestone: TelemetrySetupMilestone) -> TelemetryRecord {
        TelemetryRecordFactory.make(
            event: .setupMilestone(milestone, result: .success),
            context: TelemetryRecordContext(role: .setup, release: "1.2.3+45", macOSVersion: "14.6",
                                            environment: .test))
    }

    private func queued(_ role: String = "input_method") -> Int {
        let queue = root.appendingPathComponent(role).appendingPathComponent("Queue", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: queue.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.count
    }

    /// Writes a record into Setup's queue, as Setup's own backend would.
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

/// A collector stand-in: answers each signed batch by its one event.
private final class StubCollector: URLProtocol {
    enum Response {
        case status(Int)
        case failure(Error)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _respond: ([String: String]) -> Response = { _ in .status(202) }
    nonisolated(unsafe) private static var _received: [[String: String]] = []
    nonisolated(unsafe) private static var _envelopes: [[String: Any]] = []
    nonisolated(unsafe) private static var _delay: TimeInterval = 0

    static var respond: ([String: String]) -> Response {
        get { lock.withLock { _respond } }
        set { lock.withLock { _respond = newValue } }
    }
    static var delay: TimeInterval {
        get { lock.withLock { _delay } }
        set { lock.withLock { _delay = newValue } }
    }
    static var received: [[String: String]] { lock.withLock { _received } }
    static var envelopes: [[String: Any]] { lock.withLock { _envelopes } }

    static func reset() {
        lock.withLock {
            _respond = { _ in .status(202) }
            _received = []
            _envelopes = []
            _delay = 0
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let stateLock = NSLock()
    private var stopped = false

    override func startLoading() {
        let envelope = Self.envelope(in: request)
        let event = (envelope["events"] as? [[String: String]])?.first ?? [:]
        let (response, delay) = Self.lock.withLock { () -> (Response, TimeInterval) in
            Self._received.append(event)
            Self._envelopes.append(envelope)
            return (Self._respond(event), Self._delay)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            // A cancelled request answers nothing, even after its test ended.
            guard stateLock.withLock({ !stopped }) else { return }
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
    }

    override func stopLoading() {
        stateLock.withLock { stopped = true }
    }

    private static func envelope(in request: URLRequest) -> [String: Any] {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            body = data
        }
        guard let body, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return [:] }
        return object
    }
}
