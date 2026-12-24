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

    /// Tells the watch that the phone has a login, without containing it. WatchConnectivity
    /// keeps this message in a file on both devices, so the login itself must never go in it.
    static func offer(revision: String) -> [String: Any] { ["loginRevision": revision] }

    static func offeredRevision(in context: [String: Any]) -> String? {
        context["loginRevision"] as? String
    }

    /// What the phone sends when it has no saved login.
    static var none: [String: Any] { ["loggedOut": true] }

    /// The login itself. Only for a direct reply to the watch's request.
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

/// When the watch takes the login from the iPhone without being asked.
nonisolated enum PhoneLoginPolicy: String {
    case always    // normal
    case newOnly   // the last one was rejected: wait for a different one
    case never     // the user logged out on the watch

    /// - Parameters:
    ///   - offered: revision the phone last announced, if it has a login
    ///   - handled: revision on offer when the watch last got a login, typed or from the phone
    func shouldAsk(offered: String?, handled: String?, isLoggedIn: Bool) -> Bool {
        guard let offered, self != .never else { return false }
        if offered != handled { return true }
        // An offer already dealt with only fills a gap. It must not replace a login
        // typed on the watch since then.
        return self == .always && !isLoggedIn
    }
}
