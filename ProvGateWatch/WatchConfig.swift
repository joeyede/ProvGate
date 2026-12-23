import Foundation

nonisolated enum WatchConfig {
    /// Address of the relay in `relay/`, as printed by `gcloud run deploy`.
    /// Not a secret: the relay needs the gate login for everything.
    static let relayURL = ""
}
