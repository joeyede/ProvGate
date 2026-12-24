import Foundation
import Testing
@testable import ProvGate

// MARK: - Login shared with the Apple Watch app

@MainActor
struct WatchLoginTests {
    @Test func loginSurvivesTheTrip() {
        let login = WatchLogin(username: "joey", password: "p:ä 1")
        #expect(login != nil)
        #expect(login.flatMap { WatchLogin(dictionary: $0.dictionary) } == login)
    }

    @Test func incompleteLoginsAreIgnored() {
        #expect(WatchLogin(username: "joey", password: nil) == nil)
        #expect(WatchLogin(username: "", password: "x") == nil)
        #expect(WatchLogin(dictionary: ["username": "joey"]) == nil)
        #expect(WatchLogin(dictionary: WatchLogin.none) == nil)
        #expect(WatchLogin(dictionary: [:]) == nil)
    }

    private func withSender(_ body: (WatchLoginSender, CredentialsStore) -> Void) {
        let store = CredentialsStore(service: "ProvGate.WatchLoginTests.\(UUID().uuidString)")
        defer { store.clear() }
        body(WatchLoginSender(store: store), store)
    }

    /// WatchConnectivity saves the announcement in a file, so the login must not be in it.
    @Test func announcementNeverContainsTheLogin() {
        withSender { sender, store in
            store.save(username: "gate-user", password: "s3cret-pw", rememberMe: true)
            let announcement = sender.announcement()
            #expect(WatchLogin.offeredRevision(in: announcement) != nil)
            #expect(announcement.count == 1)
            #expect(WatchLogin(dictionary: announcement) == nil)
            #expect(!"\(announcement)".contains("gate-user"))
            #expect(!"\(announcement)".contains("s3cret-pw"))
        }
    }

    @Test func loginIsGivenOnlyInTheReply() {
        withSender { sender, store in
            store.save(username: "gate-user", password: "s3cret-pw", rememberMe: true)
            #expect(WatchLogin(dictionary: sender.reply()) == WatchLogin(username: "gate-user", password: "s3cret-pw"))
        }
    }

    @Test func nothingIsOfferedWithoutARememberedLogin() {
        withSender { sender, store in
            #expect(WatchLogin.offeredRevision(in: sender.announcement()) == nil)
            #expect(WatchLogin(dictionary: sender.reply()) == nil)
            store.save(username: "u", password: "p", rememberMe: true)
            store.clear()
            #expect(WatchLogin.offeredRevision(in: sender.announcement()) == nil)
            #expect(WatchLogin(dictionary: sender.reply()) == nil)
        }
    }

    @Test func revisionChangesOnlyWithTheLogin() {
        withSender { _, store in
            store.save(username: "u", password: "p", rememberMe: true)
            let first = store.revision()
            store.save(username: "u", password: "p", rememberMe: true)
            #expect(store.revision() == first)
            store.save(username: "u", password: "new", rememberMe: true)
            let second = store.revision()
            #expect(second != first)
            store.clear()
            store.save(username: "u", password: "new", rememberMe: true)
            #expect(store.revision() != second)
        }
    }

    @Test func watchAsksForANewLoginUnlessLoggedOutThere() {
        for loggedIn in [true, false] {
            #expect(PhoneLoginPolicy.always.shouldAsk(offered: "b", handled: "a", isLoggedIn: loggedIn))
            #expect(PhoneLoginPolicy.newOnly.shouldAsk(offered: "b", handled: "a", isLoggedIn: loggedIn))
            #expect(!PhoneLoginPolicy.never.shouldAsk(offered: "b", handled: "a", isLoggedIn: loggedIn))
        }
    }

    @Test func handledOfferOnlyFillsAGap() {
        #expect(PhoneLoginPolicy.always.shouldAsk(offered: "a", handled: "a", isLoggedIn: false))
        // Must not replace a login typed on the watch.
        #expect(!PhoneLoginPolicy.always.shouldAsk(offered: "a", handled: "a", isLoggedIn: true))
        // The broker rejected this one: don't try it again.
        #expect(!PhoneLoginPolicy.newOnly.shouldAsk(offered: "a", handled: "a", isLoggedIn: false))
    }

    @Test func watchDoesNotAskWithoutAnOffer() {
        for policy in [PhoneLoginPolicy.always, .newOnly, .never] {
            #expect(!policy.shouldAsk(offered: nil, handled: nil, isLoggedIn: false))
            #expect(!policy.shouldAsk(offered: nil, handled: "a", isLoggedIn: false))
        }
    }

    @Test func requestIsRecognised() {
        #expect(WatchLogin.isRequest(WatchLogin.request))
        #expect(!WatchLogin.isRequest(["request": "other"]))
    }
}
