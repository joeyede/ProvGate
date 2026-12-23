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

    @Test func onlyARememberedLoginIsShared() {
        let remembered = Credentials(username: "joey", password: "pw", rememberMe: true)
        let notRemembered = Credentials(username: "joey", password: "pw", rememberMe: false)
        #expect(WatchLogin(dictionary: WatchLoginSender.context(for: remembered)) != nil)
        #expect(WatchLogin(dictionary: WatchLoginSender.context(for: notRemembered)) == nil)
    }

    @Test func loggedOutContextCarriesNoPassword() {
        let context = WatchLoginSender.context(for: Credentials(username: nil, password: nil, rememberMe: false))
        #expect(context["password"] == nil)
        #expect(context["username"] == nil)
    }

    @Test func requestIsRecognised() {
        #expect(WatchLogin.isRequest(WatchLogin.request))
        #expect(!WatchLogin.isRequest(["request": "other"]))
    }
}
