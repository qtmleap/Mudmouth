import Foundation

/// Shared by the containing app and its packet tunnel. Missing or obsolete consent fails closed.
public enum CaptureAuthorization {
    /// Bump whenever the disclosure changes, so existing users consent again. 2: plugin data sharing.
    /// 3: automatic plugin catalog synchronization. 4: hosts and reasons of failed exchanges in the diagnostics.
    public static let version: Int = 4
    public static let key = "CaptureConsentVersion"
    /// Read several times per proxied exchange, so the suite is opened only once.
    /// `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
    public nonisolated(unsafe) static let defaults: UserDefaults = .init(suiteName: "group.jp.qleap.intrcptr") ?? .standard

    public enum Failure: Error { case consentRequired }

    public static var isGranted: Bool {
        isGranted(in: defaults)
    }

    public static func isGranted(in store: UserDefaults) -> Bool {
        store.integer(forKey: key) == version
    }

    public static func grant(in store: UserDefaults = defaults) {
        store.set(version, forKey: key)
    }

    public static func revoke(in store: UserDefaults = defaults) {
        store.set(0, forKey: key)
    }

    public static func requireConsent() throws {
        guard isGranted else { throw Failure.consentRequired }
    }
}
