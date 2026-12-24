import Foundation
import Observation

/// State and actions of the watch app. The login lives in the watch's own Keychain,
/// so once it is there the app works without the iPhone.
@Observable
final class WatchGateModel {

    struct Notice: Equatable {
        enum Kind { case success, warning, failure }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    private(set) var isLoggedIn = false
    private(set) var isBusy = false
    private(set) var loginError: String?
    private(set) var gate: GatePresence = .unknown
    private(set) var isChecking = false
    private(set) var statusError: String?
    private(set) var sendingAction: String?
    private(set) var notice: Notice?

    var isOutsideView: Bool {
        didSet { defaults.set(isOutsideView, forKey: Key.outside) }
    }
    var isDryRun: Bool {
        didSet {
            defaults.set(isDryRun, forKey: Key.dryRun)
            gate = .unknown
        }
    }

    private enum Key {
        static let outside = "provgate.watch.isOutsideView"
        static let dryRun = "provgate.watch.isDryRun"
        static let phoneLogin = "provgate.watch.phoneLogin"
        static let handledRevision = "provgate.watch.handledRevision"
    }

    @ObservationIgnored private let store: CredentialsStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let relay: RelayClient
    @ObservationIgnored private let phone = PhoneLoginReceiver()
    @ObservationIgnored private var isAskingPhone = false

    init(store: CredentialsStore = CredentialsStore(service: "ProvGate.Watch"),
         defaults: UserDefaults = .standard,
         relay: RelayClient = RelayClient()) {
        #if DEBUG
        // Builds run from Xcode start in dry run, so testing can't move the real gate.
        defaults.register(defaults: [Key.dryRun: true])
        #endif
        self.store = store
        self.defaults = defaults
        self.relay = relay
        self.isOutsideView = defaults.bool(forKey: Key.outside)
        self.isDryRun = defaults.bool(forKey: Key.dryRun)
        self.isLoggedIn = savedLogin != nil
    }

    private var savedLogin: WatchLogin? {
        let saved = store.load()
        return WatchLogin(username: saved.username, password: saved.password)
    }

    private var phoneLogin: PhoneLoginPolicy {
        get { defaults.string(forKey: Key.phoneLogin).flatMap(PhoneLoginPolicy.init(rawValue:)) ?? .always }
        set { defaults.set(newValue.rawValue, forKey: Key.phoneLogin) }
    }

    /// The phone's announcement that was current when the watch last got a login.
    private var handledRevision: String? {
        get { defaults.string(forKey: Key.handledRevision) }
        set { defaults.set(newValue, forKey: Key.handledRevision) }
    }

    // MARK: - Lifecycle

    func start() {
        phone.onChange = { [weak self] in Task { await self?.takePhoneLoginIfOffered() } }
        phone.activate()
    }

    func becameActive() async {
        await takePhoneLoginIfOffered()
        if isLoggedIn { await refresh() }
    }

    // MARK: - Login

    /// Asks the phone for its login if it announced one the watch should take.
    /// If the phone is out of reach, the next change or app opening tries again.
    private func takePhoneLoginIfOffered() async {
        guard !isAskingPhone, !isBusy, shouldAskPhone else { return }
        isAskingPhone = true
        defer { isAskingPhone = false }
        let revision = phone.offeredRevision
        guard case .login(let login) = await phone.requestLogin() else { return }
        // The user may have logged in or out on the watch while the phone was answering.
        guard !isBusy, shouldAskPhone else { return }
        guard login != savedLogin else {
            handledRevision = revision
            return
        }
        accept(login, revision: revision)
        await refresh()
    }

    private var shouldAskPhone: Bool {
        phoneLogin.shouldAsk(offered: phone.offeredRevision, handled: handledRevision, isLoggedIn: isLoggedIn)
    }

    /// "Use iPhone login" button.
    func useiPhoneLogin() async {
        guard !isBusy else { return }
        isBusy = true
        loginError = nil
        defer { isBusy = false }
        switch await phone.requestLogin() {
        case .login(let login):
            await verify(login)
        case .noLogin:
            loginError = "Log in to ProvGate on your iPhone with Remember me on, then try again"
        case .unreachable:
            loginError = "Can't reach your iPhone. Keep it nearby with ProvGate installed, then try again"
        }
    }

    func logIn(username: String, password: String) async {
        guard !isBusy,
              let login = WatchLogin(username: username.trimmingCharacters(in: .whitespaces),
                                     password: password.trimmingCharacters(in: .whitespaces))
        else { return }
        isBusy = true
        loginError = nil
        defer { isBusy = false }
        await verify(login)
    }

    private func verify(_ login: WatchLogin) async {
        do {
            gate = try await relay.status(login: login, dryRun: isDryRun)
            statusError = nil
            accept(login, revision: phone.offeredRevision)
        } catch {
            loginError = Self.text(for: error)
        }
    }

    private func accept(_ login: WatchLogin, revision: String?) {
        handledRevision = revision
        store.save(username: login.username, password: login.password, rememberMe: true)
        phoneLogin = .always
        loginError = nil
        isLoggedIn = true
    }

    func logOut() {
        forgetLogin(phoneLogin: .never)
        loginError = nil
    }

    private func forgetLogin(phoneLogin policy: PhoneLoginPolicy) {
        store.clear()
        phoneLogin = policy
        isLoggedIn = false
        gate = .unknown
        statusError = nil
        notice = nil
    }

    /// The broker refused the saved login, so it is no longer valid.
    private func loginRejected() {
        forgetLogin(phoneLogin: .newOnly)
        loginError = RelayError.badLogin.message
    }

    // MARK: - Gate

    /// Reads the gate status. Opening the app calls this, which also wakes the relay
    /// so the first tap doesn't wait for it to start.
    func refresh() async {
        guard !isChecking, let login = savedLogin else { return }
        let wasDryRun = isDryRun
        isChecking = true
        let result: Result<GatePresence, RelayError>
        do {
            result = .success(try await relay.status(login: login, dryRun: wasDryRun))
        } catch {
            result = .failure(error as? RelayError ?? .unreachable)
        }
        isChecking = false

        // The login or dry-run setting changed while we were waiting: ask again.
        guard wasDryRun == isDryRun, login == savedLogin else { return await refresh() }

        switch result {
        case .success(let state):
            gate = state
            statusError = nil
        case .failure(.badLogin):
            loginRejected()
        case .failure(let error):
            gate = .unknown
            statusError = error.message
        }
    }

    func send(_ action: String, label: String) async {
        guard sendingAction == nil, let login = savedLogin else { return }
        sendingAction = action
        notice = nil
        defer { sendingAction = nil }
        let actual = GateHelpers.resolvedAction(action, isOutsideView: isOutsideView)
        do {
            try await relay.command(actual, login: login, dryRun: isDryRun)
            show(.success, "\(label): done")
            gate = .online
            statusError = nil
        } catch let error as RelayError {
            switch error {
            case .badLogin: loginRejected()
            case .noReply:  show(.warning, error.message)
            default:        show(.failure, error.message)
            }
        } catch {
            show(.failure, Self.text(for: error))
        }
    }

    private func show(_ kind: Notice.Kind, _ text: String) {
        let new = Notice(kind: kind, text: text)
        notice = new
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind == .success ? 4 : 10))
            guard let self, self.notice?.id == new.id else { return }
            self.notice = nil
        }
    }

    private static func text(for error: Error) -> String {
        (error as? RelayError ?? .unreachable).message
    }
}
