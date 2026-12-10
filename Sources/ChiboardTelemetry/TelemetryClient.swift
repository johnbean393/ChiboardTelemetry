import Foundation
import os

struct TelemetryRuntimeConfiguration: Equatable {
    static let enabledInfoKey = "ChiboardTelemetryEnabled"
    static let collectorURLInfoKey = "ChiboardTelemetryCollectorURL"

    let collectorURL: URL
    let environment: TelemetryEnvironment

    static func load(
        bundle: Bundle,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TelemetryRuntimeConfiguration? {
        let testOverride = processEnvironment["CHIBOARD_TELEMETRY_TEST_OVERRIDE"] == "1"
        #if DEBUG
        guard testOverride else { return nil }
        #endif

        let enabled: Bool
        if testOverride {
            enabled = true
        } else if let value = bundle.object(forInfoDictionaryKey: enabledInfoKey) as? Bool {
            enabled = value
        } else if let value = bundle.object(forInfoDictionaryKey: enabledInfoKey) as? String {
            enabled = ["1", "YES", "TRUE"].contains(value.uppercased())
        } else {
            enabled = false
        }
        guard enabled else { return nil }

        let value =
            testOverride
            ? processEnvironment["CHIBOARD_TELEMETRY_COLLECTOR_URL"]
            : bundle.object(forInfoDictionaryKey: collectorURLInfoKey) as? String
        guard let normalized = normalizedPublicConfiguration(value),
            let collectorURL = URL(string: normalized),
            collectorURL.scheme?.lowercased() == "https",
            collectorURL.host != nil,
            collectorURL.user == nil,
            collectorURL.password == nil,
            collectorURL.fragment == nil
        else {
            return nil
        }
        return .init(
            collectorURL: collectorURL,
            environment: testOverride ? .test : .production
        )
    }

    private static func normalizedPublicConfiguration(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
            !normalized.contains("$("),
            normalized.count <= 1_024
        else { return nil }
        return normalized
    }
}

public final class TelemetryClient: TelemetryReporting, Sendable {
    public static let shared = TelemetryClient()
    public static let aggregationInterval: TimeInterval = 30 * 60

    private let queue: DispatchQueue
    private let consentStore: TelemetryConsentStore
    private let bundle: Bundle
    private let processEnvironment: [String: String]
    private let now: @Sendable () -> Date
    private let backendFactory: @Sendable () -> TelemetryBackend
    /// Only blocks on `queue` read or change it, so its lock has no contention.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    private struct State {
        var role: TelemetryProcessRole?
        var backend: TelemetryBackend?
        var backendInstallationID: UUID?
        var context: TelemetryRecordContext?
        var counters = TelemetryUsageSummary()
        var windowStartedAt: Date?
        var timer: DispatchSourceTimer?
        var consentObserver: NSObjectProtocol?
        var crashCapture: TelemetryCrashCapture?
    }

    public convenience init(consentStore: TelemetryConsentStore = TelemetryConsentStore()) {
        self.init(
            consentStore: consentStore,
            bundle: .main,
            processEnvironment: ProcessInfo.processInfo.environment,
            now: Date.init,
            backendFactory: { CollectorTelemetryBackend() }
        )
    }

    init(
        consentStore: TelemetryConsentStore,
        bundle: Bundle,
        processEnvironment: [String: String],
        now: @escaping @Sendable () -> Date,
        backendFactory: @escaping @Sendable () -> TelemetryBackend
    ) {
        self.consentStore = consentStore
        self.bundle = bundle
        self.processEnvironment = processEnvironment
        self.now = now
        self.backendFactory = backendFactory
        self.queue = DispatchQueue(
            label: "com.chiboard.telemetry",
            qos: .utility
        )
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: TelemetryConsentStore.changedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            queue.async { [weak self] in self?.withState { self?.reconcileConsent(&$0) } }
        }
        state.withLockUnchecked { $0.consentObserver = observer }
    }

    deinit {
        state.withLockUnchecked { state in
            if let consentObserver = state.consentObserver {
                DistributedNotificationCenter.default().removeObserver(consentObserver)
            }
            state.timer?.cancel()
        }
    }

    /// Call only from a block on `queue`.
    private func withState(_ body: (inout State) -> Void) {
        state.withLockUnchecked { body(&$0) }
    }

    /// Returns immediately. All backend, disk and network work runs on the utility queue,
    /// never on an input or UI event path.
    public func start(role: TelemetryProcessRole) {
        queue.async { [weak self] in
            self?.withState { state in
                state.role = role
                self?.reconcileConsent(&state)
            }
        }
    }

    public func setConsent(_ state: TelemetryConsentState) {
        queue.async { [weak self] in
            guard let self else { return }
            self.withState { current in
                if state != .enabled { self.stopBackend(&current, discarding: true) }
                self.consentStore.setState(state)
                if state == .enabled {
                    self.reconcileConsent(&current)
                } else {
                    current.counters = TelemetryUsageSummary()
                    current.windowStartedAt = nil
                    self.consentStore.purgeAllCaches()
                    TelemetrySigningKeyStore.delete()
                }
            }
        }
    }

    public func record(_ event: TelemetryEvent) {
        queue.async { [weak self] in
            guard let self,
                self.consentStore.state.permitsCollection,
                self.consentStore.permits(noticeVersion: event.noticeVersion)
            else { return }
            self.withState { self.record(event, &$0) }
        }
    }

    private func record(_ event: TelemetryEvent, _ state: inout State) {
        switch event {
        case let .usage(counter, count):
            state.counters.increment(counter, by: count)
        case let .modelLoadResult(success, backend, milliseconds, errorCode):
            report(
                &state,
                .modelLoadResult(
                    success: success,
                    backend: backend,
                    loadMilliseconds: milliseconds,
                    errorCode: errorCode
                ))
        case let .setupMilestone(milestone, result):
            report(&state, .setupMilestone(milestone, result: result))
        case let .termSummary(summary):
            report(&state, .termSummary(summary))
        case let .typingSummary(dimensions, summary):
            report(&state, .typingSummary(dimensions, summary))
        case let .performanceSummary(dimensions, counts):
            report(&state, .performanceSummary(dimensions, counts))
        case let .configSnapshot(dimensions, snapshot):
            report(&state, .configSnapshot(dimensions, snapshot))
        case let .replayScore(dimensions, counts):
            report(&state, .replayScore(dimensions, counts))
        case let .modelDownloadResult(source, result, seconds, error, background):
            report(
                &state,
                .modelDownloadResult(
                    source: source,
                    result: result,
                    seconds: seconds,
                    error: error,
                    background: background
                ))
        }
    }

    public func flush() {
        queue.async { [weak self] in self?.withState { self?.flush(&$0) } }
    }

    /// Uploads that started, and the last uploads, have until shortly before `timeout` to finish.
    @discardableResult
    public func stop(timeout: TimeInterval) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        let deadline = DispatchTime.now() + max(0, timeout)
        // The stop takes a short time after the wait, and it must also finish in the timeout.
        let uploadDeadline = DispatchTime.now() + max(0, timeout - 0.05)
        queue.async { [weak self] in
            self?.withState { state in
                self?.flush(&state)
                state.backend?.waitForUploads(until: uploadDeadline)
                self?.stopBackend(&state)
            }
            semaphore.signal()
        }
        return semaphore.wait(timeout: deadline) == .success
    }

    private func reconcileConsent(_ state: inout State) {
        guard consentStore.state == .enabled else {
            stopBackend(&state, discarding: true)
            state.counters = TelemetryUsageSummary()
            state.windowStartedAt = nil
            consentStore.purgeAllCaches()
            TelemetrySigningKeyStore.delete()
            return
        }
        // Sharing went off and on again before this process got the notification.
        // The backend has the earlier identifier, and nothing can go with it, so a new backend replaces it.
        if state.backend != nil, state.backendInstallationID != consentStore.currentInstallationID {
            stopBackend(&state, discarding: true)
        }
        guard state.backend == nil,
            let role = state.role,
            let identifier = consentStore.installationIDCreatingIfNeeded(),
            let runtime = TelemetryRuntimeConfiguration.load(
                bundle: bundle,
                processEnvironment: processEnvironment
            )
        else { return }

        let context = TelemetryRecordContext(
            role: role,
            bundle: bundle,
            environment: runtime.environment
        )
        let candidate = backendFactory()
        let consentStore = consentStore
        let siblings =
            role == .engine
            ? TelemetryProcessRole.allCases.filter { $0 != role }.map(consentStore.cacheURL(for:))
            : []
        let started = candidate.start(
            configuration: .init(
                collectorURL: runtime.collectorURL,
                installationID: identifier,
                role: role,
                release: context.release,
                environment: runtime.environment,
                cacheURL: consentStore.cacheURL(for: role),
                siblingCacheURLs: siblings,
                currentInstallationID: { consentStore.currentInstallationID }
            ))
        guard started else { return }
        state.context = context
        state.backend = candidate
        state.backendInstallationID = identifier
        let crashCapture = TelemetryCrashCapture()
        if let crash = crashCapture.start(
            cacheURL: consentStore.cacheURL(for: role),
            context: context
        ) {
            candidate.report(crash)
            candidate.flush()
        }
        state.crashCapture = crashCapture
        state.counters = TelemetryUsageSummary()
        state.windowStartedAt = now()
        startTimer(&state)
    }

    private func startTimer(_ state: inout State) {
        state.timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.aggregationInterval,
            repeating: Self.aggregationInterval,
            leeway: .seconds(15)
        )
        timer.setEventHandler { [weak self] in self?.withState { self?.flush(&$0) } }
        state.timer = timer
        timer.resume()
    }

    private func flush(_ state: inout State) {
        guard state.backend != nil, let startedAt = state.windowStartedAt else { return }
        let endedAt = now()
        state.counters.windowSeconds = max(1, Int(endedAt.timeIntervalSince(startedAt)))
        if !state.counters.isEmpty { report(&state, .usageSummary(state.counters)) }
        state.backend?.flush()
        state.counters = TelemetryUsageSummary()
        state.windowStartedAt = endedAt
    }

    /// Queues the record and starts to send it immediately, because a process can end before the next regular flush.
    /// Setup is open for minutes and ends with a logout or a quit.
    /// Its milestones would wait in its queue until the next time it opens, and expire there.
    private func report(_ state: inout State, _ event: TelemetryUploadEvent) {
        guard let backend = state.backend, let context = state.context else { return }
        backend.report(TelemetryRecordFactory.make(event: event, context: context))
        backend.flush()
    }

    /// With `discarding`, the queued records also do not go.
    private func stopBackend(_ state: inout State, discarding: Bool = false) {
        state.timer?.cancel()
        state.timer = nil
        state.crashCapture?.purge()
        state.crashCapture = nil
        if discarding { state.backend?.discard() } else { state.backend?.stop() }
        state.backend = nil
        state.backendInstallationID = nil
        state.context = nil
    }
}
