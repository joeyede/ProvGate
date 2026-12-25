import Foundation
import WatchConnectivity

/// Gets the login from the iPhone app. See WatchLoginSender on the phone side.
/// The phone only announces that it has a login; the login itself comes in a direct reply.
final class PhoneLoginReceiver: NSObject, PhoneLoginSource {
    var onChange: (() -> Void)?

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
    /// Asking again is harmless: this only reads the login.
    func requestLogin(patience: Duration) async -> PhoneLoginAnswer {
        let deadline = ContinuousClock.now + patience
        while true {
            let answer = await askOnce()
            guard case .unreachable = answer, ContinuousClock.now < deadline, !Task.isCancelled else { return answer }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func askOnce() async -> PhoneLoginAnswer {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return .unreachable }
        return await withCheckedContinuation { continuation in
            session.sendMessage(WatchLogin.request, replyHandler: { @Sendable reply in
                continuation.resume(returning: WatchLogin(dictionary: reply).map(PhoneLoginAnswer.login) ?? .noLogin)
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
