import Foundation
import UserNotifications

/// Tells the person at this Mac when an owner grant is created or started.
public protocol GrantNotifier: Sendable {
    func ownerGrantEvent(_ kind: String, principal: String, profile: String, session: String, runtimeHost: String)
}

public struct NullGrantNotifier: GrantNotifier {
    public init() {}
    public func ownerGrantEvent(_ kind: String, principal: String, profile: String, session: String, runtimeHost: String) {}
}

/// Posts a user notification. Without a bundle identifier (a bare binary) or without permission, it logs the
/// same text instead. The principal comes from a request header, so the text says "claimed", never "verified".
public struct UserNotificationGrantNotifier: GrantNotifier {
    private let log: @Sendable (String) -> Void

    public init(log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.log = log
    }

    public func ownerGrantEvent(_ kind: String, principal: String, profile: String, session: String, runtimeHost: String) {
        let text = Self.text(kind: kind, principal: principal, profile: profile, session: session, runtimeHost: runtimeHost)
        guard Bundle.main.bundleIdentifier != nil else {
            log(text)
            return
        }
        let center = UNUserNotificationCenter.current()
        let log = self.log
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else {
                log(text)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "OpenAB Computer"
            content.body = text
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            center.add(request) { error in
                if error != nil { log(text) }
            }
        }
    }

    static func text(kind: String, principal: String, profile: String, session: String, runtimeHost: String) -> String {
        "Owner grant \(kind): \(profile) → \(session)@\(runtimeHost). Claimed by request header: \(principal)."
    }
}
