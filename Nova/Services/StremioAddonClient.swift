//
//  StremioAddonClient.swift
//  Nova
//
//  Generic client for Stremio-protocol addons. Works with any addon that exposes
//  a manifest and stream/subtitle resources — which includes Stremio community
//  addons, AIOStreams, and Comet. Nova never bundles or recommends addons; the
//  user installs their own by manifest URL.
//
//  Request shapes (Stremio protocol):
//    Manifest:   GET <base>/manifest.json
//    Streams:    GET <base>/stream/<type>/<id>.json
//    Subtitles:  GET <base>/subtitles/<type>/<id>.json
//  where <id> is an IMDB id for movies (tt123...) and imdb:season:episode for
//  series episodes (e.g. tt123:1:2).
//

import Foundation

enum AddonError: LocalizedError {
    case invalidManifestURL
    case manifestFetchFailed
    case notAStreamAddon
    case network(Error)
    case decoding(Error)

    var errorDescription: String? {
        switch self {
        case .invalidManifestURL:  return "That doesn't look like a valid addon manifest URL."
        case .manifestFetchFailed: return "Couldn't load the addon manifest. Check the URL."
        case .notAStreamAddon:     return "That addon doesn't provide streams."
        case .network(let e):      return "Network error contacting the addon: \(e.localizedDescription)"
        case .decoding:            return "Couldn't read the addon's response."
        }
    }
}

struct AddonProbe: Sendable {
    let manifestLatencyMS: Int
    let resourceLatencyMS: Int?
}

struct AddonStreamProgress: Sendable {
    enum Phase: Sendable, Equatable { case started, succeeded, failed, circuitOpen }
    let addonID: UUID
    let addonName: String
    let phase: Phase
    let streams: [StreamOption]
    let latencyMS: Int?
    let message: String?
}

struct AddonReliabilitySnapshot: Sendable {
    let successRate: Double
    let averageLatencyMS: Int?
    let consecutiveFailures: Int
    let circuitOpenUntil: Date?
}

private actor AddonReliabilityTracker {
    private struct State {
        var successes = 0
        var failures = 0
        var consecutiveFailures = 0
        var totalLatencyMS = 0
        var circuitOpenUntil: Date?
    }
    private var states: [UUID: State] = [:]

    func shouldAllow(_ id: UUID) -> Bool {
        guard let until = states[id]?.circuitOpenUntil else { return true }
        return until <= Date()
    }

    func recordSuccess(_ id: UUID, latencyMS: Int) {
        var state = states[id] ?? State()
        state.successes += 1
        state.consecutiveFailures = 0
        state.totalLatencyMS += latencyMS
        state.circuitOpenUntil = nil
        states[id] = state
    }

    func recordFailure(_ id: UUID) {
        var state = states[id] ?? State()
        state.failures += 1
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= 3 {
            let seconds = min(pow(2.0, Double(state.consecutiveFailures - 3)) * 30, 15 * 60)
            state.circuitOpenUntil = Date().addingTimeInterval(seconds)
        }
        states[id] = state
    }

    func snapshot(_ id: UUID) -> AddonReliabilitySnapshot {
        let state = states[id] ?? State()
        let attempts = state.successes + state.failures
        return AddonReliabilitySnapshot(
            successRate: attempts == 0 ? 1 : Double(state.successes) / Double(attempts),
            averageLatencyMS: state.successes == 0 ? nil : state.totalLatencyMS / state.successes,
            consecutiveFailures: state.consecutiveFailures,
            circuitOpenUntil: state.circuitOpenUntil
        )
    }
}

private final class ProtectedAddonRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // A redirect may forward a token-bearing path or query to another host.
        // A user should install the provider's final configured endpoint instead.
        completionHandler(nil)
    }
}

actor StremioAddonClient {

    private let session: URLSession
    private let protectedSession: URLSession
    private let decoder = JSONDecoder()
    private let reliability = AddonReliabilityTracker()

    init(session: URLSession = AppNetworking.shared) {
        self.session = session
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.protocolClasses = session.configuration.protocolClasses
        config.timeoutIntervalForResource = 45
        protectedSession = URLSession(configuration: config, delegate: ProtectedAddonRedirectDelegate(), delegateQueue: nil)
    }

    // MARK: - Manifest

    /// Fetches and parses an addon manifest, returning an InstalledAddon shell.
    /// Manifest fetch with exponential-backoff retry, for background contexts
    /// (update checks, health probes) where transient failures shouldn't count
    /// against the addon. Install flows keep the fast-fail fetchManifest below.
    func fetchManifestRetrying(at manifestURL: URL, installedAddon: InstalledAddon? = nil) async throws -> InstalledAddon {
        try await withRetry(maxAttempts: 3, initialDelay: 1.0) {
            try await self.fetchManifest(at: manifestURL, installedAddon: installedAddon)
        }
    }

    func fetchManifest(at manifestURL: URL, installedAddon: InstalledAddon? = nil) async throws -> InstalledAddon {
        let protected = installedAddon?.requiresConfiguredURL
            ?? InstalledAddon(manifestURL: manifestURL, name: "").manifestURLContainsSensitiveConfiguration
        // Short timeout, no retry, so a bad/unreachable URL fails quickly instead of
        // leaving the install button spinning for the full retry window.
        let req: URLRequest = {
            var r = URLRequest(url: manifestURL)
            r.timeoutInterval = 10
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            return r
        }()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await requestData(req, protected: protected, installedAddon: installedAddon)
        } catch let error as AddonCredentialError {
            throw error
        } catch {
            throw protected ? AddonError.manifestFetchFailed : AddonError.network(error)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw AddonError.manifestFetchFailed
        }
        if protected, let installedAddon { await AddonCredentialAudit.shared.recordConfirmedUse(of: installedAddon) }
        let manifest: AddonManifest
        do {
            manifest = try decoder.decode(AddonManifest.self, from: data)
        } catch {
            throw AddonError.decoding(error)
        }
        let catalogs = (manifest.catalogs ?? []).map {
            AddonCatalogRef(type: $0.type, catalogID: $0.id,
                            name: $0.name ?? "\($0.type.capitalized)")
        }
        return InstalledAddon(
            manifestURL: manifestURL,
            name: manifest.name,
            version: manifest.version,
            description: manifest.description,
            resources: manifest.resourceNames,
            types: manifest.types ?? [],
            catalogs: catalogs
        )
    }

    /// Exercises the manifest plus one real advertised resource, so a health check
    /// catches add-ons that are configured but whose backing service is broken.
    func probe(addon: InstalledAddon) async throws -> AddonProbe {
        let manifestStart = Date()
        _ = try await fetchManifest(at: addon.manifestURL, installedAddon: addon)
        let manifestMS = Int(Date().timeIntervalSince(manifestStart) * 1_000)
        let resourceStart = Date()
        if let catalog = addon.catalogs.first, addon.supports(resource: "catalog") {
            _ = try await self.catalog(from: addon, type: catalog.type,
                                       catalogID: catalog.catalogID, skip: 0)
        } else if addon.supports(resource: "stream") {
            _ = try await streams(from: addon, type: .movie, stremioID: "tt0111161")
        } else if addon.supports(resource: "subtitles") {
            _ = try await subtitles(from: addon, type: .movie, stremioID: "tt0111161")
        } else {
            return AddonProbe(manifestLatencyMS: manifestMS, resourceLatencyMS: nil)
        }
        return AddonProbe(manifestLatencyMS: manifestMS,
                          resourceLatencyMS: Int(Date().timeIntervalSince(resourceStart) * 1_000))
    }

    func reliabilitySnapshot(for addonID: UUID) async -> AddonReliabilitySnapshot {
        await reliability.snapshot(addonID)
    }

    // MARK: - Catalogs (home shelves + live TV channel lists)

    /// Fetches the metas for a catalog and maps them to CatalogItems.
    /// Optional `search` and `genre` become query params per the Stremio protocol.
    func catalog(from addon: InstalledAddon,
                 type: String,
                 catalogID: String,
                 search: String? = nil,
                 genre: String? = nil,
                 skip: Int = 0) async throws -> [CatalogItem] {
        guard addon.supports(resource: "catalog") else { return [] }

        var url = addon.baseURL
            .appendingPathComponent("catalog")
            .appendingPathComponent(type)

        // Extra path segments for search/genre (Stremio uses "/search=foo.json").
        // Values are encoded like JavaScript's encodeURIComponent (as Stremio's SDK
        // expects), so "&", "=" and "/" in a query cannot split the extras.
        var extras: [String] = []
        if let search, !search.isEmpty,
           let enc = search.addingPercentEncoding(withAllowedCharacters: .stremioExtraValueAllowed) {
            extras.append("search=\(enc)")
        }
        if let genre, !genre.isEmpty,
           let enc = genre.addingPercentEncoding(withAllowedCharacters: .stremioExtraValueAllowed) {
            extras.append("genre=\(enc)")
        }
        // Stremio pagination: "/skip=100.json" asks for the next page.
        if skip > 0 {
            extras.append("skip=\(skip)")
        }
        if extras.isEmpty {
            url.appendPathComponent("\(catalogID).json")
        } else {
            url.appendPathComponent(catalogID)
            // Append the pre-encoded segment verbatim: appendPathComponent would
            // escape the "%" again ("Tom%20Jerry" became "Tom%2520Jerry").
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
            components.percentEncodedPath += "/" + extras.joined(separator: "&") + ".json"
            guard let extended = components.url else { return [] }
            url = extended
        }

        guard await reliability.shouldAllow(addon.id) else { return [] }
        let start = Date()
        do {
            let response: AddonCatalogResponse = try await getJSON(url, addon: addon, wrap: AddonError.manifestFetchFailed)
            await reliability.recordSuccess(addon.id, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
            let metas = response.metas ?? []
            return metas.compactMap { $0.toCatalogItem(defaultType: type) }
        } catch {
            await reliability.recordFailure(addon.id)
            throw error
        }
    }

    /// Resolves the playable stream(s) for a live channel meta id.
    func channelStreams(from addon: InstalledAddon, channelID: String) async throws -> [StreamOption] {
        try await streams(from: addon, type: .tv, stremioID: channelID)
    }

    // MARK: - Streams

    /// Queries one addon for streams for the given content id.
    /// `stremioID` is the fully-formed id (e.g. "tt0903747" or "tt0903747:1:2").
    func streams(from addon: InstalledAddon,
                 type: ContentType,
                 stremioID: String) async throws -> [StreamOption] {
        guard addon.supports(resource: "stream") else { return [] }

        let typePath = type.stremioPath
        let url = addon.baseURL
            .appendingPathComponent("stream")
            .appendingPathComponent(typePath)
            .appendingPathComponent("\(stremioID).json")

        guard await reliability.shouldAllow(addon.id) else { return [] }
        let start = Date()
        do {
            let response: AddonStreamResponse = try await getJSON(url, addon: addon, wrap: AddonError.manifestFetchFailed)
            await reliability.recordSuccess(addon.id, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
            let raw = response.streams ?? []
            // Entries without a link or a valid torrent hash (YouTube ids, external
            // "configure" pages, error notices) can never play. Listing them let
            // auto-select and fail-over end on a misleading "no playable link".
            return raw.map { StreamRanker.normalize($0, addonName: addon.name) }
                .filter { $0.url != nil || ($0.infoHash.map(StreamResolver.isValidInfoHash) ?? false) }
        } catch {
            await reliability.recordFailure(addon.id)
            throw error
        }
    }

    // MARK: - Subtitles

    func subtitles(from addon: InstalledAddon,
                   type: ContentType,
                   stremioID: String) async throws -> [SubtitleTrack] {
        guard addon.supports(resource: "subtitles") else { return [] }

        let typePath = type.stremioPath
        let url = addon.baseURL
            .appendingPathComponent("subtitles")
            .appendingPathComponent(typePath)
            .appendingPathComponent("\(stremioID).json")

        guard await reliability.shouldAllow(addon.id) else { return [] }
        let start = Date()
        do {
            let response: AddonSubtitleResponse = try await getJSON(url, addon: addon, wrap: AddonError.manifestFetchFailed)
            await reliability.recordSuccess(addon.id, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
            let raw = response.subtitles ?? []
            return raw.compactMap { sub in
            guard let urlString = sub.url, let url = URL(string: urlString) else { return nil }
            let lang = sub.lang ?? "und"
            return SubtitleTrack(
                id: sub.id ?? UUID().uuidString,
                language: lang,
                languageDisplay: LanguageNames.display(for: lang),
                url: url,
                isEmbedded: false,
                source: addon.name
            )
            }
        } catch {
            await reliability.recordFailure(addon.id)
            throw error
        }
    }

    // MARK: - Fan-out helpers (query several addons at once)

    /// Soft per-addon deadline for fan-out queries: one slow addon shouldn't stall
    /// the merged results the picker is waiting on.
    private static let fanOutTimeout: Duration = .seconds(12)

    /// Runs an operation with a deadline; returns the fallback if time runs out.
    private static func withTimeout<T: Sendable>(_ limit: Duration,
                                                 fallback: T,
                                                 _ operation: @escaping @Sendable () async -> T) async -> T {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? fallback
        }
    }

    /// Queries all enabled stream-capable addons concurrently and merges results.
    func allStreams(from addons: [InstalledAddon],
                    type: ContentType,
                    stremioID: String) async -> [StreamOption] {
        let streamAddons = addons.filter { $0.isEnabled && $0.supports(resource: "stream") }
        guard !streamAddons.isEmpty else { return [] }

        let merged: [StreamOption] = await withTaskGroup(of: [StreamOption].self) { group in
            for addon in streamAddons {
                group.addTask {
                    await Self.withTimeout(Self.fanOutTimeout, fallback: []) {
                        (try? await self.streams(from: addon, type: type, stremioID: stremioID)) ?? []
                    }
                }
            }
            var out: [StreamOption] = []
            for await chunk in group { out.append(contentsOf: chunk) }
            return out
        }
        // Several addons often return the exact same torrent; collapse duplicates.
        return StreamRanker.dedupeByIdentity(merged)
    }

    /// Returns an async stream that yields each stream-capable addon's results as
    /// they arrive, so the consumer (on its own actor) can update the UI
    /// progressively without a cross-actor callback.
    nonisolated func streamsByAddon(from addons: [InstalledAddon],
                                    type: ContentType,
                                    stremioID: String) -> AsyncStream<[StreamOption]> {
        let streamAddons = addons.filter { $0.isEnabled && $0.supports(resource: "stream") }
        return AsyncStream { continuation in
            guard !streamAddons.isEmpty else { continuation.finish(); return }
            let task = Task {
                await withTaskGroup(of: [StreamOption].self) { group in
                    for addon in streamAddons {
                        group.addTask {
                            await Self.withTimeout(Self.fanOutTimeout, fallback: []) {
                                (try? await self.streams(from: addon, type: type, stremioID: stremioID)) ?? []
                            }
                        }
                    }
                    for await chunk in group where !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Rich progressive fan-out used by the picker to show per-add-on progress,
    /// result count, latency, failures, and circuit-breaker state.
    nonisolated func streamProgress(from addons: [InstalledAddon],
                                    type: ContentType,
                                    stremioID: String) -> AsyncStream<AddonStreamProgress> {
        let streamAddons = addons.filter { $0.isEnabled && $0.supports(resource: "stream") }
        return AsyncStream { continuation in
            guard !streamAddons.isEmpty else { continuation.finish(); return }
            for addon in streamAddons {
                continuation.yield(.init(addonID: addon.id, addonName: addon.name,
                                         phase: .started, streams: [], latencyMS: nil, message: nil))
            }
            let task = Task {
                await withTaskGroup(of: AddonStreamProgress.self) { group in
                    for addon in streamAddons {
                        group.addTask {
                            let allowed = await self.reliability.shouldAllow(addon.id)
                            guard allowed else {
                                return .init(addonID: addon.id, addonName: addon.name,
                                             phase: .circuitOpen, streams: [], latencyMS: nil,
                                             message: "Paused after repeated failures")
                            }
                            let start = Date()
                            do {
                                let streams = try await Self.withThrowingTimeout(Self.fanOutTimeout) {
                                    try await self.streams(from: addon, type: type, stremioID: stremioID)
                                }
                                return .init(addonID: addon.id, addonName: addon.name,
                                             phase: .succeeded, streams: streams,
                                             latencyMS: Int(Date().timeIntervalSince(start) * 1_000), message: nil)
                            } catch {
                                return .init(addonID: addon.id, addonName: addon.name,
                                             phase: .failed, streams: [],
                                             latencyMS: Int(Date().timeIntervalSince(start) * 1_000),
                                             message: error.localizedDescription)
                            }
                        }
                    }
                    for await progress in group { continuation.yield(progress) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func withThrowingTimeout<T: Sendable>(
        _ limit: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw CancellationError()
            }
            guard let first = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return first
        }
    }

    func allSubtitles(from addons: [InstalledAddon],
                      type: ContentType,
                      stremioID: String) async -> [SubtitleTrack] {
        let subAddons = addons.filter { $0.isEnabled && $0.supports(resource: "subtitles") }
        guard !subAddons.isEmpty else { return [] }

        return await withTaskGroup(of: [SubtitleTrack].self) { group in
            for addon in subAddons {
                group.addTask {
                    await Self.withTimeout(Self.fanOutTimeout, fallback: []) {
                        (try? await self.subtitles(from: addon, type: type, stremioID: stremioID)) ?? []
                    }
                }
            }
            var merged: [SubtitleTrack] = []
            for await chunk in group { merged.append(contentsOf: chunk) }
            return merged
        }
    }

    // MARK: - Networking

    private func requestData(_ request: URLRequest, protected: Bool,
                             installedAddon: InstalledAddon?) async throws -> (Data, URLResponse) {
        if !protected { return try await session.data(for: request) }
        guard request.url?.scheme?.lowercased() == "https" else { throw AddonCredentialError.requiresSetup }
        if let installedAddon, !(await AddonCredentialAudit.shared.permitsTransport(for: installedAddon)) {
            throw AddonCredentialError.requiresSetup
        }
        return try await protectedSession.data(for: request)
    }

    private func getJSON<T: Decodable>(_ url: URL, addon: InstalledAddon, wrap fetchError: AddonError,
                                       attempts: Int = 2) async throws -> T {
        // Build the request immutably so it can be safely captured by the retry
        // closure (a mutable var capture is an error in the Swift 6 language mode).
        let req: URLRequest = {
            var r = URLRequest(url: url)
            r.timeoutInterval = 25
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            return r
        }()

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await withRetry(maxAttempts: attempts) {
                try await self.requestData(req, protected: addon.requiresConfiguredURL, installedAddon: addon)
            }
        } catch let error as AddonCredentialError {
            throw error
        } catch {
            throw addon.requiresConfiguredURL ? fetchError : AddonError.network(error)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw fetchError
        }
        if addon.requiresConfiguredURL { await AddonCredentialAudit.shared.recordConfirmedUse(of: addon) }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw AddonError.decoding(error)
        }
    }
}

private extension CharacterSet {
    /// JavaScript encodeURIComponent's unreserved set, used for Stremio "extra" values.
    static let stremioExtraValueAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-_.!~*'()")
        return set
    }()
}
