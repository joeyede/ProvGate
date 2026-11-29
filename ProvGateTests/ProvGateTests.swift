import Foundation
import Testing
import CocoaMQTT
import UIKit
@testable import ProvGate

// MARK: - Helpers

/// Isolated credential store for tests — never touches the real app-group keychain.
private func testStore() -> CredentialsStore {
    CredentialsStore(service: "ProvGate.MQTT.test")
}

// MARK: - Left/right action swap

struct ActionSwapTests {
    @Test func insideViewPreservesLeftRight() {
        #expect(MQTTManager.resolvedAction("left",  isOutsideView: false) == "left")
        #expect(MQTTManager.resolvedAction("right", isOutsideView: false) == "right")
    }

    @Test func outsideViewSwapsLeftRight() {
        #expect(MQTTManager.resolvedAction("left",  isOutsideView: true) == "right")
        #expect(MQTTManager.resolvedAction("right", isOutsideView: true) == "left")
    }

    @Test func nonDirectionalActionsAreUnaffected() {
        #expect(MQTTManager.resolvedAction("pedestrian", isOutsideView: true)  == "pedestrian")
        #expect(MQTTManager.resolvedAction("full",       isOutsideView: true)  == "full")
        #expect(MQTTManager.resolvedAction("pedestrian", isOutsideView: false) == "pedestrian")
    }
}

// MARK: - Home Screen Quick Actions

struct QuickActionTests {
    @Test func actionMappingUsesInsidePerspective() {
        #expect(QuickActions.Kind.open.action       == "full")
        #expect(QuickActions.Kind.pedestrian.action == "pedestrian")
        // Inside perspective: no left↔right swap.
        #expect(QuickActions.Kind.left.action  == "left")
        #expect(QuickActions.Kind.right.action == "right")
    }

    @Test func shortcutTypesAreUniqueAndRoundTrip() {
        let types = QuickActions.Kind.allCases.map(\.rawValue)
        #expect(Set(types).count == types.count)
        for kind in QuickActions.Kind.allCases {
            #expect(QuickActions.Kind(rawValue: kind.shortcutItem.type) == kind)
        }
    }

    @Test func unknownShortcutTypeIsNotHandled() {
        let unknown = UIApplicationShortcutItem(type: "BitChor.ProvGate.quickaction.bogus", localizedTitle: "x")
        #expect(QuickActions.handle(unknown) == false)
    }
}

// MARK: - Topic prefix (dry run safety)

struct TopicPrefixTests {
    @Test func dryRunOnUsesDryRunPrefix() {
        #expect(GateHelpers.topicPrefix(isDryRun: true) == "gate/test")
    }

    @Test func dryRunOffUsesRealPrefix() {
        #expect(GateHelpers.topicPrefix(isDryRun: false) == "gate")
    }

    @Test func dryRunPrefixNeverEqualsRealPrefix() {
        #expect(GateHelpers.topicPrefix(isDryRun: true) != GateHelpers.topicPrefix(isDryRun: false))
    }
}

// MARK: - Correlation ID encoding

struct CorrelationIdTests {
    @Test func encodingHasCorrectLengthPrefix() {
        let id = "hello"
        let encoded = MQTTManager.encodeCorrelationId(id)
        let expectedLength = id.utf8.count
        #expect(encoded[0] == UInt8(expectedLength >> 8))
        #expect(encoded[1] == UInt8(expectedLength & 0xFF))
        #expect(encoded.count == 2 + expectedLength)
    }

    @Test func uuidRoundTrip() {
        let id = "123e4567-e89b-12d3-a456-426614174000"
        let encoded = MQTTManager.encodeCorrelationId(id)
        let rawBytes = Array(encoded.dropFirst(2))
        let decoded = String(bytes: rawBytes, encoding: .utf8)
        #expect(decoded == id)
    }
}

// MARK: - Credential-sensitive tests
// Serialized so keychain reads/writes don't race across suites.

@Suite(.serialized)
struct CredentialSensitiveTests {

    // MARK: CredentialsStore

    struct CredentialsStoreTests {
        let store = testStore()
        init() { store.clear() }

        @Test func freshStoreReturnsNilCredentials() {
            let c = store.load()
            #expect(c.username == nil)
            #expect(c.password == nil)
            #expect(c.rememberMe == false)
        }

        @Test func saveAndLoadRoundTrip() {
            store.save(username: "testuser", password: "s3cret", rememberMe: true)
            let c = store.load()
            #expect(c.username == "testuser")
            #expect(c.password == "s3cret")
            #expect(c.rememberMe == true)
        }

        @Test func clearRemovesAllCredentials() {
            store.save(username: "testuser", password: "s3cret", rememberMe: true)
            store.clear()
            let c = store.load()
            #expect(c.username == nil)
            #expect(c.password == nil)
            #expect(c.rememberMe == false)
        }
    }

    // MARK: scheduleReconnect backoff and state transitions

    @MainActor
    struct ScheduleReconnectTests {
        let store = testStore()
        init() { store.clear() }

        @Test func noCredentialsGuardTransitionsToDisconnected() {
            let manager = MQTTManager(store: store)
            manager.testHook_scheduleReconnect()
            #expect(manager.connectionState == .disconnected)
            #expect(manager.statusMessage == "Disconnected")
        }

        @Test func firstCallGoesToReconnectingAndIncrementsAttempt() {
            let manager = MQTTManager(store: store)
            store.save(username: "u", password: "p", rememberMe: true)
            manager.testHook_scheduleReconnect()
            #expect(manager.connectionState == .reconnecting)
            #expect(manager.reconnectAttempt == 1)
            manager.disconnect()
        }

        @Test func exceedingMaxAttemptsTransitionsToDisconnectedWithError() {
            let manager = MQTTManager(store: store)
            store.save(username: "u", password: "p", rememberMe: true)
            for _ in 0...MQTTManager.maxReconnectAttempts {
                manager.testHook_scheduleReconnect()
            }
            #expect(manager.connectionState == .disconnected)
            #expect(manager.connectionError != nil)
            manager.disconnect()
        }
    }

    // MARK: sendingAction guards

    @MainActor
    struct SendingActionTests {
        let store = testStore()
        init() { store.clear() }

        @Test func sendingActionIsNilOnStartup() {
            let manager = MQTTManager(store: store)
            #expect(manager.sendingAction == nil)
        }

        @Test func sendCommandWhenNotConnectedDoesNotSetSendingAction() {
            let manager = MQTTManager(store: store)
            manager.sendCommand("full")
            #expect(manager.sendingAction == nil)
            #expect(manager.statusMessage == "Not connected")
        }
    }

    // MARK: handleAppBecameActive guards

    @MainActor
    struct HandleAppBecameActiveGuardTests {
        let store = testStore()
        init() { store.clear() }

        @Test func noOpWhenDisconnectedAndNoCredentialsSaved() {
            let manager = MQTTManager(store: store)
            #expect(manager.connectionState == .disconnected)
            manager.handleAppBecameActive()
            #expect(manager.connectionState == .disconnected)
        }

        @Test func withSavedCredentialsTransitionsToConnecting() {
            let manager = MQTTManager(store: store)
            store.save(username: "u", password: "p", rememberMe: true)
            manager.handleAppBecameActive()
            #expect(manager.connectionState == .connecting)
            manager.disconnect()
        }

        @Test func connectingStateIsNoOp() {
            let manager = MQTTManager(store: store)
            manager.connect(username: "u", password: "p", rememberMe: false)
            #expect(manager.connectionState == .connecting)
            manager.handleAppBecameActive()
            #expect(manager.connectionState == .connecting)
            manager.disconnect()
        }
    }

    // MARK: notify deduplication

    @MainActor
    struct NotifyTests {
        let store = testStore()
        init() { store.clear() }

        @Test func secondNotificationReplacesFirst() async {
            let manager = MQTTManager(store: store)
            manager.notify("first")
            await Task.yield()
            #expect(manager.notificationMessage == "first")
            manager.notify("second")
            await Task.yield()
            #expect(manager.notificationMessage == "second")
        }
    }

    // MARK: stale-client disconnect guard

    @MainActor
    struct StaleDisconnectGuardTests {
        let store = testStore()
        init() { store.clear() }

        @Test func staleClientDisconnectDoesNotTriggerReconnect() async throws {
            let manager = MQTTManager(store: store)
            let stale = CocoaMQTT5(clientID: "stale", host: "192.0.2.1", port: 8884)
            manager.mqtt5DidDisconnect(stale, withError: nil)
            try await Task.sleep(for: .milliseconds(50))
            #expect(manager.connectionState == .disconnected)
        }
    }

    // MARK: Dry run flag

    @MainActor
    struct DryRunFlagTests {
        let store = testStore()
        // Isolated UserDefaults suite — actually injected into MQTTManager so we
        // never touch the real app-group flag.
        let dryRunDefaults = UserDefaults(suiteName: "ProvGate.test.dryRun")!

        init() {
            store.clear()
            dryRunDefaults.removeObject(forKey: "provgate.isDryRun")
        }

        @Test func defaultsToFalseWhenSuiteIsEmpty() {
            let manager = MQTTManager(store: store, defaults: dryRunDefaults)
            #expect(manager.isDryRun == false)
        }

        @Test func initialValueIsReadFromInjectedDefaults() {
            dryRunDefaults.set(true, forKey: "provgate.isDryRun")
            let manager = MQTTManager(store: store, defaults: dryRunDefaults)
            #expect(manager.isDryRun == true)
        }

        @Test func setDryRunToSameValueIsNoOp() {
            let manager = MQTTManager(store: store, defaults: dryRunDefaults)
            let before = manager.connectionState
            manager.setDryRun(false)
            #expect(manager.connectionState == before)
        }

        @Test func setDryRunWhileDisconnectedUpdatesFlagAndPersists() {
            let manager = MQTTManager(store: store, defaults: dryRunDefaults)
            #expect(manager.connectionState == .disconnected)
            manager.setDryRun(true)
            #expect(manager.isDryRun == true)
            #expect(dryRunDefaults.bool(forKey: "provgate.isDryRun") == true)
            // No reconnect attempt — state stays disconnected
            #expect(manager.connectionState == .disconnected)
            manager.setDryRun(false)
            #expect(manager.isDryRun == false)
            #expect(dryRunDefaults.bool(forKey: "provgate.isDryRun") == false)
        }

        @Test func setDryRunWithSavedCredsWhileConnectingTriggersNoReconnect() {
            // setDryRun only reconnects when already .connected
            let manager = MQTTManager(store: store, defaults: dryRunDefaults)
            store.save(username: "u", password: "p", rememberMe: true)
            manager.connect(username: "u", password: "p", rememberMe: true)
            #expect(manager.connectionState == .connecting)
            manager.setDryRun(true)
            // Still connecting — setDryRun guard fires (not .connected), no extra reconnect
            #expect(manager.isDryRun == true)
            #expect(manager.connectionState == .connecting)
            manager.disconnect()
        }
    }

}

// MARK: - CarPlay button specs

struct CarPlayButtonTests {
    let specs = CarPlaySceneDelegate.buttonSpecs()

    @Test func exactlyFourButtons() {
        #expect(specs.count == 4)
    }

    @Test func pedestrianIsIncluded() {
        #expect(specs.contains { $0.title == "Pedestrian" })
    }

    @Test func leftButtonActionIsLeft() {
        let spec = specs.first { $0.title == "Left" }!
        #expect(spec.action == "left")
    }

    @Test func rightButtonActionIsRight() {
        let spec = specs.first { $0.title == "Right" }!
        #expect(spec.action == "right")
    }

    @Test func fullOpenActionIsCorrect() {
        let full = specs.first { $0.title == "Full Open" }!
        #expect(full.action == "full")
    }

    @Test func fullOpenIsProminentAndOthersAreNot() {
        let full   = specs.first { $0.title == "Full Open" }!
        let others = specs.filter { $0.title != "Full Open" }
        #expect(full.prominent == true)
        #expect(others.allSatisfy { !$0.prominent })
    }

    @Test func directionalButtonsAreNotProminent() {
        let directional = specs.filter { $0.title == "Left" || $0.title == "Right" }
        #expect(directional.count == 2)
        #expect(directional.allSatisfy { !$0.prominent })
    }

    @Test func layoutOrderIsPedestrianFullOpenLeftRight() {
        let titles = specs.map(\.title)
        #expect(titles == ["Pedestrian", "Full Open", "Left", "Right"])
    }
}

struct GateIndicatorTests {
    @Test func offlinePresenceIsOffline() {
        #expect(GateHelpers.gateIndicator(presence: .offline, heartbeatOnline: true) == .offline)
        #expect(GateHelpers.gateIndicator(presence: .offline, heartbeatOnline: nil) == .offline)
    }
    @Test func onlinePresence() {
        #expect(GateHelpers.gateIndicator(presence: .online, heartbeatOnline: false) == .notResponding)
        #expect(GateHelpers.gateIndicator(presence: .online, heartbeatOnline: true) == .online)
        #expect(GateHelpers.gateIndicator(presence: .online, heartbeatOnline: nil) == .online)
    }
    @Test func unknownPresenceFallsBackToHeartbeat() {
        #expect(GateHelpers.gateIndicator(presence: .unknown, heartbeatOnline: true) == .online)
        #expect(GateHelpers.gateIndicator(presence: .unknown, heartbeatOnline: false) == .offline)
        #expect(GateHelpers.gateIndicator(presence: .unknown, heartbeatOnline: nil) == .checking)
    }
    @Test func parsesPresenceState() {
        #expect(GateHelpers.presenceState(from: #"{"state":"online","since":"2026-11-29T17:02:21Z","version":"v1"}"#) == "online")
        #expect(GateHelpers.presenceState(from: #"{"state":"offline"}"#) == "offline")
        #expect(GateHelpers.presenceState(from: "garbage") == nil)
    }
}

// MARK: - Gate presence handling

@MainActor
struct GatePresenceHandlingTests {
    let store = testStore()
    let defaults = UserDefaults(suiteName: "ProvGate.test.presence")!

    init() {
        store.clear()
        defaults.removeObject(forKey: "provgate.isDryRun")
    }

    private func makeManager(dryRun: Bool = false) -> MQTTManager {
        defaults.set(dryRun, forKey: "provgate.isDryRun")
        let m = MQTTManager(store: store, defaults: defaults)
        // No saved credentials: must not have started connecting.
        #expect(m.connectionState == .disconnected)
        return m
    }

    private func presence(_ m: MQTTManager, _ payload: String?, retained: Bool = false, topic: String = "gate/presence") {
        // Wrap bare state names into the real wire format; leave anything else (garbage) as-is.
        let wire = payload.map { ["online", "offline"].contains($0) ? "{\"state\":\"\($0)\"}" : $0 }
        m.handleMessage(topic: topic, payload: wire, retained: retained, correlationData: nil)
    }

    @Test func onlineSetsPresenceAndHeartbeat() {
        let m = makeManager()
        presence(m, "online")
        #expect(m.gatePresence == .online)
        #expect(m.gateOfflineSince == nil)
        #expect(m.gateOnline == true)
    }

    @Test func retainedOfflineHasNoTimestamp() {
        let m = makeManager()
        presence(m, "offline", retained: true)
        #expect(m.gatePresence == .offline)
        #expect(m.gateOfflineSince == nil)
    }

    @Test func liveOfflineStampsNow() {
        let m = makeManager()
        let before = Date()
        presence(m, "offline", retained: false)
        let after = Date()
        #expect(m.gatePresence == .offline)
        let since = m.gateOfflineSince
        #expect(since != nil)
        if let since { #expect(since >= before && since <= after) }
    }

    @Test func onlineAfterOfflineClearsTimestamp() {
        let m = makeManager()
        presence(m, "offline")
        #expect(m.gateOfflineSince != nil)
        presence(m, "online")
        #expect(m.gatePresence == .online)
        #expect(m.gateOfflineSince == nil)
    }

    @Test func unknownOrGarbagePayloadIsIgnored() {
        let m = makeManager()
        presence(m, "online")
        for bad in ["banana", "", "{not json", "42"] {
            presence(m, bad)
        }
        presence(m, nil)
        #expect(m.gatePresence == .online)
        #expect(m.gateOfflineSince == nil)

        let fresh = makeManager()
        presence(fresh, "banana")
        #expect(fresh.gatePresence == .unknown)
        #expect(fresh.gateOfflineSince == nil)
    }

    @Test func presenceOnOtherPrefixIsIgnored() {
        let live = makeManager(dryRun: false)
        presence(live, "online", topic: "gate/test/presence")
        #expect(live.gatePresence == .unknown)

        let dry = makeManager(dryRun: true)
        presence(dry, "online", topic: "gate/presence")
        #expect(dry.gatePresence == .unknown)
        presence(dry, "online", topic: "gate/test/presence")
        #expect(dry.gatePresence == .online)
    }

    @Test func watchdogMarksGateOfflineWithoutHeartbeat() async throws {
        let m = makeManager()
        m.heartbeatTimeout = .milliseconds(50)
        presence(m, "online")
        #expect(m.gateOnline == true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(m.gateOnline == false)
    }

    @Test func heartbeatRefreshKeepsGateOnline() async throws {
        let m = makeManager()
        // Timeline (ms): first expiry would be 800; refresh at 400 pushes it to 1200;
        // checked at 1000 -> 200 ms margin on both sides.
        m.heartbeatTimeout = .milliseconds(800)
        presence(m, "online")
        try await Task.sleep(for: .milliseconds(400))
        presence(m, "online")   // re-arms watchdog
        try await Task.sleep(for: .milliseconds(600))
        #expect(m.gateOnline == true)
    }

    @Test func disconnectResetsPresence() {
        let m = makeManager()
        presence(m, "offline")
        #expect(m.gatePresence == .offline)
        m.disconnect()
        #expect(m.gatePresence == .unknown)
        #expect(m.gateOfflineSince == nil)
        #expect(m.gateOnline == nil)
    }

    @Test func noHeartbeatOrPresenceAfterConnectMarksGateOffline() async throws {
        let m = makeManager()
        m.heartbeatTimeout = .milliseconds(50)
        #expect(m.gateOnline == nil)
        m.handleConnectAck(.success, client: nil)
        #expect(m.connectionState == .connected)
        #expect(m.gateOnline == nil)
        try await Task.sleep(for: .milliseconds(400))
        #expect(m.gateOnline == false)
    }

    @Test func presenceAfterConnectRestartsWatchdog() async throws {
        let m = makeManager()
        m.heartbeatTimeout = .milliseconds(800)
        m.handleConnectAck(.success, client: nil)
        try await Task.sleep(for: .milliseconds(400))
        presence(m, "online")
        try await Task.sleep(for: .milliseconds(600))
        #expect(m.gateOnline == true)
    }

    // Finding 2: a heartbeat must recover a stuck .offline presence.
    @Test func heartbeatRecoversOfflinePresence() {
        let m = makeManager()
        presence(m, "offline")
        #expect(m.gatePresence == .offline)
        #expect(m.gateOfflineSince != nil)
        presence(m, "{\"ok\":true}", topic: "gate/status")
        #expect(m.gatePresence == .online)
        #expect(m.gateOfflineSince == nil)
        #expect(m.gateOnline == true)
        #expect(GateHelpers.gateIndicator(presence: m.gatePresence, heartbeatOnline: m.gateOnline) == .online)
    }

    @Test func heartbeatDoesNotChangeUnknownPresence() {
        let m = makeManager()
        presence(m, "{\"ok\":true}", topic: "gate/status")
        #expect(m.gatePresence == .unknown)
        #expect(m.gateOnline == true)
    }

    // Finding 9: a late CONNACK from a torn-down client must be ignored.
    @Test func staleConnectAckIsIgnored() {
        let m = makeManager()
        let stale = CocoaMQTT5(clientID: "stale", host: "localhost", port: 1)
        m.handleConnectAck(.success, client: stale)   // m.client is nil, so this client is stale
        #expect(m.connectionState == .disconnected)
        #expect(m.gateOnline == nil)
    }

    // Finding 1: commands must expire quickly at the broker.
    @Test func commandExpiryIsShort() {
        #expect(GateHelpers.commandExpirySeconds == 10)
    }
}
