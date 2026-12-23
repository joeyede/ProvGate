import Foundation
import WatchConnectivity

/// Receives the login from the iPhone app. See WatchLoginSender on the phone side.
final class PhoneLoginReceiver: NSObject {
    /// `isNew` is false for a login that was delivered during an earlier run.
    var onLogin: ((_ login: WatchLogin, _ isNew: Bool) -> Void)?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Asks the phone directly, then falls back to the last login it delivered.
    func requestLogin() async -> WatchLogin? {
        let session = WCSession.default
        guard session.activationState == .activated else { return nil }
        if session.isReachable {
            let answer: (reached: Bool, login: WatchLogin?) = await withCheckedContinuation { continuation in
                session.sendMessage(WatchLogin.request, replyHandler: { @Sendable reply in
                    continuation.resume(returning: (true, WatchLogin(dictionary: reply)))
                }, errorHandler: { @Sendable _ in
                    continuation.resume(returning: (false, nil))
                })
            }
            if answer.reached { return answer.login }
        }
        return WatchLogin(dictionary: session.receivedApplicationContext)
    }
}

extension PhoneLoginReceiver: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard let login = WatchLogin(dictionary: session.receivedApplicationContext) else { return }
        Task { @MainActor in self.onLogin?(login, false) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let login = WatchLogin(dictionary: applicationContext) else { return }
        Task { @MainActor in self.onLogin?(login, true) }
    }
}
