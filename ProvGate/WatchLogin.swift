import Foundation

/// The login as it travels from the iPhone app to the watch app over WatchConnectivity.
/// Compiled into both apps.
nonisolated struct WatchLogin: Equatable, Sendable {
    let username: String
    let password: String

    /// Message the watch sends to ask the phone for its saved login.
    static var request: [String: Any] { ["request": "login"] }

    static func isRequest(_ message: [String: Any]) -> Bool {
        message["request"] as? String == "login"
    }

    /// What the phone sends when it has no saved login. It replaces the previous
    /// context, so the password doesn't linger there after logging out.
    static var none: [String: Any] { ["loggedOut": true] }

    var dictionary: [String: Any] {
        ["username": username, "password": password]
    }

    init?(username: String?, password: String?) {
        guard let username, let password, !username.isEmpty, !password.isEmpty else { return nil }
        self.username = username
        self.password = password
    }

    init?(dictionary: [String: Any]) {
        self.init(username: dictionary["username"] as? String,
                  password: dictionary["password"] as? String)
    }
}
