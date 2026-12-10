import CryptoKit
import Foundation
import Security

struct TelemetryBackendConfiguration {
    let collectorURL: URL
    let installationID: UUID
    let role: TelemetryProcessRole
    let release: String
    let environment: TelemetryEnvironment
    let cacheURL: URL
    /// The caches of other processes. This process also sends their older records.
    /// The input method runs all day, so it sends what Setup and Shortcuts left in their queues.
    /// Setup and Shortcuts can stay closed for days.
    var siblingCacheURLs: [URL] = []
    /// The installation identifier while sharing is on. Each upload reads it when it starts.
    /// Thus sharing turned off in a different process stops the upload before this process gets the notification.
    var currentInstallationID: () -> UUID? = { nil }
}

protocol TelemetryBackend: AnyObject {
    func start(configuration: TelemetryBackendConfiguration) -> Bool
    func report(_ record: TelemetryRecord)
    func flush()
    /// Sends nothing. Shutdown flushes first.
    func stop()
    /// Call when the user withdraws consent. Stops, and cancels the requests that started.
    func discard()
    /// Waits until `deadline` at the latest for the uploads that started, and the uploads that they start.
    /// Shutdown calls it before `stop()`, so the last records of a short-lived process go out.
    func waitForUploads(until deadline: DispatchTime)
}

enum TelemetrySigningKeyStore {
    private static let service = "com.chiboard.inputmethod.telemetry"
    private static let account = "installation-signing-key-v1"

    static func loadOrCreate() throws -> Curve25519.Signing.PrivateKey {
        let query = baseQuery.merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { _, new in new }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        }
        guard status == errSecItemNotFound else { throw KeychainError(status) }

        let key = Curve25519.Signing.PrivateKey()
        let add = baseQuery.merging([
            kSecValueData as String: key.rawRepresentation,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { _, new in new }
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            // A different Chiboard process with the same opt-in made the key first.
            var existing: CFTypeRef?
            let reread = SecItemCopyMatching(query as CFDictionary, &existing)
            guard reread == errSecSuccess, let data = existing as? Data else { throw KeychainError(reread) }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        }
        guard addStatus == errSecSuccess else { throw KeychainError(addStatus) }
        return key
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private struct KeychainError: Error {
        let status: OSStatus
        init(_ status: OSStatus) { self.status = status }
    }
}

struct TelemetrySignedBatch {
    static let schemaVersion = 1

    let body: Data
    let signature: String
    let batchID: UUID

    init(
        records: [TelemetryRecord],
        installationID: UUID,
        key: Curve25519.Signing.PrivateKey,
        now: Date = Date(),
        batchID: UUID = UUID()
    ) throws {
        try self.init(events: records.map(\.event), installationID: installationID, key: key, now: now,
                      batchID: batchID)
    }

    init(
        events: [[String: String]],
        installationID: UUID,
        key: Curve25519.Signing.PrivateKey,
        now: Date = Date(),
        batchID: UUID = UUID()
    ) throws {
        guard !events.isEmpty, events.count <= 50 else { throw EncodingError.invalidCount }
        let publicKey = key.publicKey.rawRepresentation
        let keyID = SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
        let object: [String: Any] = [
            "schema_version": Self.schemaVersion,
            "batch_id": batchID.uuidString.lowercased(),
            "sent_at": Int(now.timeIntervalSince1970),
            "installation_id": installationID.uuidString.lowercased(),
            "key_id": keyID,
            "public_key": Self.base64URL(publicKey),
            "events": events,
        ]
        body = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        signature = Self.base64URL(try key.signature(for: body))
        self.batchID = batchID
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private enum EncodingError: Error { case invalidCount }
}

/// A first-party transport that keeps privacy. It writes each record to the queue of the process before a request.
/// It removes the record only after the collector accepts it.
/// The backend signs a record when it sends it, not when it queues it.
/// The collector accepts a batch signed in the last day, but a record can wait in the queue for up to a week.
/// No Alibaba credential goes into the app.
final class CollectorTelemetryBackend: TelemetryBackend, @unchecked Sendable {
    /// The first wait before a new try for a queue that could not reach the collector.
    /// Each consecutive failure doubles it, up to the regular aggregation interval.
    static let firstRetryDelay: TimeInterval = 60
    /// This process sends the records in the queue of a different process when they are this old.
    /// If that process is open, it sends its own recent records.
    static let siblingRecordAge: TimeInterval = 5 * 60
    static let concurrentUploads = 3
    static let maximumRecordAge: TimeInterval = 7 * 24 * 60 * 60

    private let fileManager: FileManager
    private let session: URLSession
    private let loadSigningKey: () throws -> Curve25519.Signing.PrivateKey
    private let firstRetryDelay: TimeInterval
    private let siblingRecordAge: TimeInterval
    private let refusalHold: TimeInterval
    private let lock = NSLock()
    private let inFlight = DispatchGroup()
    private var configuration: TelemetryBackendConfiguration?
    private var signingKey: Curve25519.Signing.PrivateKey?
    /// Files reserved for an upload, from their selection to the answer.
    private var uploads: Set<URL> = []
    private var requests: [URL: URLSessionDataTask] = [:]
    /// Files that were refused, not delivered, or that a different process sends, and the time of the next try.
    /// The files after them go in the meantime.
    private var held: [URL: Date] = [:]
    private var running = false
    /// The time of the scheduled retry, if there is one.
    private var retryAt: Date?
    private var retryDelay: TimeInterval

    init(
        fileManager: FileManager = .default,
        session: URLSession = .shared,
        firstRetryDelay: TimeInterval = CollectorTelemetryBackend.firstRetryDelay,
        siblingRecordAge: TimeInterval = CollectorTelemetryBackend.siblingRecordAge,
        refusalHold: TimeInterval = TelemetryClient.aggregationInterval,
        loadSigningKey: @escaping () throws -> Curve25519.Signing.PrivateKey = TelemetrySigningKeyStore.loadOrCreate
    ) {
        self.refusalHold = refusalHold
        self.fileManager = fileManager
        self.session = session
        self.firstRetryDelay = firstRetryDelay
        self.retryDelay = firstRetryDelay
        self.siblingRecordAge = siblingRecordAge
        self.loadSigningKey = loadSigningKey
    }

    func start(configuration: TelemetryBackendConfiguration) -> Bool {
        guard configuration.collectorURL.scheme?.lowercased() == "https",
              configuration.collectorURL.user == nil,
              configuration.collectorURL.password == nil,
              configuration.collectorURL.fragment == nil else { return false }
        do {
            try fileManager.createDirectory(
                at: queueURL(configuration.cacheURL),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let key = try loadSigningKey()
            lock.withLock {
                self.configuration = configuration
                signingKey = key
                running = true
            }
            for cache in [configuration.cacheURL] + configuration.siblingCacheURLs {
                pruneQueue(queueURL(cache))
            }
            flush()
            return true
        } catch {
            return false
        }
    }

    func report(_ record: TelemetryRecord) {
        guard let configuration = lock.withLock({ running ? self.configuration : nil }) else { return }
        do {
            let batchID = UUID()
            let stored = StoredRecord(batchID: batchID.uuidString.lowercased(),
                                      installationID: configuration.installationID.uuidString.lowercased(),
                                      events: [record.event])
            let data = try JSONEncoder().encode(stored)
            let file = queueURL(configuration.cacheURL)
                .appendingPathComponent(stored.batchID)
                .appendingPathExtension("json")
            try data.write(to: file, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            return
        }
    }

    /// Sends all records in the queue other than the records in `held`.
    func flush() {
        uploadQueued()
    }

    func stop() {
        lock.withLock {
            running = false
            configuration = nil
            signingKey = nil
        }
    }

    func discard() {
        stop()
        let started = lock.withLock { () -> [URLSessionDataTask] in
            defer { requests = [:] }
            return Array(requests.values)
        }
        started.forEach { $0.cancel() }
    }

    func waitForUploads(until deadline: DispatchTime) {
        _ = inFlight.wait(timeout: deadline)
    }

    /// Reserves and starts uploads up to the limit. First the queue of this process,
    /// then the older records in the queues of the other processes, oldest name first.
    /// Each acceptance or refusal starts the next upload.
    private func uploadQueued() {
        guard let configuration = lock.withLock({ running ? self.configuration : nil }) else { return }
        let siblingCutoff = Date().addingTimeInterval(-siblingRecordAge)
        var candidates = queuedFiles(in: configuration.cacheURL)
        for cache in configuration.siblingCacheURLs {
            candidates += queuedFiles(in: cache).filter { file in
                let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
                return created.map { $0 < siblingCutoff } ?? false
            }
        }
        // Select under the lock, so that no file that a completion held or a different flush took is taken again.
        let reserved = lock.withLock { () -> [URL] in
            guard running else { return [] }
            let slots = max(0, Self.concurrentUploads - uploads.count)
            let now = Date()
            held = held.filter { $0.value > now }
            let chosen = Array(candidates.filter { file in
                !uploads.contains(file) && !(held[file].map { $0 > now } ?? false)
            }.prefix(slots))
            for file in chosen {
                uploads.insert(file)
                // Enter immediately, so that a shutdown flush waits for this upload.
                inFlight.enter()
            }
            return chosen
        }
        for file in reserved { upload(file, configuration: configuration) }
    }

    /// The records of a queue, oldest name first. This deletes a record older than `maximumRecordAge`,
    /// even if this process ran all that time.
    private func queuedFiles(in cache: URL) -> [URL] {
        let cutoff = Date().addingTimeInterval(-Self.maximumRecordAge)
        return ((try? fileManager.contentsOfDirectory(
            at: queueURL(cache),
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []).filter { file in
            guard file.pathExtension == "json" else { return false }
            let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
            if let created, created < cutoff {
                try? fileManager.removeItem(at: file)
                return false
            }
            return true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Each exit path releases the reservation and leaves the group one time.
    private func upload(_ file: URL, configuration: TelemetryBackendConfiguration) {
        // A different process can send the same queue, as the input method does for the older records of Setup.
        // It holds the file lock during its request, so the record goes one time.
        let descriptor = open(file.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
        let finish = { [weak self] (holdUntil: Date?) in
            guard let self else { return }
            self.lock.withLock {
                _ = self.uploads.remove(file)
                self.requests[file] = nil
                if let holdUntil { self.held[file] = holdUntil }
            }
        }
        guard descriptor >= 0 else {
            // If a different process has the file, try again in a minute, and the next file gets the slot.
            // If the file is gone, do nothing.
            if errno == EWOULDBLOCK {
                let wake = Date().addingTimeInterval(firstRetryDelay)
                finish(wake)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + firstRetryDelay) { [weak self] in
                    self?.uploadQueued()
                }
            } else {
                finish(nil)
            }
            uploadQueued()
            inFlight.leave()
            return
        }
        guard let key = lock.withLock({ running ? signingKey : nil }),
              let data = try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd(),
              let (body, signature) = signedRequest(data, installationID: configuration.installationID, key: key) else {
            let stopped = lock.withLock { !running }
            // The file cannot be read, or has a different identifier, so it can never go.
            if !stopped { try? fileManager.removeItem(at: file) }
            close(descriptor)
            finish(nil)
            inFlight.leave()
            return
        }

        var request = URLRequest(url: configuration.collectorURL)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(signature, forHTTPHeaderField: "X-Chiboard-Signature")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let inFlight = inFlight
        let task = session.dataTask(with: request) { [weak self] _, response, error in
            // Leave last, so that the wait includes the uploads that this answer starts.
            defer { inFlight.leave() }
            guard let self else {
                close(descriptor)
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode
            let accepted = status.map { 200..<300 ~= $0 } ?? false
            // A refused record waits for the next regular flush, and the records after it go in the meantime.
            // For example, a collector without an update refuses a value that it does not know.
            let refused = status.map { 400..<500 ~= $0 && $0 != 429 } ?? false
            let cancelled = (error as? URLError)?.code == .cancelled
            // Remove before the lock is released, so no different process sends it again.
            if accepted { try? self.fileManager.removeItem(at: file) }
            close(descriptor)
            if accepted {
                finish(nil)
                self.lock.withLock {
                    self.held[file] = nil
                    self.retryDelay = self.firstRetryDelay
                }
                self.uploadQueued()
            } else if refused {
                finish(Date().addingTimeInterval(self.refusalHold))
                self.uploadQueued()
            } else if cancelled {
                finish(nil)
            } else {
                // The collector was offline, busy or limited the rate. At login, the network is often not ready.
                // This record waits for a retry soon, not for the next regular flush.
                // New records in the meantime do not make the retry earlier.
                finish(self.scheduleRetry())
            }
        }
        // A different process can turn off sharing before this process gets the notification.
        // Check consent and the identifier when the request is registered, because `discard()` cancels registered requests.
        let registered = lock.withLock { () -> Bool in
            guard running, configuration.currentInstallationID() == configuration.installationID else { return false }
            requests[file] = task
            return true
        }
        if registered {
            task.resume()
        } else {
            close(descriptor)
            finish(nil)
            inFlight.leave()
        }
    }

    /// Signs the body now, with the current time and the batch identifier of the record.
    /// Releases up to 0.0.37 (135) queue signed records. This signs them again in the same way,
    /// so the collector accepts a record that waited more than a day.
    /// Returns `nil` for a record with a different identifier.
    private func signedRequest(
        _ data: Data,
        installationID: UUID,
        key: Curve25519.Signing.PrivateKey
    ) -> (Data, String)? {
        if let stored = try? JSONDecoder().decode(StoredRecord.self, from: data) {
            guard stored.installationID == installationID.uuidString.lowercased(),
                  let batchID = UUID(uuidString: stored.batchID),
                  let batch = try? TelemetrySignedBatch(events: stored.events, installationID: installationID, key: key,
                                                        batchID: batchID) else { return nil }
            return (batch.body, batch.signature)
        }
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let encodedBody = envelope["body"],
              let body = Data(base64Encoded: encodedBody),
              let signed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              signed["installation_id"] as? String == installationID.uuidString.lowercased(),
              let batchID = (signed["batch_id"] as? String).flatMap(UUID.init(uuidString:)),
              let events = signed["events"] as? [[String: String]],
              let batch = try? TelemetrySignedBatch(events: events, installationID: installationID, key: key,
                                                    batchID: batchID) else { return nil }
        return (batch.body, batch.signature)
    }

    /// Schedules a retry if none is due. Returns the time of the retry.
    private func scheduleRetry() -> Date {
        let (fireAt, delay) = lock.withLock { () -> (Date, TimeInterval?) in
            if let retryAt { return (retryAt, nil) }
            let delay = retryDelay
            let fireAt = Date().addingTimeInterval(delay)
            retryAt = fireAt
            retryDelay = min(retryDelay * 2, TelemetryClient.aggregationInterval)
            return (fireAt, delay)
        }
        if let delay {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.retryAt = nil }
                self.uploadQueued()
            }
        }
        return fireAt
    }

    private func queueURL(_ cache: URL) -> URL {
        cache.appendingPathComponent("Queue", isDirectory: true)
    }

    private func pruneQueue(_ queue: URL) {
        let files = (try? fileManager.contentsOfDirectory(
            at: queue,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        let sorted = files.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for (index, file) in sorted.enumerated() {
            let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
            if index < max(0, sorted.count - 500) || (created.map { $0 < cutoff } ?? false) {
                try? fileManager.removeItem(at: file)
            }
        }
    }
}

/// A queued record, not signed.
/// `batchID` lets the collector recognise a retry of a batch that it stored.
/// `installationID` keeps a record from before an opt-out from a later opt-in.
private struct StoredRecord: Codable {
    let batchID: String
    let installationID: String
    let events: [[String: String]]
}

extension TelemetryRecord {
    /// The record as the collector receives it: its fields and its `event` name.
    var event: [String: String] {
        var event = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value) })
        event["event"] = name.rawValue
        return event
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
