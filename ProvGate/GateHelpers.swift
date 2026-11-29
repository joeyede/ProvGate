import Foundation

enum GatePresence: Sendable { case unknown, online, offline }

enum GateIndicator: Sendable { case checking, online, notResponding, offline }

enum GateHelpers {
    // Combines the retained presence state with the heartbeat watchdog.
    nonisolated static func gateIndicator(presence: GatePresence, heartbeatOnline: Bool?) -> GateIndicator {
        switch presence {
        case .offline: return .offline
        case .online: return heartbeatOnline == false ? .notResponding : .online
        case .unknown:
            switch heartbeatOnline {
            case .some(true): return .online
            case .some(false): return .offline
            case .none: return .checking
            }
        }
    }

    // Extracts "state" from a gate/presence JSON payload.
    nonisolated static func presenceState(from payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["state"] as? String
    }

    // Shared by the main app and the GateWidget extension for keychain + UserDefaults sharing.
    static let appGroup = "group.BitChor.ProvGate"

    // Swaps left↔right when the user is viewing the gate from outside.
    nonisolated static func resolvedAction(_ action: String, isOutsideView: Bool) -> String {
        if (action == "left" || action == "right") && isOutsideView {
            return action == "left" ? "right" : "left"
        }
        return action
    }

    // Returns the MQTT topic prefix for the current dry-run mode.
    // Dry-run uses gate/test/... so gate-remote (which only subscribes to gate/...) never fires.
    nonisolated static func topicPrefix(isDryRun: Bool) -> String {
        isDryRun ? "gate/test" : "gate"
    }

    // CocoaMQTT5 expects correlationData in MQTT5 Binary Data wire format:
    // a 2-byte big-endian length prefix followed by the raw bytes. The library
    // strips the prefix before delivering corrData to didReceiveMessage.
    nonisolated static func encodeCorrelationId(_ id: String) -> [UInt8] {
        let bytes = Array(id.utf8)
        return [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
    }
}
