import Foundation
import Combine
import CryptoKit
#if os(macOS)
import AppKit
#endif

@MainActor final class ChatGPTSession: ObservableObject {
    static let shared = ChatGPTSession()
    @Published private(set) var isConnected = false
    @Published private(set) var accountLabel = "ChatGPT"
    @Published private(set) var isSigningIn = false
    @Published private(set) var lastError: String?
    static var platformSupportsSignIn: Bool {
        #if os(macOS) || os(iOS)
        true
        #else
        false
        #endif
    }
    var supportsSignIn: Bool { Self.platformSupportsSignIn }
    var unavailableReason: String? {
        #if os(tvOS)
        "ChatGPT requires browser sign-in on this device. A supported Apple TV companion flow is not available."
        #elseif os(macOS) || os(iOS)
        nil
        #else
        "ChatGPT sign-in is unavailable on this platform."
        #endif
    }
    private var registration: ChatGPTRegistration?
    private var refreshTask: Task<ChatGPTRegistration, Error>?
    private var generation = UUID()
    private static let logoutTombstoneKey = "chatgpt.local.logout.tombstone.v1"
    private var suppressRestoration = UserDefaults.standard.bool(forKey: ChatGPTSession.logoutTombstoneKey)
    private let account = "chatgpt.registration.local.v1"
    private let hostAccount = "chatgpt.host.local.v1"
    private init() { loadSession() }
    /// Read secure state only when Settings explicitly requests it.
    func loadSession() {
        guard !suppressRestoration else { return }
        do {
            if let data = try KeychainStore.shared.localData(for: account) {
                registration = try JSONDecoder().decode(ChatGPTRegistration.self, from: data)
                publish()
            }
        } catch { lastError = "ChatGPT secure session could not be read. Retry before signing in." }
    }
    private func publish() {
        isConnected = registration?.refreshToken?.isEmpty == false && registration?.accessToken?.isEmpty == false
            && registration?.scopes.contains("chatgpt.tokens.use.direct") == true && registration?.scopes.contains("resource.invoke") == true
        accountLabel = registration?.email ?? "ChatGPT"
    }
    private func save(_ value: ChatGPTRegistration) throws {
        try KeychainStore.shared.setLocalData(JSONEncoder().encode(value), for: account)
        registration = value; publish()
    }
    private func hostID() throws -> String {
        if let bytes = try KeychainStore.shared.localData(for: hostAccount), let value = String(data: bytes, encoding: .utf8), value.hasPrefix("urn:uuid:"), UUID(uuidString: String(value.dropFirst(9))) != nil { return value }
        let value = "urn:uuid:\(UUID().uuidString.lowercased())"
        try KeychainStore.shared.setLocalData(Data(value.utf8), for: hostAccount); return value
    }
    func signIn() async throws {
        guard supportsSignIn else { throw ChatGPTError.unsupported }
        guard !isSigningIn, refreshTask == nil else { throw ChatGPTError.invalidAuthorization }
        // An unreadable record must not be silently replaced.
        if let data = try KeychainStore.shared.localData(for: account) { registration = try JSONDecoder().decode(ChatGPTRegistration.self, from: data)
            if suppressRestoration { registration?.accessToken = nil; registration?.refreshToken = nil; registration?.idToken = nil; publish() }
        }
        isSigningIn = true; defer { isSigningIn = false }
        let attempt = generation
        let previous = registration
        let state = try ChatGPTAuthorization.random(), nonce = try ChatGPTAuthorization.random(), verifier = try ChatGPTAuthorization.random()
        let listener = ChatGPTLoopback(); let redirect = try await listener.start(); defer { listener.cancel() }
        var fields = ["client_id": previous?.clientID ?? "dynamic_agent_client", "ext_agent_host_id": try hostID(), "response_type": "code", "redirect_uri": redirect.absoluteString, "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct", "resource": ChatGPTAuthorization.resource, "state": state, "nonce": nonce, "code_challenge_method": "S256", "code_challenge": ChatGPTAuthorization.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))]
        if previous == nil { fields["agent_name_hint"] = "Nova" }
        fields["id_token_hint"] = previous?.idToken; fields["login_hint"] = previous?.email
        var components = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        let browser = ChatGPTBrowser()
        try browser.open(components.url!) { listener.cancel() }
        defer { browser.cancel() }
        let callback = try await listener.wait()
        let (code, issued) = try ChatGPTAuthorization.callback(callback, redirect: redirect, state: state, clientID: previous?.clientID)
        browser.cancel()
        let tokens = try await ChatGPTAuthorization.tokens(["grant_type": "authorization_code", "client_id": issued, "code": code, "code_verifier": verifier, "redirect_uri": redirect.absoluteString, "resource": ChatGPTAuthorization.resource])
        let scopes = try ChatGPTAuthorization.scopes(tokens.scope)
        guard let jwt = tokens.id_token, let refresh = tokens.refresh_token, !refresh.isEmpty else { throw ChatGPTError.invalidAuthorization }
        let (subject, email) = try await ChatGPTAuthorization.identity(jwt, clientID: issued, nonce: nonce)
        guard attempt == generation, previous == nil || previous?.subject == subject else { throw ChatGPTError.invalidIdentity }
        try save(ChatGPTRegistration(clientID: issued, subject: subject, email: email, idToken: jwt, accessToken: tokens.access_token, refreshToken: refresh, scopes: scopes, expiresAt: Date().addingTimeInterval(tokens.expires_in)))
        UserDefaults.standard.removeObject(forKey: Self.logoutTombstoneKey)
        suppressRestoration = false; lastError = nil
    }
    func signOut() async throws {
        UserDefaults.standard.set(true, forKey: Self.logoutTombstoneKey)
        suppressRestoration = true
        generation = UUID(); refreshTask?.cancel(); refreshTask = nil
        guard var value = registration else { return }
        let refresh = value.refreshToken
        value.accessToken = nil; value.refreshToken = nil; value.idToken = nil; value.scopes = []
        // Clear locally before awaiting any network request; stop inference immediately.
        registration = value; publish(); suppressRestoration = true
        var storageError: Error?
        do { try save(value) } catch { storageError = error }
        guard let refresh else { if let storageError { throw storageError }; return }
        do {
            let (data, response) = try await ChatGPTAuthorization.network.data(from: URL(string: "https://auth.openai.com/.well-known/openid-configuration")!)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 65536,
                  let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let endpoint = config["revocation_endpoint"] as? String, let url = URL(string: endpoint), url.scheme == "https", url.host == "auth.openai.com", url.user == nil, url.password == nil else { throw ChatGPTError.revocationUnconfirmed }
            _ = try await ChatGPTAuthorization.post(endpoint, fields: ["token": refresh, "token_type_hint": "refresh_token", "client_id": value.clientID])
        } catch { lastError = ChatGPTError.revocationUnconfirmed.localizedDescription; throw ChatGPTError.revocationUnconfirmed }
        if let storageError { lastError = "Signed out for this run. Secure storage could not be cleared; retry sign-out before restarting Nova."; throw storageError }
    }
    private func accessToken() async throws -> String {
        guard !isSigningIn, !suppressRestoration else { throw ChatGPTError.disconnected }
        guard let current = registration, current.accessToken != nil, let refresh = current.refreshToken else { throw ChatGPTError.disconnected }
        _ = try ChatGPTAuthorization.scopes(current.scopes.joined(separator: " "))
        if current.expiresAt > Date().addingTimeInterval(60), let token = current.accessToken { return token }
        if let refreshTask {
            let epoch = generation; let next = try await refreshTask.value
            guard epoch == generation, let token = next.accessToken else { throw CancellationError() }
            return token
        }
        let epoch = generation
        let task = Task<ChatGPTRegistration, Error> {
            let tokens = try await ChatGPTAuthorization.tokens(["grant_type": "refresh_token", "client_id": current.clientID, "refresh_token": refresh, "resource": ChatGPTAuthorization.resource])
            var next = current
            next.scopes = try tokens.scope.map { try ChatGPTAuthorization.scopes($0) } ?? current.scopes
            if let jwt = tokens.id_token {
                let (subject, _) = try await ChatGPTAuthorization.identity(jwt, clientID: current.clientID, nonce: nil)
                guard subject == current.subject else { throw ChatGPTError.invalidIdentity }; next.idToken = jwt
            }
            next.accessToken = tokens.access_token; next.refreshToken = tokens.refresh_token ?? refresh; next.expiresAt = Date().addingTimeInterval(tokens.expires_in)
            guard epoch == generation else { throw CancellationError() }
            try save(next)
            return next
        }
        refreshTask = task
        defer { if epoch == generation { refreshTask = nil } }
        let next = try await task.value
        guard epoch == generation else { throw CancellationError() }
        return next.accessToken!
    }
    func checkAIConnection() async throws {
        let token = try await accessToken()
        _ = try await ChatGPTInferenceClient.eligibleModel(token: token)
    }

    func generatedJSON(prompt: String, instructions: String) async throws -> String {
        let epoch = generation; let token = try await accessToken()
        let output = try await ChatGPTInferenceClient.generate(token: token, prompt: prompt, instructions: instructions)
        guard epoch == generation else { throw CancellationError() }
        return output
    }
}
