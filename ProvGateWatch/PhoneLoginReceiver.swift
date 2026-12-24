import Foundation
import WatchConnectivity

/// Gets the login from the iPhone app. See WatchLoginSender on the phone side.
/// The phone only announces that it has a login; the login itself comes in a direct reply.
final class PhoneLoginReceiver: NSObject {
    enum Answer {
        case login(WatchLogin)
        case noLogin
        case unreachable
    }

    /// The phone announced a login, or came within reach.
    var onChange: (() -> Void)?

    /// Revision of the login the phone last announced, or nil if it has none.
    var offeredRevision: String? {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return nil }
        return WatchLogin.offeredRevision(in: WCSession.default.receivedApplicationContext)
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Asks the phone for its login. This wakes the iPhone app if needed.
    func requestLogin() async -> Answer {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return .unreachable }
        return await withCheckedContinuation { continuation in
            session.sendMessage(WatchLogin.request, replyHandler: { @Sendable reply in
                continuation.resume(returning: WatchLogin(dictionary: reply).map(Answer.login) ?? .noLogin)
            }, errorHandler: { @Sendable _ in
                continuation.resume(returning: .unreachable)
            })
        }
    }
}

extension PhoneLoginReceiver: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.onChange?() }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.onChange?() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.onChange?() }
    }
}
