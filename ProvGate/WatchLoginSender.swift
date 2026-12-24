import Foundation
import WatchConnectivity

/// Gives the watch app the login saved on this iPhone, so nobody has to type it on the watch.
/// The watch then keeps its own copy and no longer needs the phone.
///
/// Only a login saved with "Remember me" is shared. Logging out here does not log the
/// watch out: it is independent and has its own Log out button.
final class WatchLoginSender: NSObject {
    private let store: CredentialsStore

    init(store: CredentialsStore = CredentialsStore(keychainAccessGroup: GateHelpers.appGroup,
                                                    userDefaultsSuite: GateHelpers.appGroup)) {
        self.store = store
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Announces that there is a saved login, or that there is none. The watch then asks for it.
    /// The system delivers this when the watch app next runs.
    func push() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isWatchAppInstalled else { return }
        try? session.updateApplicationContext(announcement())
    }

    /// Stored in a file by WatchConnectivity on both devices: must not contain the login.
    func announcement() -> [String: Any] {
        savedLogin() == nil ? WatchLogin.none : WatchLogin.offer(revision: store.revision())
    }

    /// Answer to the watch's request. Goes straight to the watch app and is not stored on the way.
    func reply() -> [String: Any] {
        savedLogin()?.dictionary ?? WatchLogin.none
    }

    private func savedLogin() -> WatchLogin? {
        let saved = store.load()
        guard saved.rememberMe else { return nil }
        return WatchLogin(username: saved.username, password: saved.password)
    }
}

extension WatchLoginSender: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.push() }
    }

    // The watch app was installed or removed.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.push() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    // The user switched to another watch: reconnect to the new one.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in self.activate() }
    }

    // The watch asked for the login. This also wakes the app in the background.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard WatchLogin.isRequest(message) else {
            replyHandler(WatchLogin.none)
            return
        }
        nonisolated(unsafe) let send = replyHandler
        Task { @MainActor in send(self.reply()) }
    }
}
