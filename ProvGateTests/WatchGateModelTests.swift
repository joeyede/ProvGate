import Foundation
import Testing
@testable import ProvGate

// MARK: - Logic of the Apple Watch app
// WatchGateModel and RelayClient belong to the watch app; this target compiles them too.

@MainActor
private final class FakePhone: PhoneLoginSource {
    var onChange: (() -> Void)?
    var offeredRevision: String?
    var answer: PhoneLoginAnswer = .unreachable
    private(set) var requests = 0

    func activate() {}
    func requestLogin(patience: Duration) async -> PhoneLoginAnswer {
        requests += 1
        return answer
    }
}

private final class FakeRelay: GateRelay, @unchecked Sendable {
    struct Command: Equatable { let action: String; let id: String; let dryRun: Bool }

    // Only used from the main actor, one call at a time.
    var goodPassword = "good"
    var statusError: RelayError?
    var commandError: RelayError?
    var duringCommand: (@MainActor () async -> Void)?
    private(set) var commands: [Command] = []
    private(set) var statusCalls = 0

    @MainActor func status(login: WatchLogin, dryRun: Bool) async throws -> GatePresence {
        statusCalls += 1
        if let statusError { throw statusError }
        guard login.password == goodPassword else { throw RelayError.badLogin }
        return .online
    }

    @MainActor func command(_ action: String, id: String, login: WatchLogin, dryRun: Bool) async throws {
        commands.append(Command(action: action, id: id, dryRun: dryRun))
        await duringCommand?()
        if let commandError { throw commandError }
    }
}

@MainActor
@Suite(.serialized)
struct WatchGateModelTests {
    private let phone = FakePhone()
    private let relay = FakeRelay()

    /// Runs with a fresh Keychain entry and settings. `saved` is the password the watch starts with.
    private func withModel(saved: String? = nil, _ body: (WatchGateModel, CredentialsStore) async -> Void) async {
        let name = "ProvGate.WatchGateModelTests.\(UUID().uuidString)"
        let store = CredentialsStore(service: name, userDefaultsSuite: name)
        let defaults = UserDefaults(suiteName: name)!
        defer {
            store.clear()
            defaults.removePersistentDomain(forName: name)
        }
        if let saved { store.save(username: "u", password: saved, rememberMe: true) }
        await body(WatchGateModel(phone: phone, relay: relay, store: store, defaults: defaults), store)
    }

    private func offer(_ password: String, revision: String) {
        phone.offeredRevision = revision
        phone.answer = WatchLogin(username: "u", password: password).map(PhoneLoginAnswer.login) ?? .noLogin
    }

    // MARK: Login from the phone

    @Test func wrongPhoneLoginDoesNotReplaceAWorkingOne() async {
        await withModel(saved: "good") { model, store in
            offer("mistyped", revision: "r1")
            await model.becameActive()
            #expect(model.isLoggedIn)
            #expect(store.load().password == "good")
            // It isn't tried again: repeated bad logins would lock the watch out.
            let asked = phone.requests
            await model.becameActive()
            #expect(phone.requests == asked)
        }
    }

    @Test func correctedPhoneLoginIsTaken() async {
        await withModel(saved: "good") { model, store in
            offer("mistyped", revision: "r1")
            await model.becameActive()
            relay.goodPassword = "new"
            offer("new", revision: "r2")
            await model.becameActive()
            #expect(model.isLoggedIn)
            #expect(store.load().password == "new")
            #expect(model.gate == .online)
        }
    }

    @Test func wrongPhoneLoginOnAnEmptyWatchIsTriedOnce() async {
        await withModel { model, _ in
            offer("mistyped", revision: "r1")
            await model.becameActive()
            await model.becameActive()
            #expect(!model.isLoggedIn)
            #expect(model.loginError != nil)
            #expect(relay.statusCalls == 1)
        }
    }

    @Test func phoneLoginWaitsWhenTheRelayIsOutOfReach() async {
        await withModel(saved: "old") { model, store in
            relay.statusError = .unreachable
            offer("good", revision: "r1")
            await model.becameActive()
            #expect(store.load().password == "old")
            relay.statusError = nil
            await model.becameActive()
            #expect(store.load().password == "good")
        }
    }

    @Test func loggingOutIsShownAndStays() async {
        await withModel(saved: "good") { model, store in
            offer("good", revision: "r1")
            model.logOut()
            #expect(model.justLoggedOut)
            #expect(store.load().password == nil)
            await model.becameActive()
            #expect(!model.isLoggedIn)
            await model.useiPhoneLogin()
            #expect(model.isLoggedIn)
            #expect(!model.justLoggedOut)
        }
    }

    // MARK: Commands

    @Test func everyTapHasItsOwnID() async {
        await withModel(saved: "good") { model, _ in
            await model.send("full", label: "Full Open")
            await model.send("full", label: "Full Open")
            #expect(relay.commands.count == 2)
            #expect(Set(relay.commands.map(\.id)).count == 2)
        }
    }

    @Test func aTapWhileSendingIsIgnored() async {
        await withModel(saved: "good") { model, _ in
            relay.duringCommand = { await model.send("full", label: "Full Open") }
            await model.send("full", label: "Full Open")
            #expect(relay.commands.count == 1)
        }
    }

    @Test func outsideSwapsOnlyLeftAndRight() async {
        await withModel(saved: "good") { model, _ in
            model.isOutsideView = true
            for action in ["left", "right", "full", "pedestrian"] { await model.send(action, label: action) }
            #expect(relay.commands.map(\.action) == ["right", "left", "full", "pedestrian"])
        }
    }

    @Test func dryRunSwitchDecidesTheMode() async {
        await withModel(saved: "good") { model, _ in
            for dryRun in [true, false] {
                model.isDryRun = dryRun
                await model.send("full", label: "Full Open")
            }
            #expect(relay.commands.map(\.dryRun) == [true, false])
        }
    }

    @Test func unknownOutcomeStaysUntilDismissed() async {
        await withModel(saved: "good") { model, _ in
            model.successDuration = .milliseconds(20)
            model.failureDuration = .milliseconds(20)
            relay.commandError = .noReply
            await model.send("full", label: "Full Open")
            try? await Task.sleep(for: .milliseconds(200))
            #expect(model.notice?.kind == .warning)
            model.dismissNotice()
            #expect(model.notice == nil)

            relay.commandError = .gateFailed
            await model.send("full", label: "Full Open")
            #expect(model.notice?.kind == .failure)
            try? await Task.sleep(for: .milliseconds(200))
            #expect(model.notice == nil)
        }
    }

    @Test func offlineGateIsShownAsOffline() async {
        await withModel(saved: "good") { model, _ in
            await model.refresh()
            #expect(model.gate == .online)
            relay.commandError = .gateOffline
            await model.send("full", label: "Full Open")
            #expect(model.gate == .offline)
        }
    }

    @Test func rejectedCommandLogsOutOnlyIfTheLoginIsStillTheSame() async {
        await withModel(saved: "old") { model, store in
            relay.commandError = .badLogin
            relay.duringCommand = { store.save(username: "u", password: "good", rememberMe: true) }
            await model.send("full", label: "Full Open")
            #expect(model.isLoggedIn)
            #expect(store.load().password == "good")
            #expect(model.notice?.kind == .failure)

            relay.duringCommand = nil
            await model.send("full", label: "Full Open")
            #expect(!model.isLoggedIn)
            #expect(model.loginError != nil)
        }
    }

    // MARK: Relay answers

    @Test func unknownAnswersToACommandMeanUnknownOutcome() {
        #expect(RelayClient.error(forCode: nil, isCommand: true) == .noReply)
        #expect(RelayClient.error(forCode: "no_reply", isCommand: true) == .noReply)
        #expect(RelayClient.error(forTransport: URLError(.timedOut), isCommand: true) == .noReply)
        #expect(RelayClient.error(forTransport: URLError(.networkConnectionLost), isCommand: true) == .noReply)
        #expect(RelayClient.error(forCode: "broker_unreachable", isCommand: true) == .unreachable)
        #expect(RelayClient.error(forTransport: URLError(.notConnectedToInternet), isCommand: true) == .unreachable)
        #expect(RelayClient.error(forCode: "bad_login", isCommand: true) == .badLogin)
    }
}
