//
//  NovaWorkerConfiguration.swift
//  Nova
//
//  Shared identity and URL construction for Nova's Cloudflare Worker.
//  Nova ships with the unified production endpoint and still permits an
//  explicit self-hosted override.
//

import Foundation

enum NovaWorkerConfiguration {
    static let serviceName = "nova-ai-worker"
    static let anthropicSecretName = "ANTHROPIC_API_KEY"
    static let sharedTokenSecretName = "NOVA_SHARED_TOKEN"
    static let defaultBaseURL = "https://api.sowensstudios.com/nova"
    static let exampleBaseURL = defaultBaseURL

    /// Worker requests can contain private searches and an optional bearer token.
    /// Require an HTTPS origin; credentials belong in Keychain, never in the URL.
    static func baseURL(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? defaultBaseURL : trimmed
        guard var parts = URLComponents(string: candidate),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        parts.scheme = "https"
        parts.host = host
        if parts.port == 443 { parts.port = nil }
        let path = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // This retired first-party name already serves the same Nova deployment.
        // Do not generalize the migration to other hosts or custom paths.
        if host == "frametv-ai-worker.stocked.workers.dev", parts.port == nil,
           path.isEmpty || path == "nova" { return URL(string: defaultBaseURL) }
        if !path.isEmpty { parts.percentEncodedPath = "/" + path }
        else { parts.percentEncodedPath = "" }
        return parts.url
    }

    static func credentialEndpoint(_ value: String) -> String? {
        baseURL(value)?.absoluteString
    }

    /// A custom origin is eligible only after an explicit, device-local save.
    static func routingBase(savedAddress: String?, boundEndpoint: String?, preferHosted: Bool) -> URL {
        let hosted = URL(string: defaultBaseURL)!
        guard !preferHosted, let savedAddress, let boundEndpoint,
              let base = baseURL(savedAddress), base.absoluteString == boundEndpoint else { return hosted }
        return base
    }

    /// One authenticated request per explicit search. Model selection stays in the
    /// Worker, not the client, and there is no direct provider fallback.
    static func titlesRequest(base: URL, query: String, mode: String?, count: Int?,
                              headers: [String: String]) throws -> URLRequest {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw InputError.emptyQuery }
        guard clean.utf16.count <= 2_000 else { throw InputError.queryTooLong }
        struct Payload: Encodable {
            let query: String
            let mode: String?
            let count: Int?
        }
        let collections = mode == "collections"
        let payload = Payload(query: clean, mode: collections ? "collections" : nil,
                              count: collections ? min(max(count ?? 2, 2), 8) : nil)
        let url = endpoint(base: base, path: NovaIdentifiers.WorkerPath.titles)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }

    enum InputError: LocalizedError {
        case emptyQuery, queryTooLong

        var errorDescription: String? {
            switch self {
            case .emptyQuery: return "Enter a search first."
            case .queryTooLong: return "Shorten your search to 2,000 characters or fewer."
            }
        }
    }

    /// Appends a canonical Worker route while preserving a base path used by a
    /// custom domain or reverse proxy (for example, `/nova`).
    static func endpoint(base: URL, path: String) -> URL {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return base }
        if base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == trimmed {
            return base
        }
        return base.appendingPathComponent(trimmed)
    }

    static func healthEndpoint(base: URL) -> URL {
        endpoint(base: base, path: NovaIdentifiers.WorkerPath.health)
    }
}


/// The token and the exact service it is meant for are written together into
/// device-only Keychain. Legacy unbound tokens and imported URLs are not trusted.
struct NovaWorkerCredential: Codable {
    let endpoint: String
    let token: String

    func token(for base: URL) -> String? {
        guard endpoint == NovaWorkerConfiguration.credentialEndpoint(base.absoluteString),
              !token.isEmpty, token.utf8.count <= 4_096,
              token.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 127 }) else { return nil }
        return token
    }
}

final class NovaWorkerNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum NovaWorkerTransport {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: NovaWorkerNoRedirect(), delegateQueue: nil)
    }()
}

/// An installation credential, not the provider key or the reusable family PIN.
struct NovaFamilyAccess: Codable {
    private let token: String
    private let expiresAt: Date

    enum Error: LocalizedError, Equatable {
        case invalidCode, tryLater, unavailable, invalidResponse

        var errorDescription: String? {
            switch self {
            case .invalidCode: return "Enter the current four-digit family code."
            case .tryLater: return "Too many attempts. Wait and try again later."
            case .unavailable: return "Nova’s hosted service couldn’t verify access right now."
            case .invalidResponse: return "Nova’s hosted service returned an unexpected response."
            }
        }
    }

    static func isValidCode(_ input: String) -> Bool {
        let bytes = input.trimmingCharacters(in: .whitespacesAndNewlines).utf8
        return bytes.count == 4 && bytes.allSatisfy { (48...57).contains($0) }
    }

    static func unlockRequest(code input: String) throws -> URLRequest {
        guard isValidCode(input) else { throw Error.invalidCode }
        let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = URL(string: NovaWorkerConfiguration.defaultBaseURL)!
        var request = URLRequest(url: NovaWorkerConfiguration.endpoint(base: base, path: "family/unlock"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code": code])
        return request
    }

    static func readGrant(data: Data, status: Int, now: Date = .now) throws -> Self {
        switch status {
        case 200: break
        case 400, 401, 403: throw Error.invalidCode
        case 429: throw Error.tryLater
        default: throw Error.unavailable
        }
        struct WireGrant: Decodable { let token: String; let expiresAt: String }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let grant = try? JSONDecoder().decode(WireGrant.self, from: data),
              let expiry = formatter.date(from: grant.expiresAt) ?? ISO8601DateFormatter().date(from: grant.expiresAt),
              expiry > now,
              !grant.token.isEmpty, grant.token.utf8.count <= 1_024,
              grant.token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Error.invalidResponse
        }
        return Self(token: grant.token, expiresAt: expiry)
    }

    func token(for base: URL, now: Date = .now) -> String? {
        guard base.absoluteString == NovaWorkerConfiguration.defaultBaseURL, expiresAt > now else { return nil }
        return token
    }
}
