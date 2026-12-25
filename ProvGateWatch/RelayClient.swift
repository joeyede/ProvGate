import Foundation
#if canImport(ProvGate)
@testable import ProvGate // only in ProvGateTests, which compiles this file too
#endif

nonisolated enum RelayError: Error, Equatable {
    case notConfigured
    case badLogin
    case rateLimited
    case dryRunOnly
    case gateOffline
    case gateFailed
    /// The command was definitely not sent.
    case unreachable
    /// The command may have been sent. The gate may or may not have moved.
    case noReply

    var message: String {
        switch self {
        case .notConfigured: "Relay address not set"
        case .badLogin:      "Wrong username or password"
        case .rateLimited:   "Too many failed logins. Try again later"
        case .dryRunOnly:    "Relay only accepts dry runs"
        case .gateOffline:   "Gate is offline"
        case .gateFailed:    "The gate reported a failure"
        case .unreachable:   "No connection. Nothing sent"
        case .noReply:       "No reply. Check the gate"
        }
    }
}

/// Talks to the relay over plain HTTPS, the only networking watchOS allows here.
nonisolated struct RelayClient: GateRelay {
    var baseURL: URL? = URL(string: WatchConfig.relayURL)

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // Fail straight away when offline: a queued command could open the gate later.
        config.waitsForConnectivity = false
        // Longer than the relay's own worst case, so its answer wins.
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    private struct StatusReply: Decodable { let gate: String }
    private struct ErrorReply: Decodable { let code: String }
    private struct CommandBody: Encodable { let action: String; let dryRun: Bool; let id: String }

    /// Checks the login and returns whether the gate's controller is online.
    func status(login: WatchLogin, dryRun: Bool) async throws -> GatePresence {
        let query = [URLQueryItem(name: "dryRun", value: dryRun ? "true" : "false")]
        let request = try makeRequest("v1/status", query: query, login: login)
        let data = try await send(request, isCommand: false)
        switch (try? JSONDecoder().decode(StatusReply.self, from: data))?.gate {
        case "online":  return .online
        case "offline": return .offline
        default:        return .unknown
        }
    }

    /// Sends one command and returns once the gate has confirmed it. Never retries.
    /// - Parameter id: unique to this tap, so the gate can recognise a duplicate.
    func command(_ action: String, id: String, login: WatchLogin, dryRun: Bool) async throws {
        var request = try makeRequest("v1/command", login: login)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(CommandBody(action: action, dryRun: dryRun, id: id))
        _ = try await send(request, isCommand: true)
    }

    private func makeRequest(_ path: String, query: [URLQueryItem] = [], login: WatchLogin) throws -> URLRequest {
        // HTTPS only: the login travels with every request.
        guard let baseURL, baseURL.scheme == "https", baseURL.host() != nil else { throw RelayError.notConfigured }
        var url = baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        let basic = Data("\(login.username):\(login.password)".utf8).base64EncodedString()
        request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ request: URLRequest, isCommand: Bool) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request, delegate: NoRedirects())
        } catch {
            throw Self.error(forTransport: error, isCommand: isCommand)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 { return data }
        let code = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.code
        throw Self.error(forCode: code, isCommand: isCommand)
    }

    static func error(forCode code: String?, isCommand: Bool) -> RelayError {
        switch code {
        case "bad_login":    .badLogin
        case "rate_limited": .rateLimited
        case "dry_run_only": .dryRunOnly
        case "gate_offline": .gateOffline
        case "gate_failed":  .gateFailed
        case "no_reply":     .noReply
        case "broker_unreachable", "busy", "bad_request": .unreachable
        // Not from the relay itself (a Cloud Run error page, say): outcome unknown.
        default: isCommand ? .noReply : .unreachable
        }
    }

    static func error(forTransport error: Error, isCommand: Bool) -> RelayError {
        guard isCommand else { return .unreachable }
        switch (error as? URLError)?.code {
        // These fail before the request leaves the watch.
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .secureConnectionFailed, .dataNotAllowed, .internationalRoamingOff:
            return .unreachable
        default:
            return .noReply
        }
    }
}

/// The relay never redirects, so don't let anything carry the login elsewhere.
nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
