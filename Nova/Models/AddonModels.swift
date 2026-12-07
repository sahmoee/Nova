//
//  AddonModels.swift
//  Nova
//
//  Models for Stremio-protocol addons. A user installs an addon by its manifest
//  URL; Nova then queries it for streams (and optionally subtitles/catalogs).
//  AIOStreams and Comet are ordinary addons that speak this same protocol, so a
//  generic client covers all three; presets just prefill the URL.
//

import Foundation
import CommonCrypto
import CryptoKit
import Security
#if canImport(FoundationXML)
import FoundationXML
#endif

// MARK: - Installed addon

/// A user-installed addon. The transport URL points at the addon's manifest.json;
/// resource requests are built relative to its base.
struct InstalledAddon: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var manifestURL: URL
    var name: String
    var version: String?
    var description: String?
    var resources: [String]        // e.g. ["stream", "subtitles", "catalog", "meta"]
    var types: [String]            // e.g. ["movie", "series"]
    var catalogs: [AddonCatalogRef] // browsable catalogs (for live TV + shelves)
    var isEnabled: Bool
    var addedDate: Date
    /// Optional user-assigned category for grouping (e.g. "Movies", "Live TV").
    var category: String?
    /// Optional user tags for filtering.
    var tags: [String]
    var protectedTransport: Bool?

    init(
        id: UUID = UUID(),
        manifestURL: URL,
        name: String,
        version: String? = nil,
        description: String? = nil,
        resources: [String] = [],
        types: [String] = [],
        catalogs: [AddonCatalogRef] = [],
        isEnabled: Bool = true,
        addedDate: Date = Date(),
        category: String? = nil,
        tags: [String] = [],
        protectedTransport: Bool? = nil
    ) {
        self.id = id
        self.manifestURL = manifestURL
        self.name = name
        self.version = version
        self.description = description
        self.resources = resources
        self.types = types
        self.catalogs = catalogs
        self.isEnabled = isEnabled
        self.addedDate = addedDate
        self.category = category
        self.tags = tags
        self.protectedTransport = protectedTransport
    }

    /// Tolerant decoder: older persisted addons predate `category` and `tags`, so
    /// those keys may be absent. Decode them if present, else use safe defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        manifestURL = try c.decode(URL.self, forKey: .manifestURL)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        resources = try c.decodeIfPresent([String].self, forKey: .resources) ?? []
        types = try c.decodeIfPresent([String].self, forKey: .types) ?? []
        catalogs = try c.decodeIfPresent([AddonCatalogRef].self, forKey: .catalogs) ?? []
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        addedDate = try c.decodeIfPresent(Date.self, forKey: .addedDate) ?? Date()
        category = try c.decodeIfPresent(String.self, forKey: .category)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        protectedTransport = try c.decodeIfPresent(Bool.self, forKey: .protectedTransport)
    }

    /// The base URL (manifest URL with the trailing manifest.json removed).
    var baseURL: URL {
        guard var components = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false),
              components.percentEncodedPath.lowercased().hasSuffix("/manifest.json") else {
            return manifestURL
        }
        components.percentEncodedPath = String(components.percentEncodedPath.dropLast("/manifest.json".count))
        return components.url ?? manifestURL
    }

    func supports(resource: String) -> Bool {
        resources.contains { $0.caseInsensitiveCompare(resource) == .orderedSame }
    }

    /// Some addons require a secret/config token embedded in the URL path.
    /// The complete URL is stored in Keychain; this model only persists a redacted URL.
    var requiresConfiguredURL: Bool { requiresProtectedTransport || manifestURLContainsSensitiveConfiguration }

    var requiresProtectedTransport: Bool {
        let host = manifestURL.host?.lowercased() ?? ""
        return protectedTransport == true || host.contains("aiostreams") || host.contains("comet")
    }

    /// Stable across devices because the redacted record keeps the same UUID.
    var secureManifestAccount: String { "addon.manifest.\(id.uuidString)" }

    var manifestURLContainsSensitiveConfiguration: Bool {
        guard let components = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false) else { return false }
        return components.user != nil || components.password != nil || components.query != nil
            || components.fragment != nil || components.percentEncodedPath != "/manifest.json"
    }

    var redactedManifestURL: URL {
        guard manifestURLContainsSensitiveConfiguration,
              var components = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false) else { return manifestURL }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        components.path = "/manifest.json"
        return components.url ?? manifestURL
    }

    var storageRecord: Self {
        guard manifestURLContainsSensitiveConfiguration else { return self }
        var copy = self
        copy.protectedTransport = true
        copy.manifestURL = redactedManifestURL
        return copy
    }
}

enum AddonInventoryRestorePolicy {
    static func acceptsCloud(addons: [InstalledAddon], explicitlyEmpty: Bool, revision: Double,
                             localRevision: Double, forcingPull: Bool) -> Bool {
        (!addons.isEmpty || explicitlyEmpty)
            && (forcingPull || localRevision == 0 || revision >= localRevision)
    }

    static func sanitizedData(_ data: Data?) -> Data? {
        guard let data, let addons = try? JSONDecoder().decode([InstalledAddon].self, from: data) else { return nil }
        return try? JSONEncoder().encode(addons.map(\.storageRecord))
    }
}

// MARK: - Addon manifest (subset of the Stremio manifest schema)

struct AddonManifest: Codable, Hashable {
    let id: String
    let name: String
    let version: String?
    let description: String?
    let resources: [ManifestResource]?
    let types: [String]?
    let catalogs: [ManifestCatalog]?

    /// Normalized resource names ("stream", "subtitles", …) regardless of whether
    /// the manifest used the short string form or the object form.
    var resourceNames: [String] {
        guard let resources else { return [] }
        return resources.map { $0.name }
    }
}

/// Resources can be either a bare string ("stream") or an object
/// ({ name: "stream", types: [...] }). This decodes both.
struct ManifestResource: Codable, Hashable {
    let name: String
    let types: [String]?

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer().decode(String.self) {
            name = single
            types = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        types = try c.decodeIfPresent([String].self, forKey: .types)
    }

    enum CodingKeys: String, CodingKey { case name, types }
}

struct ManifestCatalog: Codable, Hashable {
    let type: String
    let id: String
    let name: String?
}

/// A browsable catalog exposed by an addon (e.g. "Live TV", "Trending"). Stored on
/// the InstalledAddon so the app can offer it as a home shelf or a channel list.
struct AddonCatalogRef: Codable, Hashable, Identifiable, Sendable {
    var type: String       // "tv", "movie", "series", "channel"
    var catalogID: String  // the addon's catalog id
    var name: String       // display name

    var id: String { "\(type)|\(catalogID)" }
    var isLiveTV: Bool { type == "tv" || type == "channel" }
}

// MARK: - Stream response

/// The shape of an addon's /stream/{type}/{id}.json response.
struct AddonStreamResponse: Codable {
    let streams: [AddonStream]?
}

/// A raw stream entry from an addon, before Nova parses/ranks it.
struct AddonStream: Codable {
    let name: String?
    let title: String?
    let description: String?      // some addons use description instead of title
    let url: String?
    let ytId: String?
    let infoHash: String?
    let fileIdx: Int?
    let behaviorHints: AddonBehaviorHints?

    enum CodingKeys: String, CodingKey {
        case name, title, description, url, ytId, infoHash, fileIdx, behaviorHints
    }
}

struct AddonBehaviorHints: Codable, Hashable {
    let bingeGroup: String?
    let notWebReady: Bool?
    let filename: String?
    let videoSize: Int64?
}

// MARK: - Kodi repository compatibility

/// Metadata Nova can safely read from Kodi's `addons.xml` / `addon.xml` format.
/// Kodi executable code is intentionally never loaded: standard plug-ins depend on
/// Kodi's embedded Python or binary ABI and cannot be sandboxed as native iOS code.
struct KodiAddonPackage: Identifiable, Hashable {
    enum Compatibility: Hashable {
        case repository
        case portablePlaylist
        case kodiRuntimeRequired

        var title: String {
            switch self {
            case .repository: return "Repository supported"
            case .portablePlaylist: return "Portable playlist"
            case .kodiRuntimeRequired: return "Kodi runtime required"
            }
        }
    }

    var id: String
    var name: String
    var version: String
    var provider: String?
    var summary: String?
    var description: String?
    var extensionPoints: [String]
    var dependencies: [String]
    var packageURL: URL?
    var iconURL: URL?
    var repositoryInfoURL: URL?
    var repositoryDataURL: URL?

    var compatibility: Compatibility {
        if repositoryInfoURL != nil || extensionPoints.contains("xbmc.addon.repository") {
            return .repository
        }
        if extensionPoints.contains(where: { $0.contains("playlist") || $0.contains("iptv") }) {
            return .portablePlaylist
        }
        return .kodiRuntimeRequired
    }
}

struct KodiRepositoryIndex: Hashable {
    var sourceURL: URL
    var packages: [KodiAddonPackage]
}

enum KodiRepositoryError: LocalizedError {
    case invalidXML
    case noAddons
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidXML: return "That file is not valid Kodi add-on XML."
        case .noAddons: return "No Kodi add-ons were found in that file."
        case .invalidResponse: return "The Kodi repository could not be downloaded."
        }
    }
}

/// Reads public Kodi repository metadata. It does not evaluate Python, shared
/// libraries, settings, or arbitrary package contents.
enum KodiRepositoryClient {
    static func load(from sourceURL: URL) async throws -> KodiRepositoryIndex {
        var request = URLRequest(url: sourceURL)
        request.timeoutInterval = 25
        let (data, response) = try await AppNetworking.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { throw KodiRepositoryError.invalidResponse }
        var parsed = try KodiAddonXMLParser.parse(data: data, sourceURL: sourceURL)

        // A repository add-on's own addon.xml points at the real addons.xml index.
        if parsed.count == 1, let infoURL = parsed[0].repositoryInfoURL,
           infoURL != sourceURL {
            var indexRequest = URLRequest(url: infoURL)
            indexRequest.timeoutInterval = 25
            let (indexData, indexResponse) = try await AppNetworking.shared.data(for: indexRequest)
            guard let indexHTTP = indexResponse as? HTTPURLResponse,
                  (200..<300).contains(indexHTTP.statusCode) else {
                throw KodiRepositoryError.invalidResponse
            }
            let dataBase = parsed[0].repositoryDataURL
            parsed = try KodiAddonXMLParser.parse(data: indexData, sourceURL: infoURL,
                                                   packageBaseURL: dataBase)
        }
        guard !parsed.isEmpty else { throw KodiRepositoryError.noAddons }
        return KodiRepositoryIndex(sourceURL: sourceURL, packages: parsed)
    }

    static func parse(data: Data, sourceURL: URL) throws -> KodiRepositoryIndex {
        let packages = try KodiAddonXMLParser.parse(data: data, sourceURL: sourceURL)
        guard !packages.isEmpty else { throw KodiRepositoryError.noAddons }
        return KodiRepositoryIndex(sourceURL: sourceURL, packages: packages)
    }
}

private final class KodiAddonXMLParser: NSObject, XMLParserDelegate {
    private struct Builder {
        var id = ""
        var name = ""
        var version = ""
        var provider: String?
        var summary: String?
        var description: String?
        var extensions: [String] = []
        var dependencies: [String] = []
        var icon: String?
        var repoInfo: String?
        var repoData: String?
    }

    private let sourceURL: URL
    private let packageBaseURL: URL?
    private var builder: Builder?
    private var values: [KodiAddonPackage] = []
    private var text = ""
    private var currentElement = ""
    private var insideAssets = false

    private init(sourceURL: URL, packageBaseURL: URL?) {
        self.sourceURL = sourceURL
        self.packageBaseURL = packageBaseURL
    }

    static func parse(data: Data, sourceURL: URL, packageBaseURL: URL? = nil) throws -> [KodiAddonPackage] {
        let delegate = KodiAddonXMLParser(sourceURL: sourceURL, packageBaseURL: packageBaseURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { throw KodiRepositoryError.invalidXML }
        return delegate.values
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.lowercased()
        text = ""
        if currentElement == "addon" {
            builder = Builder(id: attributeDict["id"] ?? "",
                              name: attributeDict["name"] ?? "",
                              version: attributeDict["version"] ?? "",
                              provider: attributeDict["provider-name"])
        } else if currentElement == "extension", let point = attributeDict["point"] {
            builder?.extensions.append(point)
        } else if currentElement == "import", let addon = attributeDict["addon"] {
            builder?.dependencies.append(addon)
        } else if currentElement == "assets" {
            insideAssets = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let element = elementName.lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch element {
        case "summary": if builder?.summary == nil, !value.isEmpty { builder?.summary = value }
        case "description": if builder?.description == nil, !value.isEmpty { builder?.description = value }
        case "icon": if insideAssets, !value.isEmpty { builder?.icon = value }
        case "info": if !value.isEmpty { builder?.repoInfo = value }
        case "datadir": if !value.isEmpty { builder?.repoData = value }
        case "assets": insideAssets = false
        case "addon":
            if let item = builder, !item.id.isEmpty {
                let dataBase = resolve(item.repoData)
                let packageBase = packageBaseURL ?? dataBase
                let zip = packageBase.map {
                    $0.appendingPathComponent(item.id, isDirectory: true)
                        .appendingPathComponent("\(item.id)-\(item.version).zip")
                }
                values.append(KodiAddonPackage(
                    id: item.id, name: item.name.isEmpty ? item.id : item.name,
                    version: item.version, provider: item.provider,
                    summary: item.summary, description: item.description,
                    extensionPoints: Array(Set(item.extensions)).sorted(),
                    dependencies: Array(Set(item.dependencies)).sorted(),
                    packageURL: zip, iconURL: resolve(item.icon),
                    repositoryInfoURL: resolve(item.repoInfo), repositoryDataURL: dataBase
                ))
            }
            builder = nil
        default: break
        }
        text = ""
        currentElement = ""
    }

    private func resolve(_ string: String?) -> URL? {
        guard let string, !string.isEmpty else { return nil }
        if let absolute = URL(string: string), absolute.scheme != nil { return absolute }
        return URL(string: string, relativeTo: sourceURL.deletingLastPathComponent())?.absoluteURL
    }
}

// MARK: - Subtitle response

struct AddonSubtitleResponse: Codable {
    let subtitles: [AddonSubtitle]?
}

struct AddonSubtitle: Codable {
    let id: String?
    let url: String?
    let lang: String?
    let SubEncoding: String?
}

// MARK: - Catalog responses (home shelves + live TV)

struct AddonCatalogResponse: Codable {
    let metas: [AddonMeta]?
}

/// A meta preview returned by a catalog. Maps to a CatalogItem for display.
struct AddonMeta: Codable {
    let id: String
    let type: String?
    let name: String?
    let poster: String?
    let background: String?
    let logo: String?
    let description: String?
    let releaseInfo: String?     // often a year or year range
    let imdbRating: String?
    let genres: [String]?

    func toCatalogItem(defaultType: String) -> CatalogItem? {
        let typeStr = type ?? defaultType
        let contentType: ContentType = {
            switch typeStr {
            case "movie": return .movie
            case "series": return .series
            case "tv", "channel": return .tv
            default: return .movie
            }
        }()

        // Build a content id. Live channels and addon-specific ids use the raw id;
        // IMDB-style ids (tt...) populate the imdb field for cross-service linking.
        var cid: ContentID
        if id.hasPrefix("tt") {
            cid = ContentID(imdb: id, type: contentType)
        } else {
            cid = ContentID(addonItemID: id, type: contentType)
        }

        let year = Int(releaseInfo?.prefix(4) ?? "")
        return CatalogItem(
            contentID: cid,
            title: name ?? id,
            overview: description,
            posterURL: URL(string: poster ?? logo ?? ""),
            backdropURL: URL(string: background ?? ""),
            year: year,
            rating: Double(imdbRating ?? ""),
            genres: genres ?? []
        )
    }
}

// MARK: - Preset addons (prefill helpers)

enum AddonPreset: String, CaseIterable, Identifiable {
    case aioStreams
    case mediaFusion
    case comet
    case torrentio
    case tmdb
    case iptvOrg
    case usaTV

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .aioStreams:  return "AIOStreams"
        case .mediaFusion: return "MediaFusion"
        case .comet:       return "Comet"
        case .torrentio:   return "Torrentio"
        case .tmdb:        return "TMDB Catalogs"
        case .iptvOrg:     return "IPTV-org (Live TV)"
        case .usaTV:       return "USA TV (Live TV)"
        }
    }

    var blurb: String {
        switch self {
        case .aioStreams:
            return "Aggregates multiple stream providers into one clean, deduplicated, filterable list. The top pick. Needs a configured instance URL."
        case .mediaFusion:
            return "All-in-one movies, series, and live TV/sports. Works with Real-Debrid and other debrid services. Needs a configured instance URL."
        case .comet:
            return "A fast, lightweight stream resolver with built-in proxy streaming. Good secondary source. Needs a configured instance URL."
        case .torrentio:
            return "The long-standing torrent source addon. Pairs with your Real-Debrid account. Best configured on your own instance."
        case .tmdb:
            return "Adds trending, popular, top-rated, and upcoming catalog rows from TMDB for browsing."
        case .iptvOrg:
            return "Free, public live TV channels from the open-source iptv-org project. The safest live-TV source."
        case .usaTV:
            return "180+ live US channels (news, sports, entertainment) from public IPTV links."
        }
    }

    /// A directly-installable manifest URL when the addon offers a public instance
    /// that needs no per-user configuration. nil means the user supplies their own
    /// configured URL (most aggregators require a config path).
    var directURL: String? {
        switch self {
        case .torrentio: return "https://torrentio.strem.fun/manifest.json"
        default:         return nil
        }
    }

    var requiresOwnURL: Bool { directURL == nil }

    /// Step-by-step setup instructions shown in the add sheet.
    var steps: [String] {
        switch self {
        case .aioStreams:
            return [
                "Open aiostreams.elfhosted.com/configure in a browser.",
                "Choose your sources and a debrid provider if you have one.",
                "Copy the generated manifest URL it gives you.",
                "Paste it below and tap Install."
            ]
        case .mediaFusion:
            return [
                "Open the MediaFusion configure page in a browser.",
                "Pick your providers and add your debrid account if you have one.",
                "Copy the generated manifest URL.",
                "Paste it below and tap Install."
            ]
        case .comet:
            return [
                "Open comet.elfhosted.com/configure in a browser.",
                "Configure it and add your debrid account if you have one.",
                "Copy the generated manifest URL.",
                "Paste it below and tap Install."
            ]
        case .torrentio:
            return [
                "Tap Quick Add to install Torrentio, or open torrentio.strem.fun for a custom config.",
                "Connect Real-Debrid in Settings so it can return cached streams."
            ]
        case .tmdb:
            return [
                "Open the TMDB addon's configure page in a browser (search 'TMDB Stremio addon').",
                "Copy its manifest URL.",
                "Paste it below and tap Install for trending and popular catalog rows."
            ]
        case .iptvOrg:
            return [
                "Find the iptv-org Stremio addon manifest URL (from its GitHub or the community addons list).",
                "Paste it below and tap Install.",
                "Open Discover then Live TV to watch the free public channels."
            ]
        case .usaTV:
            return [
                "Find a USA TV addon manifest URL from the Stremio community addons list.",
                "Paste it below and tap Install.",
                "Open Discover ▸ Live TV to watch."
            ]
        }
    }

    /// The host used to expand a pasted bare config id into a full manifest URL, for
    /// aggregators whose configure page hands the user only an opaque id.
    var hostForBareConfig: String? {
        switch self {
        case .aioStreams: return "https://aiostreams.elfhosted.com"
        case .comet:      return "https://comet.elfhosted.com"
        default:          return nil
        }
    }

    /// A hint URL template shown as a placeholder.
    var placeholderURL: String {
        switch self {
        case .aioStreams:  return "https://aiostreams.elfhosted.com/<config>/manifest.json"
        case .mediaFusion: return "https://<mediafusion-host>/<config>/manifest.json"
        case .comet:       return "https://comet.elfhosted.com/<config>/manifest.json"
        case .usaTV:       return "https://<usa-tv-host>/manifest.json"
        default:           return "https://…/manifest.json"
        }
    }

    var systemImage: String {
        switch self {
        case .aioStreams:  return "square.stack.3d.up"
        case .mediaFusion: return "rectangle.stack.badge.play"
        case .comet:       return "sparkles"
        case .torrentio:   return "arrow.down.circle"
        case .tmdb:        return "film.stack"
        case .iptvOrg:     return "dot.radiowaves.left.and.right"
        case .usaTV:       return "tv"
        }
    }
}


// MARK: - Explicit family Files backup (never used by ordinary exports or sync)

enum ProtectedAddonBackup {
    static let maximumFileBytes = 4 * 1024 * 1024
    private static let maximumPayloadBytes = 2 * 1024 * 1024
    private static let maximumEntries = 500
    private static let rounds: UInt32 = 600_000
    private static let format = "nova.protected-addons"

    struct Entry: Codable, Sendable {
        let addon: InstalledAddon
        let endpoint: URL?
    }

    enum Failure: LocalizedError {
        case passphrase, malformed, unlock, cryptography
        var errorDescription: String? {
            switch self {
            case .passphrase: return "Use a unique passphrase of at least 20 characters."
            case .malformed: return "This is not a supported Nova protected backup, or it exceeds the backup limits."
            case .unlock: return "Couldn't unlock this backup. Check the passphrase and that the file is intact."
            case .cryptography: return "Couldn't encrypt the backup. Nothing was exported."
            }
        }
    }

    private struct Envelope: Codable {
        let format: String
        let version: Int
        let salt: Data
        let ciphertext: Data
    }

    static func acceptsPassphrase(_ value: String) -> Bool {
        value.utf8.count <= 1024 && value.count >= 20 &&
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func seal(_ entries: [Entry], passphrase: String) throws -> Data {
        guard !entries.isEmpty, entries.count <= maximumEntries else { throw Failure.malformed }
        let plaintext = try JSONEncoder().encode(entries)
        guard plaintext.count <= maximumPayloadBytes else { throw Failure.malformed }

        var salt = Data(count: 32)
        let rngStatus = salt.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base)
        }
        guard rngStatus == errSecSuccess else { throw Failure.cryptography }
        let key = try derive(passphrase, salt: salt)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: additionalData(salt: salt))
        guard let ciphertext = box.combined else { throw Failure.cryptography }
        return try JSONEncoder().encode(Envelope(format: format, version: 1, salt: salt, ciphertext: ciphertext))
    }

    static func open(_ data: Data, passphrase: String) throws -> [Entry] {
        guard data.count <= maximumFileBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.format == format, envelope.version == 1, envelope.salt.count == 32,
              (28...(maximumPayloadBytes + 28)).contains(envelope.ciphertext.count) else {
            throw Failure.malformed
        }
        let key = try derive(passphrase, salt: envelope.salt)
        guard let box = try? AES.GCM.SealedBox(combined: envelope.ciphertext),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: additionalData(salt: envelope.salt)) else {
            throw Failure.unlock
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: plaintext),
              !entries.isEmpty, entries.count <= maximumEntries else { throw Failure.malformed }
        return entries
    }

    private static func additionalData(salt: Data) -> Data {
        Data("nova.protected-addons/v1/PBKDF2-SHA256-600000/AES-256-GCM".utf8) + salt
    }

    private static func derive(_ passphrase: String, salt: Data) throws -> SymmetricKey {
        guard acceptsPassphrase(passphrase) else { throw Failure.passphrase }
        // Derive only with the compiled work factor for this envelope version.
        // The file cannot choose a work factor or force an unbounded allocation.
        var password = Data(passphrase.utf8)
        defer { password.resetBytes(in: 0..<password.count) }
        var keyBytes = Data(count: 32)
        defer { keyBytes.resetBytes(in: 0..<keyBytes.count) }
        let status = keyBytes.withUnsafeMutableBytes { key in
            salt.withUnsafeBytes { salt in
                password.withUnsafeBytes { password in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         password.bindMemory(to: Int8.self).baseAddress, password.count,
                                         salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                                         key.bindMemory(to: UInt8.self).baseAddress, key.count)
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.cryptography }
        return SymmetricKey(data: keyBytes)
    }
}
