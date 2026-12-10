import Foundation
import os

public final class TelemetryConsentStore: Sendable {
    public static let preferencesDomain = "com.chiboard.inputmethod.settings"
    public static let changedNotification = Notification.Name(
        "com.chiboard.inputmethod.telemetry-consent.changed"
    )

    private enum Key {
        static let consent = "telemetryConsentState"
        static let installationID = "telemetryInstallationID"
        static let noticeVersion = "telemetryPrivacyNoticeVersion"
    }

    /// Version 2 describes the schema 3 daily typing, performance and settings summaries,
    /// the replay score, and the model download results.
    public static let currentNoticeVersion = 2

    /// The lock makes each read and write of the consent keys one step.
    private let defaults: OSAllocatedUnfairLock<UserDefaults>
    private let cacheRootOverride: URL?

    public init(
        defaults: UserDefaults? = nil,
        cacheRootURL: URL? = nil
    ) {
        self.defaults = OSAllocatedUnfairLock(
            uncheckedState: defaults
                ?? UserDefaults(suiteName: Self.preferencesDomain)
                ?? .standard)
        self.cacheRootOverride = cacheRootURL
    }

    public var state: TelemetryConsentState {
        defaults.withLock { Self.storedState(in: $0) }
    }

    /// Creates a missing identifier only when collection is enabled.
    /// A read of consent while it is unset or disabled never creates one.
    public func installationIDCreatingIfNeeded() -> UUID? {
        defaults.withLock { defaults in
            guard Self.storedState(in: defaults) == .enabled else { return nil }
            if let value = defaults.string(forKey: Key.installationID),
                let identifier = UUID(uuidString: value)
            {
                return identifier
            }
            let identifier = UUID()
            defaults.set(identifier.uuidString.lowercased(), forKey: Key.installationID)
            defaults.synchronize()
            return identifier
        }
    }

    /// The identifier while sharing is on. Never creates one.
    public var currentInstallationID: UUID? {
        defaults.withLock { defaults in
            guard Self.storedState(in: defaults) == .enabled else { return nil }
            return defaults.string(forKey: Key.installationID).flatMap(UUID.init(uuidString:))
        }
    }

    /// Whether sharing is on under a notice at least as new as `noticeVersion`.
    /// A user who opted in under an earlier notice shares only what it described, until they accept the current notice.
    public func permits(noticeVersion: Int) -> Bool {
        defaults.withLock { defaults in
            guard Self.storedState(in: defaults) == .enabled else { return false }
            let accepted = defaults.object(forKey: Key.noticeVersion) != nil ? defaults.integer(forKey: Key.noticeVersion) : 1
            return accepted >= noticeVersion
        }
    }

    /// Sharing is on under an earlier notice. The user must read the current notice.
    /// They can accept it, keep their current sharing, or turn off sharing.
    public var needsNoticeReview: Bool {
        state == .enabled && !permits(noticeVersion: Self.currentNoticeVersion)
    }

    /// The identifier stays. When sharing is off, this has no effect.
    public func acceptCurrentNotice() {
        let changed = defaults.withLock { defaults -> Bool in
            guard Self.storedState(in: defaults) == .enabled else { return false }
            defaults.set(Self.currentNoticeVersion, forKey: Key.noticeVersion)
            defaults.synchronize()
            return true
        }
        if changed { broadcastChange() }
    }

    /// `.enabled` creates the pseudonymous identifier. `.disabled` and `.unset` destroy it immediately.
    /// Use the consent method of `TelemetryClient`, so that the backend stops before its caches are purged.
    @discardableResult
    public func setState(_ newState: TelemetryConsentState) -> UUID? {
        let identifier = defaults.withLock { defaults -> UUID? in
            switch newState {
            case .unset:
                defaults.removeObject(forKey: Key.consent)
                defaults.removeObject(forKey: Key.installationID)
                defaults.removeObject(forKey: Key.noticeVersion)
                defaults.synchronize()
                return nil
            case .disabled:
                defaults.set(newState.rawValue, forKey: Key.consent)
                defaults.removeObject(forKey: Key.installationID)
                defaults.set(Self.currentNoticeVersion, forKey: Key.noticeVersion)
                defaults.synchronize()
                return nil
            case .enabled:
                let identifier =
                    defaults.string(forKey: Key.installationID)
                    .flatMap(UUID.init(uuidString:)) ?? UUID()
                defaults.set(newState.rawValue, forKey: Key.consent)
                defaults.set(identifier.uuidString.lowercased(), forKey: Key.installationID)
                defaults.set(Self.currentNoticeVersion, forKey: Key.noticeVersion)
                defaults.synchronize()
                return identifier
            }
        }
        broadcastChange()
        return identifier
    }

    public func cacheURL(for role: TelemetryProcessRole) -> URL {
        telemetryCacheRoot.appendingPathComponent(role.rawValue, isDirectory: true)
    }

    public func purgeAllCaches() {
        let root = telemetryCacheRoot
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try? FileManager.default.removeItem(at: root)
    }

    public var telemetryCacheRoot: URL {
        if let cacheRootOverride { return cacheRootOverride }
        let caches =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return
            caches
            .appendingPathComponent("Chiboard", isDirectory: true)
            .appendingPathComponent("Telemetry", isDirectory: true)
    }

    private static func storedState(in defaults: UserDefaults) -> TelemetryConsentState {
        defaults.string(forKey: Key.consent)
            .flatMap(TelemetryConsentState.init(rawValue:)) ?? .unset
    }

    private func broadcastChange() {
        DistributedNotificationCenter.default().postNotificationName(
            Self.changedNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        NotificationCenter.default.post(name: Self.changedNotification, object: self)
    }
}
