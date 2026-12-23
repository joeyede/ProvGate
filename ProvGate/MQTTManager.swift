import Foundation
import Observation
import CocoaMQTT
import CocoaMQTTWebSocket

@Observable
@MainActor
final class MQTTManager: NSObject {

    enum ConnectionState { case initializing, connecting, reconnecting, connected, disconnected }

    private(set) var connectionState: ConnectionState = .initializing
    private(set) var statusMessage = "Disconnected"
    private(set) var connectionError: String? = nil
    var isOutsideView: Bool = UserDefaults.standard.bool(forKey: "provgate.isOutsideView") {
        didSet { UserDefaults.standard.set(isOutsideView, forKey: "provgate.isOutsideView") }
    }
    private(set) var isDryRun: Bool {
        didSet { defaults?.set(isDryRun, forKey: "provgate.isDryRun") }
    }
    private(set) var sendingAction: String? = nil
    private(set) var notificationMessage: String? = nil
    private(set) var gateStatus: String? = nil
    private(set) var gateOnline: Bool? = nil
    private(set) var gatePresence: GatePresence = .unknown
    private(set) var gateOfflineSince: Date? = nil
    struct CommandResult { let action: String; let isOutsideView: Bool; let success: Bool }
    private(set) var lastCommandResult: CommandResult? = nil

    @ObservationIgnored private var client: CocoaMQTT5?
    @ObservationIgnored private var pendingCommands: [String: (action: String, isOutsideView: Bool)] = [:]
    @ObservationIgnored private let store: CredentialsStore
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var connectionTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatWatchdog: Task<Void, Never>?
    @ObservationIgnored private var sendingStartedAt: Date?
    /// Heartbeat watchdog timeout; internal so tests can shorten it.
    @ObservationIgnored var heartbeatTimeout: Duration = .seconds(150)
    /// Called when the saved login was confirmed by the broker, or was removed.
    @ObservationIgnored var onSavedLoginChanged: (() -> Void)?
    private static let minSendingDisplaySeconds = 0.7
    private(set) var reconnectAttempt = 0
    static let maxReconnectAttempts = 5
    private static let connectionTimeoutSeconds = 10.0

    override init() {
        let appGroupDefaults = UserDefaults(suiteName: GateHelpers.appGroup)
        self.store = CredentialsStore(keychainAccessGroup: GateHelpers.appGroup, userDefaultsSuite: GateHelpers.appGroup)
        self.defaults = appGroupDefaults
        self.isDryRun = appGroupDefaults?.bool(forKey: "provgate.isDryRun") ?? false
        super.init()
        startup()
    }

    #if DEBUG
    init(store: CredentialsStore, defaults: UserDefaults? = nil) {
        self.store = store
        self.defaults = defaults
        self.isDryRun = defaults?.bool(forKey: "provgate.isDryRun") ?? false
        super.init()
        startup()
    }
    #endif

    #if DEBUG
    /// Tests only: forces a unique topic prefix so a running gate emulator can't answer.
    @ObservationIgnored var topicPrefixOverride: String?
    #endif

    private var topicPrefix: String {
        #if DEBUG
        if let topicPrefixOverride { return topicPrefixOverride }
        #endif
        return GateHelpers.topicPrefix(isDryRun: isDryRun)
    }

    // MARK: - Public interface

    func connect(username: String, password: String, rememberMe: Bool) {
        cancelReconnect()
        teardown()
        connectionState = .connecting
        statusMessage = "Connecting..."
        connectionError = nil
        if rememberMe {
            store.save(username: username, password: password, rememberMe: true)
        } else {
            store.clear()
        }
        createClient(username: username, password: password)
    }

    func setDryRun(_ enabled: Bool) {
        guard enabled != isDryRun else { return }
        isDryRun = enabled
        guard connectionState == .connected else { return }
        let creds = store.load()
        guard creds.rememberMe, let u = creds.username, let p = creds.password else { return }
        cancelReconnect()
        teardown()
        connectionState = .connecting
        statusMessage = "Connecting..."
        createClient(username: u, password: p)
    }

    func disconnect() {
        cancelReconnect()
        teardown()
        store.clear()
        onSavedLoginChanged?()
        connectionState = .disconnected
        statusMessage = "Disconnected"
        connectionError = nil
        sendingAction = nil
        lastCommandResult = nil
        notify("Logged out successfully")
    }

    func sendCommand(_ action: String) {
        guard let mqtt = client, connectionState == .connected else {
            statusMessage = "Not connected"
            notify("Not connected to MQTT")
            return
        }

        let actual = GateHelpers.resolvedAction(action, isOutsideView: isOutsideView)

        sendingAction = action
        sendingStartedAt = Date()
        lastCommandResult = nil

        let correlationId = UUID().uuidString
        pendingCommands[correlationId] = (action: action, isOutsideView: isOutsideView)

        guard let payload = try? JSONEncoder().encode(GateCommand(action: actual)),
              let payloadString = String(data: payload, encoding: .utf8) else { return }
        let msg = CocoaMQTT5Message(topic: "\(topicPrefix)/control", string: payloadString, qos: .qos1)
        let props = MqttPublishProperties()
        props.messageExpiryInterval = GateHelpers.commandExpirySeconds
        props.responseTopic = "\(topicPrefix)/responses/\(mqtt.clientID)"
        props.correlationData = GateHelpers.encodeCorrelationId(correlationId)

        mqtt.publish(msg, DUP: false, retained: false, properties: props)
        statusMessage = "Sent: \(action.capitalized)"

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self else { return }
            pendingCommands.removeValue(forKey: correlationId)
            if sendingAction == action { sendingAction = nil }
        }
    }

    // Called from ContentView when app becomes active
    func handleAppBecameActive() {
        guard connectionState == .disconnected || connectionState == .reconnecting else { return }
        let creds = store.load()
        guard creds.rememberMe, let u = creds.username, let p = creds.password else { return }
        cancelReconnect()
        teardown()
        connectionState = .connecting
        statusMessage = "Connecting..."
        createClient(username: u, password: p)
    }

    // MARK: - Internal helpers (exposed for testing)

    nonisolated static func resolvedAction(_ action: String, isOutsideView: Bool) -> String {
        GateHelpers.resolvedAction(action, isOutsideView: isOutsideView)
    }

    nonisolated static func encodeCorrelationId(_ id: String) -> [UInt8] {
        GateHelpers.encodeCorrelationId(id)
    }

    // MARK: - Private

    private func startup() {
        #if DEBUG
        if CommandLine.arguments.contains("-UITestForceConnected") {
            connectionState = .connected
            statusMessage = "Connected · DRY RUN"
            isDryRun = true
            return
        }
        if CommandLine.arguments.contains("-UITestForceConnecting") {
            connectionState = .connecting
            statusMessage = "Connecting..."
            return
        }
        #endif
        let creds = store.load()
        if creds.rememberMe, let u = creds.username, let p = creds.password {
            connectionState = .connecting
            statusMessage = "Connecting..."
            createClient(username: u, password: p)
        } else {
            connectionState = .disconnected
            statusMessage = "Disconnected"
        }
    }

    private func createClient(username: String, password: String) {
        let clientId = "gate_app_\(UUID().uuidString.prefix(8))"
        let socket = CocoaMQTTWebSocket(uri: "/mqtt")
        let mqtt = CocoaMQTT5(clientID: clientId, host: Config.brokerHost, port: Config.brokerPort, socket: socket)
        mqtt.username = username
        mqtt.password = password
        mqtt.enableSSL = true
        mqtt.autoReconnect = false
        mqtt.keepAlive = 30
        mqtt.delegate = self

        let cp = MqttConnectProperties()
        cp.sessionExpiryInterval = 0
        cp.receiveMaximum = 100
        mqtt.connectProperties = cp

        client = mqtt
        _ = mqtt.connect()

        connectionTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.connectionTimeoutSeconds))
            guard let self, connectionState == .connecting else { return }
            teardown()
            scheduleReconnect()
        }
    }

    private func markGateAlive() {
        gateOnline = true
        startHeartbeatWatchdog()
    }

    /// (Re)arms the watchdog that flips gateOnline to false if nothing arrives within heartbeatTimeout.
    private func startHeartbeatWatchdog() {
        heartbeatWatchdog?.cancel()
        heartbeatWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.heartbeatTimeout ?? .seconds(150))
            guard !Task.isCancelled else { return }
            self?.gateOnline = false
        }
    }

    private func teardown() {
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        heartbeatWatchdog?.cancel()
        heartbeatWatchdog = nil
        gateOnline = nil
        gatePresence = .unknown
        gateOfflineSince = nil
        client?.disconnect()
        client = nil
        pendingCommands.removeAll()
    }

    private func clearSending(for action: String) {
        guard sendingAction == action else { return }
        let elapsed = sendingStartedAt.map { Date().timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let remaining = max(0, Self.minSendingDisplaySeconds - elapsed)
        if remaining == 0 {
            sendingAction = nil
        } else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(remaining))
                guard let self, self.sendingAction == action else { return }
                self.sendingAction = nil
            }
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        teardown()
        let creds = store.load()
        guard creds.rememberMe, let u = creds.username, let p = creds.password else {
            connectionState = .disconnected
            statusMessage = "Disconnected"
            return
        }
        guard reconnectAttempt < Self.maxReconnectAttempts else {
            connectionState = .disconnected
            connectionError = "Could not reconnect — please log in again"
            reconnectAttempt = 0
            return
        }
        let delay = pow(2.0, Double(reconnectAttempt))   // 1, 2, 4, 8, 16 s
        reconnectAttempt += 1
        connectionState = .reconnecting
        statusMessage = "Reconnecting..."
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, connectionState == .reconnecting else { return }
            connectionState = .connecting
            createClient(username: u, password: p)
        }
    }

    #if DEBUG
    /// For unit testing only — do not call from production code.
    func testHook_scheduleReconnect() { scheduleReconnect() }
    #endif

    nonisolated func notify(_ message: String) {
        Task { @MainActor [weak self] in
            self?.notificationMessage = message
            try? await Task.sleep(for: .seconds(2.5))
            if self?.notificationMessage == message {
                self?.notificationMessage = nil
            }
        }
    }
}

// MARK: - CocoaMQTT5Delegate

extension MQTTManager: CocoaMQTT5Delegate {

    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didConnectAck ack: CocoaMQTTCONNACKReasonCode, connAckData: MqttDecodeConnAck?) {
        Task { @MainActor [weak self] in
            self?.handleConnectAck(ack, client: mqtt5)
        }
    }

    /// MainActor body of the connect-ack delegate; internal so tests can drive it.
    /// A nil client (test seam) skips both the staleness guard and subscribing; a non-nil
    /// client that is not the current one is a late CONNACK from a torn-down client and is ignored.
    func handleConnectAck(_ ack: CocoaMQTTCONNACKReasonCode, client mqtt5: CocoaMQTT5?) {
        if let mqtt5, mqtt5 !== client { return }
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        if ack == .success {
            reconnectAttempt = 0
            reconnectTask = nil
            connectionState = .connected
            startHeartbeatWatchdog()
            statusMessage = isDryRun ? "Connected · DRY RUN" : "Connected"
            notify(isDryRun ? "Connected (dry run)" : "Connected successfully")
            mqtt5?.subscribe("\(topicPrefix)/status", qos: .qos1)
            mqtt5?.subscribe("\(topicPrefix)/presence", qos: .qos1)
            mqtt5?.subscribe("\(topicPrefix)/responses/#", qos: .qos1)
            onSavedLoginChanged?()
        } else {
            connectionState = .disconnected
            statusMessage = "Disconnected"
            let isBadCreds = ack == .badUsernameOrPassword || ack == .notAuthorized
            connectionError = isBadCreds
                ? "Invalid username or password"
                : "Connection failed"
            notify("Connection failed")
        }

    }

    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didReceiveMessage message: CocoaMQTT5Message, id: UInt16, publishData: MqttDecodePublish?) {
        let topic = message.topic
        let payload = message.string
        let retained = message.retained
        let corrData = publishData?.correlationData
        Task { @MainActor [weak self] in
            self?.handleMessage(topic: topic, payload: payload, retained: retained, correlationData: corrData)
        }
    }

    /// MainActor body of the message delegate; internal so tests can drive it directly.
    func handleMessage(topic: String, payload: String?, retained: Bool, correlationData corrData: [UInt8]?) {
        if topic == "\(topicPrefix)/status" {
            gateStatus = payload
            // A heartbeat proves the gate is alive even if a stale/lost-ordering
            // offline presence (e.g. a Last Will) left us stuck on .offline.
            if gatePresence == .offline {
                gatePresence = .online
                gateOfflineSince = nil
            }
            markGateAlive()
            return
        }
        if topic == "\(topicPrefix)/presence" {
            guard let payload, let state = GateHelpers.presenceState(from: payload) else { return }
            switch state {
            case "online":
                gatePresence = .online
                gateOfflineSince = nil
                markGateAlive()
            case "offline":
                gatePresence = .offline
                gateOfflineSince = retained ? nil : Date()
            default: break
            }
            return
        }
        guard topic.hasPrefix("\(topicPrefix)/responses/") else { return }
        guard let payload,
              let jsonData = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let corrData,
              let correlationId = String(bytes: corrData, encoding: .utf8)
        else { return }
        let success = (json["status"] as? String) == "success"
        let pending = pendingCommands.removeValue(forKey: correlationId)
        if let pending {
            statusMessage = "\(pending.action.capitalized): \(success ? "Success" : "Failed")"
            lastCommandResult = CommandResult(action: pending.action, isOutsideView: pending.isOutsideView, success: success)
            clearSending(for: pending.action)
        }
    }

    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didPublishAck id: UInt16, pubAckData: MqttDecodePubAck?) {}

    nonisolated func mqtt5DidDisconnect(_ mqtt5: CocoaMQTT5, withError err: Error?) {
        Task { @MainActor [weak self] in
            guard let self, mqtt5 === client,
                  connectionState == .connected || connectionState == .connecting else { return }
            sendingAction = nil
            heartbeatWatchdog?.cancel()
            heartbeatWatchdog = nil
            gateOnline = nil
            gatePresence = .unknown
            gateOfflineSince = nil
            scheduleReconnect()
        }
    }

    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didPublishMessage message: CocoaMQTT5Message, id: UInt16) {}
    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didPublishRec id: UInt16, pubRecData: MqttDecodePubRec?) {}
    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didSubscribeTopics success: NSDictionary, failed: [String], subAckData: MqttDecodeSubAck?) {}
    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didUnsubscribeTopics topics: [String], unsubAckData: MqttDecodeUnsubAck?) {}
    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didReceiveDisconnectReasonCode reasonCode: CocoaMQTTDISCONNECTReasonCode) {}
    nonisolated func mqtt5(_ mqtt5: CocoaMQTT5, didReceiveAuthReasonCode reasonCode: CocoaMQTTAUTHReasonCode) {}
    nonisolated func mqtt5DidPing(_ mqtt5: CocoaMQTT5) {}
    nonisolated func mqtt5DidReceivePong(_ mqtt5: CocoaMQTT5) {}

    // CocoaMQTT bug: if this optional method is not implemented the TLS completion
    // handler is never called, causing error -1200 (NSURLErrorSecureConnectionFailed).
    nonisolated func mqtt5UrlSession(_ mqtt: CocoaMQTT5, didReceiveTrust trust: SecTrust, didReceiveChallenge challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }
}
