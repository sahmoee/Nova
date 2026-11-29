import Foundation
import CryptoKit
import Security
import Network
#if os(iOS)
import UIKit
import AuthenticationServices
#endif
#if os(macOS)
import AppKit
#endif

enum ChatGPTError: LocalizedError {
    case unsupported, invalidAuthorization, invalidIdentity, permissionMissing, disconnected, requestFailed, incomplete, noModel, revocationUnconfirmed
    var errorDescription: String? {
        switch self {
        case .unsupported: return "ChatGPT sign-in requires Nova on iPhone, iPad, or Mac."
        case .invalidAuthorization: return "ChatGPT authorization could not be verified. Please sign in again."
        case .invalidIdentity: return "ChatGPT returned an unverified or different account."
        case .permissionMissing: return "Allow Nova to use your ChatGPT plan, then sign in again."
        case .disconnected: return "Connect your ChatGPT account in Settings."
        case .requestFailed: return "ChatGPT could not complete the request. Check your plan usage and try again."
        case .incomplete: return "ChatGPT stopped before completing the response."
        case .noModel: return "No eligible ChatGPT model is available to this account."
        case .revocationUnconfirmed: return "Signed out locally. Remote revocation was not confirmed; disconnect Nova in ChatGPT Settings."
        }
    }
}

struct ChatGPTRegistration: Codable, Sendable {
    var clientID: String
    var subject: String
    var email: String?
    var idToken: String?
    var accessToken: String?
    var refreshToken: String?
    var scopes: [String]
    var expiresAt: Date
}

/// No redirects: OAuth bearer credentials must never follow a server redirect.
final class ChatGPTNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum ChatGPTAuthorization {
    static let resource = "https://api.openai.com/v1"
    static let network = URLSession(configuration: .ephemeral, delegate: ChatGPTNoRedirect(), delegateQueue: nil)
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw ChatGPTError.invalidAuthorization }
        return base64URL(Data(bytes))
    }
    static func base64URL(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    static func decode(_ value: String) -> Data? {
        let text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4))
    }
    static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        return fields.sorted { $0.key < $1.key }.map { "\($0.key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)" }.joined(separator: "&").data(using: .utf8)!
    }
    static func post(_ url: String, fields: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!); request.httpMethod = "POST"; request.timeoutInterval = 45
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type"); request.httpBody = form(fields)
        let (data, response) = try await network.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1_048_576 else { throw ChatGPTError.requestFailed }
        return data
    }
    struct Tokens: Decodable {
        var access_token: String; var refresh_token: String?; var id_token: String?; var token_type: String; var expires_in: Double; var scope: String?
    }
    static func tokens(_ fields: [String: String]) async throws -> Tokens {
        let value = try JSONDecoder().decode(Tokens.self, from: await post("https://auth.openai.com/api/accounts/oauth/token", fields: fields))
        guard value.token_type.lowercased() == "bearer", !value.access_token.isEmpty, value.expires_in.isFinite, value.expires_in > 0 else { throw ChatGPTError.invalidAuthorization }
        return value
    }
    static func scopes(_ raw: String?) throws -> [String] {
        let values = raw?.split(separator: " ").map(String.init) ?? []
        guard values.contains("chatgpt.tokens.use.direct"), values.contains("resource.invoke") else { throw ChatGPTError.permissionMissing }
        return values
    }
    static func callback(_ url: URL, redirect: URL, state: String, clientID: String?) throws -> (String, String) {
        guard url.scheme == "http", url.host == "127.0.0.1", url.port == redirect.port, url.path == "/auth/callback", url.fragment == nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              Set(items.map(\.name)).count == items.count else { throw ChatGPTError.invalidAuthorization }
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        guard values["state"] == state, values["error"] == nil, let code = values["code"], !code.isEmpty,
              let issued = values["client_id"] ?? clientID, !issued.isEmpty, issued != "dynamic_agent_client",
              clientID == nil || clientID == issued else { throw ChatGPTError.invalidAuthorization }
        return (code, issued)
    }
    static func identity(_ jwt: String, clientID: String, nonce: String?) async throws -> (String, String?) {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let headerData = decode(parts[0]), decode(parts[1]) != nil, decode(parts[2]) != nil,
              let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any], header["alg"] as? String == "RS256", header["kid"] as? String != nil else { throw ChatGPTError.invalidIdentity }
        let (jwks, response) = try await network.data(from: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatGPTError.invalidIdentity }
        return try verifyIdentity(jwt, jwks: jwks, clientID: clientID, nonce: nonce)
    }
    /// Pure signature and claim validation, also exercised with generated test keys.
    static func verifyIdentity(_ jwt: String, jwks: Data, clientID: String, nonce: String?, now: Date = Date()) throws -> (String, String?) {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let headerData = decode(parts[0]), let payload = decode(parts[1]), let signature = decode(parts[2]),
              let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any], header["alg"] as? String == "RS256", let kid = header["kid"] as? String,
              jwks.count <= 1_048_576,
              let object = try JSONSerialization.jsonObject(with: jwks) as? [String: Any], let keys = object["keys"] as? [[String: Any]],
              let key = keys.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" && ($0["use"] as? String ?? "sig") == "sig" }),
              let n = key["n"] as? String, let e = key["e"] as? String, let modulus = decode(n), let exponent = decode(e), (256...1024).contains(modulus.count), (1...8).contains(exponent.count),
              key["alg"] == nil || key["alg"] as? String == "RS256" else { throw ChatGPTError.invalidIdentity }
        func der(_ tag: UInt8, _ value: Data) -> Data {
            let count = value.count
            let length: [UInt8] = count < 128 ? [UInt8(count)] : count < 256 ? [0x81, UInt8(count)] : [0x82, UInt8(count >> 8), UInt8(count & 255)]
            return Data([tag] + length) + value
        }
        func integer(_ bytes: Data) -> Data { der(0x02, bytes.first.map { $0 & 0x80 != 0 } == true ? Data([0]) + bytes : bytes) }
        let encoded = der(0x30, integer(modulus) + integer(exponent))
        guard let publicKey = SecKeyCreateWithData(encoded as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil),
              let claims = try JSONSerialization.jsonObject(with: payload) as? [String: Any], claims["iss"] as? String == "https://auth.openai.com",
              let expiry = claims["exp"] as? Double, expiry > now.timeIntervalSince1970,
              let subject = claims["sub"] as? String, !subject.isEmpty else { throw ChatGPTError.invalidIdentity }
        let audiences = (claims["aud"] as? [String]) ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard audiences.contains(clientID), audiences.count == 1 || claims["azp"] as? String == clientID,
              nonce == nil || claims["nonce"] as? String == nonce else { throw ChatGPTError.invalidIdentity }
        return (subject, claims["email"] as? String)
    }
}

/// Bound explicitly to IPv4 loopback; request bytes and attempt duration are bounded.
@MainActor final class ChatGPTLoopback {
    private var listener: NWListener?
    private var continuation: CheckedContinuation<URL, Error>?
    private var timeout: Task<Void, Never>?
    private var expectedHost = ""
    private var earlyResult: Result<URL, Error>?
    private var connections: [UUID: NWConnection] = [:]
    private var connectionTimeouts: [UUID: Task<Void, Never>] = [:]
    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters); listener = server
        server.newConnectionHandler = { [weak self] connection in Task { @MainActor in self?.receive(connection) } }
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { ready in
            server.stateUpdateHandler = { state in
                switch state { case .ready: if let port = server.port { server.stateUpdateHandler = nil; ready.resume(returning: port) }
                case .failed: server.stateUpdateHandler = nil; ready.resume(throwing: ChatGPTError.invalidAuthorization)
                default: break }
            }
            server.start(queue: .main)
        }
        expectedHost = "127.0.0.1:\(port.rawValue)"
        return URL(string: "http://\(expectedHost)/auth/callback")!
    }
    func wait() async throws -> URL {
        if let earlyResult { return try earlyResult.get() }
        return try await withTaskCancellationHandler { try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            timeout = Task { try? await Task.sleep(for: .seconds(180)); if !Task.isCancelled { finish(.failure(ChatGPTError.invalidAuthorization)) } }
        } } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }
    func cancel() { finish(.failure(CancellationError())) }
    private func finish(_ result: Result<URL, Error>) {
        if earlyResult == nil { earlyResult = result }
        let pending = continuation; continuation = nil; timeout?.cancel(); timeout = nil; listener?.cancel(); listener = nil
        for connection in connections.values { connection.cancel() }; connections.removeAll()
        for timeout in connectionTimeouts.values { timeout.cancel() }; connectionTimeouts.removeAll()
        pending?.resume(with: result)
    }
    private func receive(_ connection: NWConnection) {
        guard connections.count < 8 else { connection.cancel(); return }
        let id = UUID(); connections[id] = connection
        connection.start(queue: .main)
        connectionTimeouts[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { self?.close(id) }
        }
        read(connection, id: id, accumulated: Data())
    }
    private func close(_ id: UUID) {
        connections.removeValue(forKey: id)?.cancel()
        connectionTimeouts.removeValue(forKey: id)?.cancel()
    }
    private func read(_ connection: NWConnection, id: UUID, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384 - accumulated.count) { [weak self] data, _, complete, error in Task { @MainActor in
            guard let self, self.connections[id] != nil else { return }
            var buffer = accumulated; if let data { buffer.append(data) }
            guard buffer.count <= 16_384 else { self.close(id); return }
            guard let boundary = buffer.range(of: Data([13,10,13,10])) else {
                if !complete && error == nil && buffer.count < 16_384 { self.read(connection, id: id, accumulated: buffer) }
                else { self.close(id) }
                return
            }
            guard let text = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) else { self.close(id); return }
            let lines = text.components(separatedBy: "\r\n"); let request = (lines.first ?? "").split(separator: " ")
            let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
            guard request.count == 3, request[0] == "GET", request[2] == "HTTP/1.1", hosts.count == 1,
                  hosts[0].lowercased() == "host: \(self.expectedHost)",
                  request[1].hasPrefix("/auth/callback?"), let url = URL(string: "http://\(self.expectedHost)\(request[1])") else { self.close(id); return }
            let body = "Return to Nova to complete authorization."
            let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\n\(body)"
            // Let the response leave before closing this socket. All other sockets close immediately.
            self.connections[id] = nil; self.connectionTimeouts.removeValue(forKey: id)?.cancel()
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            self.finish(.success(url))
        } }
    }
}

/// Keeps the iOS app foreground while the app's actual HTTP loopback listener receives
/// the callback. No custom-scheme callback or copied authorization code is involved.
@MainActor final class ChatGPTBrowser: NSObject {
    #if os(iOS)
    private var session: ASWebAuthenticationSession?
    private var anchor: UIWindow?
    private var finishing = false
    #endif
    func open(_ url: URL, cancelled: @escaping @MainActor () -> Void) throws {
        #if os(macOS)
        guard NSWorkspace.shared.open(url) else { throw ChatGPTError.invalidAuthorization }
        #elseif os(iOS)
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow) else { throw ChatGPTError.unsupported }
        anchor = window
        let browser = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, _ in
            Task { @MainActor in guard let self, !self.finishing else { return }; cancelled() }
        }
        browser.presentationContextProvider = self
        session = browser
        guard browser.start() else { session = nil; anchor = nil; throw ChatGPTError.invalidAuthorization }
        #else
        throw ChatGPTError.unsupported
        #endif
    }
    func cancel() {
        #if os(iOS)
        finishing = true; session?.cancel(); session = nil; anchor = nil
        #endif
    }
}
#if os(iOS)
extension ChatGPTBrowser: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor ?? ASPresentationAnchor() }
}
#endif
