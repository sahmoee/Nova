//
//  DeepLink.swift
//  Nova
//
//  Parses nova:// URLs into in-app destinations. Deep links power Shortcuts,
//  widgets, Top Shelf, and QR-based setup — anything that needs to jump straight to
//  a place in the app from outside it.
//
//  Supported forms:
//    nova://home                     -> Home tab
//    nova://discover                 -> Discover tab
//    nova://ai                       -> AI tab
//    nova://new                      -> New & Hot tab
//    nova://library                  -> Library tab
//    nova://settings                 -> Settings tab
//    nova://settings/sources         -> Settings tab, Sources screen
//    nova://movie/<contentKey>       -> open a movie's detail
//    nova://show/<contentKey>        -> open a show's detail
//    nova://continue                 -> Library tab (Continue Watching)
//
//  contentKey is the same stable key used everywhere else (e.g. "imdb:tt0111161"
//  or "tmdb:movie:27205"). Note the catalog placeholder URL "nova://catalog/<key>"
//  is an internal playback marker, not a navigation link, and is handled separately.
//

import Foundation

enum DeepLink: Equatable {
    case tab(AppTab)
    case settingsSources
    case content(contentKey: String, isShow: Bool)
    case continueWatching
    case search(query: String)
    /// A Stremio-style addon link (stremio://host/path/manifest.json). Nova always
    /// asks before installing; the link only proposes the manifest URL.
    case installAddon(manifestURL: URL)

    /// Parses a Nova URL (nova://…) or a stremio:// addon install link.
    static func parse(_ url: URL) -> DeepLink? {
        if url.scheme?.lowercased() == "stremio" {
            return addonManifestURL(fromStremioLink: url).map { .installAddon(manifestURL: $0) }
        }
        let supportedSchemes = ["nova"]
        guard let scheme = url.scheme?.lowercased(), supportedSchemes.contains(scheme) else {
            return nil
        }

        // URL(string:) puts the first path segment in `host` for custom schemes,
        // e.g. nova://movie/tt123 -> host "movie", path "/tt123".
        let head = (url.host ?? "").lowercased()
        let tail = url.pathComponents.filter { $0 != "/" }

        switch head {
        case "home":     return .tab(.home)
        case "discover": return .tab(.discover)
        case "ai":       return .tab(.ai)
        case "new", "new-and-hot": return .tab(.discover)
        case "library":  return .tab(.library)
        case "tracker":  return .tab(.tracker)
        case "movies":   return .tab(.movies)
        case "shows":    return .tab(.series)
        case "continue": return .continueWatching
        case "search":
            let terms = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "q" } ?? []
            guard terms.count == 1, let value = terms[0].value,
                  let query = normalizedSearchQuery(value) else { return nil }
            return .search(query: query)
        case "settings":
            if tail.first?.lowercased() == "sources" { return .settingsSources }
            return .tab(.settings)
        case "movie":
            guard let key = tail.first else { return nil }
            return .content(contentKey: key, isShow: false)
        case "show", "series", "tv":
            guard let key = tail.first else { return head == "series" ? .tab(.series) : nil }
            return .content(contentKey: key, isShow: true)
        default:
            return nil
        }
    }
    /// Maps stremio://host/path/manifest.json to its HTTPS manifest. Rejects links
    /// without a host, with embedded credentials, or not ending in manifest.json.
    static func addonManifestURL(fromStremioLink url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.path.lowercased().hasSuffix("/manifest.json"),
              url.absoluteString.count <= 2048 else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    /// One bounded, encoded contract shared by Shortcuts and incoming links.
    static func normalizedSearchQuery(_ raw: String) -> String? {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 500,
              query.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return query
    }

    static func searchURL(for raw: String) -> URL? {
        guard let query = normalizedSearchQuery(raw) else { return nil }
        var components = URLComponents()
        components.scheme = "nova"
        components.host = "search"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
    }

    /// The fragment contains a one-time decrypting secret. It never goes in an
    /// HTTPS request, query string, analytics event, or persistent preference.
    static func setupURL(for raw: String) -> URL? {
        guard let code = encryptedSetupCode(raw) else { return nil }
        var parts = URLComponents()
        parts.scheme = "nova"
        parts.host = "setup"
        parts.fragment = code
        return parts.url
    }

    static func setupCode(from url: URL) -> String? {
        guard url.absoluteString.utf8.count <= 150,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "nova", parts.host?.lowercased() == "setup",
              parts.port == nil, parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/", parts.query == nil,
              let token = parts.fragment else { return nil }
        return encryptedSetupCode(token)
    }

    private static func encryptedSetupCode(_ raw: String) -> String? {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = code.split(separator: "~", omittingEmptySubsequences: false)
        guard code.utf8.count == 53, parts.count == 2,
              parts[0].range(of: "^[A-Za-z2-9]{8}$", options: .regularExpression) != nil,
              let key = Data(base64Encoded: String(parts[1])), key.count == 32,
              key.base64EncodedString() == parts[1] else { return nil }
        return parts[0].uppercased() + "~" + parts[1]
    }

}
