import Foundation
import Observation
#if canImport(ProvGate)
@testable import ProvGate // only in ProvGateTests, which compiles this file too
#endif

/// What the model needs from the relay.
protocol GateRelay: Sendable {
    func status(login: WatchLogin, dryRun: Bool) async throws -> GatePresence
    func command(_ action: String, id: String, login: WatchLogin, dryRun: Bool) async throws
}

enum PhoneLoginAnswer: Sendable {
    case login(WatchLogin)
    case noLogin
    case unreachable
}

/// What the model needs from the iPhone app.
@MainActor
protocol PhoneLoginSource: AnyObject {
    /// The phone announced a login, or came within reach.
    var onChange: (() -> Void)? { get set }
    /// Revision of the login the phone last announced, or nil if it has none.
    var offeredRevision: String? { get }
    func activate()
    /// Asks the phone for its login, trying for up to `patience` while it is out of reach.
    func requestLogin(patience: Duration) async -> PhoneLoginAnswer
}

/// State and actions of the watch app. The login lives in the watch's own Keychain,
/// so once it is there the app works without the iPhone.
@MainActor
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
    private(set) var justLoggedOut = false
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
    @ObservationIgnored private let relay: any GateRelay
    @ObservationIgnored private let phone: any PhoneLoginSource
    /// How long results stay on screen; shortened in tests.
    @ObservationIgnored var successDuration: Duration = .seconds(4)
    @ObservationIgnored var failureDuration: Duration = .seconds(10)
    @ObservationIgnored private var isAskingPhone = false

    init(phone: any PhoneLoginSource,
         relay: any GateRelay = RelayClient(),
         store: CredentialsStore = CredentialsStore(service: "ProvGate.Watch"),
         defaults: UserDefaults = .standard) {
        #if DEBUG
        // Builds run from Xcode start in dry run, so testing can't move the real gate.
        defaults.register(defaults: [Key.dryRun: true])
        #endif
        self.store = store
        self.defaults = defaults
        self.relay = relay
        self.phone = phone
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
    /// If the phone or the relay is out of reach, the next change or app opening tries again.
    /// The login is checked first: a mistyped one on the phone must not replace one that works.
    private func takePhoneLoginIfOffered() async {
        guard !isAskingPhone, !isBusy, shouldAskPhone else { return }
        isAskingPhone = true
        defer { isAskingPhone = false }
        let revision = phone.offeredRevision
        guard case .login(let login) = await phone.requestLogin(patience: .zero) else { return }
        // The user may have logged in or out on the watch while the phone was answering.
        guard !isBusy, shouldAskPhone else { return }
        guard login != savedLogin else {
            handledRevision = revision
            return
        }
        let wasDryRun = isDryRun
        let state: GatePresence
        do {
            state = try await relay.status(login: login, dryRun: wasDryRun)
        } catch {
            guard error as? RelayError == .badLogin, !isBusy, shouldAskPhone else { return }
            handledRevision = revision // don't try this one again
            if !isLoggedIn {
                phoneLogin = .newOnly
                loginError = "The login saved on your iPhone doesn't work. Log in again there, or here"
            }
            return
        }
        guard !isBusy, shouldAskPhone else { return }
        accept(login, revision: revision)
        guard wasDryRun == isDryRun else { return await refresh() }
        gate = state
        statusError = nil
    }

    private var shouldAskPhone: Bool {
        phoneLogin.shouldAsk(offered: phone.offeredRevision, handled: handledRevision, isLoggedIn: isLoggedIn)
    }

    /// "Use iPhone login" button.
    func useiPhoneLogin() async {
        guard !isBusy else { return }
        isBusy = true
        loginError = nil
        justLoggedOut = false
        defer { isBusy = false }
        // The phone is often out of reach for the first few seconds after the watch wakes.
        switch await phone.requestLogin(patience: .seconds(8)) {
        case .login(let login):
            await verify(login)
        case .noLogin:
            loginError = "Log in to ProvGate on your iPhone with Remember me on, then try again"
        case .unreachable:
            loginError = "Can't reach your iPhone. Open ProvGate on it, keep it nearby and try again"
        }
    }

    func logIn(username: String, password: String) async {
        guard !isBusy,
              let login = WatchLogin(username: username.trimmingCharacters(in: .whitespaces),
                                     password: password.trimmingCharacters(in: .whitespaces))
        else { return }
        isBusy = true
        loginError = nil
        justLoggedOut = false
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
        justLoggedOut = false
        isLoggedIn = true
    }

    func logOut() {
        forgetLogin(phoneLogin: .never)
        loginError = nil
        justLoggedOut = true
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
            // One ID per tap: the gate ignores a second command with the same one.
            try await relay.command(actual, id: UUID().uuidString, login: login, dryRun: isDryRun)
            show(.success, "\(label): done")
            gate = .online
            statusError = nil
        } catch let error as RelayError {
            switch error {
            case .badLogin where login == savedLogin:
                loginRejected()
            case .badLogin:
                // A new login arrived while this was on its way: keep it.
                show(.failure, "Login was updated. Nothing sent, try again")
            case .noReply:
                let time = Date.now.formatted(date: .omitted, time: .shortened)
                show(.warning, "\(label), \(time): no reply. Check the gate")
            case .gateOffline:
                gate = .offline
                statusError = nil
                show(.failure, error.message)
            default:
                show(.failure, error.message)
            }
        } catch {
            show(.failure, Self.text(for: error))
        }
    }

    func dismissNotice() {
        notice = nil
    }

    private func show(_ kind: Notice.Kind, _ text: String) {
        let new = Notice(kind: kind, text: text)
        notice = new
        // The gate may have moved: that stays on screen until dismissed or the next press.
        guard kind != .warning else { return }
        let duration = kind == .success ? successDuration : failureDuration
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, self.notice?.id == new.id else { return }
            self.notice = nil
        }
    }

    private static func text(for error: Error) -> String {
        (error as? RelayError ?? .unreachable).message
    }
}
