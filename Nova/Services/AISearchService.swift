//
//  AISearchService.swift
//  Nova
//
//  Natural-language suggestions use the explicitly selected AI provider.
//  Subscription requests never fall back to the legacy API-backed service.
//
//  Expected Worker contract:
//    POST <workerURL>/titles
//    Body:    { "query": "<the user's natural language request>" }
//    Returns: { "titles": ["The Matrix", "Inception", ...] }   // plain title strings
//
//  Multi-collection requests add mode/count and receive an additive `collections`
//  field while retaining the flattened `titles` array for released clients.
//
//  The app then resolves those titles to real catalog items via TMDB, so nothing
//  provider keys stay outside the app. Requests include entered search text and
//  may include title context for features that the user explicitly invokes.
//

import Foundation

/// Explicit routing: subscription failures never fall through to the API-backed Worker.
enum AIProvider: String, CaseIterable, Identifiable {
    case chatGPT, worker, local
    static func selection(storedValue: String?, legacyEndpointConfigured: Bool,
                          chatGPTSignInSupported: Bool) -> AIProvider {
        if let storedValue { return AIProvider(rawValue: storedValue) ?? .local }
        if legacyEndpointConfigured { return .worker }
        return chatGPTSignInSupported ? .chatGPT : .local
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .chatGPT: return "ChatGPT Subscription"
        case .worker: return "Nova AI Service"
        case .local: return "Local Only"
        }
    }
}

enum AISearchError: LocalizedError, Equatable {
    case notConfigured
    case requestFailed
    case emptyResponse
    case disabled
    case subscriptionNotConnected
    case invalidResponse
    case workerAuthorization
    case familyAccessRequired
    case workerUnavailable
    case workerRateLimited

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Choose a valid Nova AI service in Settings ▸ AI Search."
        case .requestFailed: return "Couldn’t reach the selected AI service. Try again or check AI Search settings."
        case .emptyResponse: return "The AI didn't return any suggestions for that."
        case .disabled: return "AI is disabled. Choose an AI provider in Settings or turn off Safe Mode."
        case .subscriptionNotConnected: return "Connect your ChatGPT subscription in Settings ▸ AI Search."
        case .invalidResponse: return "The selected AI service returned an unexpected response."
        case .workerAuthorization: return "This custom service requires a valid token. Open Advanced service settings."
        case .familyAccessRequired: return "Enter the current family code in Settings › AI & Family to use Nova’s hosted AI."
        case .workerUnavailable: return "The selected AI service is unavailable or isn’t configured for requests."
        case .workerRateLimited: return "The AI service is busy. Wait a moment and try again."
        }
    }
}

@MainActor
final class AISearchService: ObservableObject {

    struct CollectionSuggestion: Identifiable {
        let id = UUID()
        let name: String
        let items: [CatalogItem]
    }

    static let workerURLKey = PrefKey.aiWorkerURL
    static let providerKey = "ai.provider.v1"
    private static let credentialAccount = "nova.ai.workerBinding.v2"
    private static let useHostedWorkerKey = "ai.hostedWorkerForSharedSetup.v1"

    /// A recipient explicitly chooses the hosted relay, without importing
    /// credentials or deleting a separately configured private Worker.
    static func useHostedWorkerForSharedSetup() {
        UserDefaults.standard.set(true, forKey: useHostedWorkerKey)
        provider = .worker
    }

    /// Never read iCloud or a restore file as authority to send prompts or credentials.
    static var workerURLString: String {
        get {
            if UserDefaults.standard.bool(forKey: useHostedWorkerKey) {
                return NovaWorkerConfiguration.defaultBaseURL
            }
            let stored = UserDefaults.standard.string(forKey: workerURLKey)
                ?? AppConfig.shared.aiWorkerURL
                ?? NovaWorkerConfiguration.defaultBaseURL
            return NovaWorkerConfiguration.credentialEndpoint(stored) ?? stored
        }
    }

    private static var savedWorkerCredential: NovaWorkerCredential? {
        guard let data = try? KeychainStore.shared.localData(for: credentialAccount) else { return nil }
        return try? JSONDecoder().decode(NovaWorkerCredential.self, from: data)
    }

    static var workerURL: URL? {
        guard let base = NovaWorkerConfiguration.baseURL(workerURLString),
              base.absoluteString == NovaWorkerConfiguration.defaultBaseURL ||
                savedWorkerCredential?.endpoint == base.absoluteString else { return nil }
        return base
    }

    static var provider: AIProvider {
        get {
            let localOverride = UserDefaults.standard.string(forKey: workerURLKey) ?? AppConfig.shared.aiWorkerURL
            let configured = localOverride.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            let selection = AIProvider.selection(storedValue: UserDefaults.standard.string(forKey: providerKey),
                                                 legacyEndpointConfigured: configured,
                                                 chatGPTSignInSupported: false)
            return selection == .chatGPT ? .local : selection
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: providerKey) }
    }

    static var sharedProvider: AIProvider? {
        UserDefaults.standard.string(forKey: NovaPortableAISettings.preferenceKey).flatMap(AIProvider.init(rawValue:))
    }

    static var hasSharedAISetup: Bool { sharedProvider != nil }

    static func saveWorkerConfiguration(address: String, token: String) -> Bool {
        guard let endpoint = NovaWorkerConfiguration.credentialEndpoint(address),
              let base = URL(string: endpoint) else { return false }
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let binding = NovaWorkerCredential(endpoint: endpoint, token: cleaned)
        guard cleaned.isEmpty || binding.token(for: base) != nil else { return false }
        do {
            let data = try JSONEncoder().encode(binding)
            try KeychainStore.shared.setLocalData(data, for: credentialAccount)
            UserDefaults.standard.set(endpoint, forKey: workerURLKey)
            UserDefaults.standard.removeObject(forKey: useHostedWorkerKey)
            return true
        } catch {
            return false
        }
    }

    static var tokenForCurrentWorker: String? {
        guard !UserDefaults.standard.bool(forKey: useHostedWorkerKey),
              let workerURL, let binding = savedWorkerCredential else { return nil }
        return binding.token(for: workerURL)
    }

    static var hasFamilyAccess: Bool {
        guard let base = URL(string: NovaWorkerConfiguration.defaultBaseURL) else { return false }
        return familyToken(for: base) != nil
    }

    private static func familyToken(for base: URL) -> String? {
        guard base.absoluteString == NovaWorkerConfiguration.defaultBaseURL,
              let data = try? KeychainStore.shared.localData(for: KeychainStore.familyAccessAccount),
              let grant = try? JSONDecoder().decode(NovaFamilyAccess.self, from: data) else { return nil }
        return grant.token(for: base)
    }

    static func unlockFamilyAccess(code: String) async throws {
        guard !SafeMode.isOn else { throw AISearchError.disabled }
        let request = try NovaFamilyAccess.unlockRequest(code: code)
        let (data, response) = try await NovaWorkerTransport.session.data(for: request)
        guard !SafeMode.isOn else { throw AISearchError.disabled }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw AISearchError.invalidResponse }
        let grant = try NovaFamilyAccess.readGrant(data: data, status: status)
        try KeychainStore.shared.setLocalData(JSONEncoder().encode(grant), for: KeychainStore.familyAccessAccount)
    }

    private static func authHeaders(for base: URL) throws -> [String: String] {
        let token: String?
        if base.absoluteString == NovaWorkerConfiguration.defaultBaseURL {
            guard let familyToken = familyToken(for: base) else { throw AISearchError.familyAccessRequired }
            token = familyToken
        } else {
            token = savedWorkerCredential?.token(for: base)
        }
        guard let token else { return [:] }
        return ["Authorization": "Bearer \(token)"]
    }

    static var isConfigured: Bool {
        guard !SafeMode.isOn else { return false }
        switch provider {
        case .chatGPT: return ChatGPTSession.shared.isConnected
        case .worker:
            guard let base = workerURL else { return false }
            return base.absoluteString != NovaWorkerConfiguration.defaultBaseURL || familyToken(for: base) != nil
        case .local: return false
        }
    }

    @Published private(set) var lastFallbackReason: String?

    /// Explicit checks use no viewing information and do not request generation.
    static func testConnection() async throws {
        guard !SafeMode.isOn else { throw AISearchError.disabled }
        switch provider {
        case .local:
            return
        case .chatGPT:
            try await ChatGPTSession.shared.checkAIConnection()
        case .worker:
            guard let base = workerURL else { throw AISearchError.notConfigured }
            // Snapshot the endpoint-bound credentials before either suspension.
            let headers = try authHeaders(for: base)
            let health = URLRequest(url: NovaWorkerConfiguration.healthEndpoint(base: base))
            let (healthData, healthResponse) = try await NovaWorkerTransport.session.data(for: health)
            guard let status = (healthResponse as? HTTPURLResponse)?.statusCode, status == 200,
                  let payload = try? JSONSerialization.jsonObject(with: healthData) as? [String: Any],
                  payload["ok"] as? Bool == true else { throw AISearchError.workerUnavailable }
            let isHosted = base.absoluteString == NovaWorkerConfiguration.defaultBaseURL
            var probe = URLRequest(url: NovaWorkerConfiguration.endpoint(base: base, path: NovaIdentifiers.WorkerPath.titles))
            probe.httpMethod = "POST"
            probe.setValue(isHosted ? "application/json" : "text/plain", forHTTPHeaderField: "Content-Type")
            probe.httpBody = isHosted ? Data("{}".utf8) : Data()
            for (key, value) in headers { probe.setValue(value, forHTTPHeaderField: key) }
            let (body, response) = try await NovaWorkerTransport.session.data(for: probe)
            guard let code = (response as? HTTPURLResponse)?.statusCode else { throw AISearchError.invalidResponse }
            if isHosted, code == 400,
               let detail = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               detail["error"] as? String == "Missing query" { return }
            if !isHosted, code == 415 { return }
            throw workerFailure(for: code, base: base)
        }
    }

    private static func workerFailure(for status: Int, base: URL) -> AISearchError {
        switch status {
        case 401, 403:
            return base.absoluteString == NovaWorkerConfiguration.defaultBaseURL ? .familyAccessRequired : .workerAuthorization
        case 429: return .workerRateLimited
        case 503: return .workerUnavailable
        default: return .requestFailed
        }
    }

    private let tmdb: TMDBClient

    init(tmdb: TMDBClient) {
        self.tmdb = tmdb
    }

    // MARK: - Worker fetch + TMDB resolution (shared plumbing)

    /// Sends a query to the Worker and returns raw title strings. The single place
    /// the Worker is called — search, shelf building, and library search all route
    /// through here.
    private func fetchTitles(_ query: String) async throws -> [String] {
        try await Self.rawTitles(for: query)
    }

    static func rawTitles(for query: String) async throws -> [String] {
        let decoded = try await request(query, mode: nil, count: nil)
        let titles = cleanTitles(decoded.titles)
        guard !titles.isEmpty else { throw AISearchError.emptyResponse }
        return titles
    }

    private static func cleanTitles(_ titles: [String]) -> [String] {
        var seen = Set<String>()
        return titles.prefix(160).compactMap { title in
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 300,
                  seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
    }

    private static func request(_ query: String, mode: String?, count: Int?) async throws -> AIWorkerResponse {
        guard !SafeMode.isOn else { throw AISearchError.disabled }
        switch provider {
        case .local:
            throw AISearchError.disabled
        case .chatGPT:
            guard ChatGPTSession.shared.isConnected else { throw AISearchError.subscriptionNotConnected }
            let instructions = mode == "collections"
                ? "Return only valid JSON with titles: [String] and collections: [{name: String, titles: [String]}]. Create \(count ?? 2) named movie/TV collections, at most 20 titles each. Titles must be real catalog titles."
                : "Return only valid JSON with titles: [String], containing at most 24 real movie or TV titles in the requested order. No markdown or commentary."
            let json = try await ChatGPTSession.shared.generatedJSON(prompt: query, instructions: instructions)
            guard let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(AIWorkerResponse.self, from: data) else {
                throw AISearchError.invalidResponse
            }
            return decoded
        case .worker:
            guard let base = workerURL else { throw AISearchError.notConfigured }
            let url = NovaWorkerConfiguration.endpoint(base: base, path: NovaIdentifiers.WorkerPath.titles)
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (key, value) in try authHeaders(for: base) { request.setValue(value, forHTTPHeaderField: key) }
            request.httpBody = try JSONEncoder().encode(AIWorkerRequest(query: query, mode: mode, count: count))
            let (data, response) = try await NovaWorkerTransport.session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw AISearchError.invalidResponse }
            guard (200..<300).contains(status) else { throw workerFailure(for: status, base: base) }
            guard let decoded = try? JSONDecoder().decode(AIWorkerResponse.self, from: data) else {
                throw AISearchError.invalidResponse
            }
            return decoded
        }
    }

    /// Resolves title strings to catalog items via TMDB — in parallel, preserving
    /// the Worker's order (it is often meaningful, e.g. watch order), deduplicated
    /// by catalog id. Failures are logged instead of silently swallowed.
    private func resolve(_ titles: [String], limit: Int) async -> [CatalogItem] {
        let wanted = Array(titles.prefix(limit))
        let resolved: [(Int, CatalogItem)] = await withTaskGroup(of: (Int, CatalogItem?).self) { group in
            for (idx, title) in wanted.enumerated() {
                group.addTask { [tmdb] in
                    do {
                        return (idx, try await tmdb.search(title).first)
                    } catch {
                        NovaLog.catalog.error("TMDB resolve failed for AI title: \(error.localizedDescription, privacy: .public)")
                        return (idx, nil)
                    }
                }
            }
            var out: [(Int, CatalogItem)] = []
            for await (idx, item) in group {
                if let item { out.append((idx, item)) }
            }
            return out
        }
        var results: [CatalogItem] = []
        var seen = Set<String>()
        for (_, item) in resolved.sorted(by: { $0.0 < $1.0 }) {
            if seen.insert(item.id).inserted { results.append(item) }
        }
        return results
    }

    /// Sends a natural-language query to the Worker, gets back title strings, and
    /// resolves them to catalog items via TMDB.
    func search(_ query: String) async throws -> [CatalogItem] {
        let titles = try await fetchTitles(query)
        return await resolve(titles, limit: 20)
    }

    /// Like `search`, but resolves up to `limit` titles — used by the shelf and
    /// playlist builders, which may want a specific count (e.g. a 5-movie lineup).
    func resolveTitles(for prompt: String, limit: Int = 20) async throws -> [CatalogItem] {
        let titles = try await fetchTitles(prompt)
        return await resolve(titles, limit: limit)
    }

    /// Builds one collection, keeping provider watch order and bounding catalog fan-out.
    func buildCollection(for text: String) async throws -> (name: String, items: [CatalogItem], suggestedCount: Int) {
        let request = NovaCollectionBuildRequest(query: text)
        let titles = try await fetchTitles(request.providerPrompt)
        let wanted = Array(titles.prefix(NovaCollectionBuildRequest.titleLimit))
        var ordered: [CatalogItem] = []
        var seen = Set<String>()
        for start in stride(from: 0, to: wanted.count, by: 6) {
            try Task.checkCancellation()
            let batch = Array(wanted[start..<min(start + 6, wanted.count)])
            let resolved = await withTaskGroup(of: (Int, CatalogItem?).self) { group in
                for (offset, title) in batch.enumerated() {
                    group.addTask { [tmdb] in
                        let (search, _) = NovaCollectionBuildRequest.titleAndYear(title)
                        let candidates: [CatalogItem]
                        switch request.kind {
                        case .movie: candidates = (try? await tmdb.searchMovies(search)) ?? []
                        case .series: candidates = (try? await tmdb.searchShows(search)) ?? []
                        default: candidates = (try? await tmdb.search(search)) ?? []
                        }
                        return (offset, request.match(title, in: candidates))
                    }
                }
                var matches: [(Int, CatalogItem)] = []
                for await (offset, item) in group { if let item { matches.append((offset, item)) } }
                return matches.sorted { $0.0 < $1.0 }.map(\.1)
            }
            ordered.append(contentsOf: resolved.filter { seen.insert($0.id).inserted })
        }
        return (request.name, ordered, titles.count)
    }

    /// Builds several named collection previews in one request. The Worker keeps
    /// the legacy flattened `titles` field, making the contract additive.
    func buildCollections(for prompt: String, count: Int) async throws -> [CollectionSuggestion] {
        let requested = min(max(count, 2), 8)
        let decoded = try await Self.request(prompt, mode: "collections", count: requested)
        guard let groups = decoded.collections, !groups.isEmpty else {
            throw AISearchError.emptyResponse
        }
        var suggestions: [CollectionSuggestion] = []
        for group in groups.prefix(requested) {
            let items = await resolve(Self.cleanTitles(group.titles), limit: 20)
            if !items.isEmpty {
                suggestions.append(CollectionSuggestion(name: String(group.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)), items: items))
            }
        }
        guard !suggestions.isEmpty else { throw AISearchError.emptyResponse }
        return suggestions
    }

    static func requestedCollectionCount(in prompt: String) -> Int {
        let pattern = #"(?i)\b(?:build|create|make)?\s*(\d{1,2})\s+collections?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)),
              let range = Range(match.range(at: 1), in: prompt),
              let count = Int(prompt[range]) else { return 1 }
        return min(max(count, 1), 8)
    }

    /// Natural-language search over the user's own library. Asks the Worker to turn the
    /// description into candidate titles, then fuzzy-matches them against library items
    /// by title. Falls back to a local keyword match if the Worker isn't configured, so
    /// vague library search still does something useful offline.
    func searchLibrary(_ query: String, in items: [MediaItem]) async -> [MediaItem] {
        lastFallbackReason = nil
        if Self.provider != .local && !SafeMode.isOn {
            do {
                let titles = try await fetchTitles(query)
                let matched = matchTitles(titles, against: items)
                if !matched.isEmpty { return matched }
                lastFallbackReason = "No AI suggestions matched your library. Showing local keyword results."
            } catch {
                lastFallbackReason = "\(error.localizedDescription) Showing local keyword results."
            }
        }
        // Fallback: local keyword match against title/series.
        return localKeywordMatch(query, in: items)
    }

    /// Matches AI-suggested title strings against library items (case-insensitive
    /// substring, either direction).
    private func matchTitles(_ titles: [String], against items: [MediaItem]) -> [MediaItem] {
        // Lowercase every haystack once up front instead of per title x item.
        let haystacks = items.map { ($0, ($0.seriesTitle ?? $0.title).lowercased()) }
        var out: [MediaItem] = []
        var seen = Set<UUID>()
        for title in titles {
            let needle = title.lowercased()
            for (item, hay) in haystacks {
                if (hay.contains(needle) || needle.contains(hay)), seen.insert(item.id).inserted {
                    out.append(item)
                }
            }
        }
        return out
    }

    /// A simple offline keyword match used when the Worker isn't available.
    private func localKeywordMatch(_ query: String, in items: [MediaItem]) -> [MediaItem] {
        let words = query.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 2 }
        guard !words.isEmpty else { return [] }
        return items.filter { item in
            let hay = (item.seriesTitle ?? item.title).lowercased()
            return words.contains { hay.contains($0) }
        }
    }

    // MARK: - AI capabilities

    /// The distinct things AI can do in the app. Each maps a user prompt to a
    /// specialized instruction so the same Worker returns purpose-built results.
    enum Capability: String, CaseIterable, Identifiable {
        case discover        = "Discover"
        case librarySearch   = "Library Search"
        case buildCollection = "Build Collection"
        case buildLineup     = "Movie Night"
        case similarTo       = "More Like This"
        case moodMatch       = "By Mood"
        case franchiseOrder  = "Watch Order"
        case hiddenGems      = "Hidden Gems"
        case familyFriendly  = "Family Picks"
        case quickWatch      = "Short on Time"
        case surpriseMe      = "Surprise Me"
        case fillGaps        = "Fill My Gaps"
        case buildShelf      = "Build a Shelf"
        case doubleFeature   = "Double Feature"
        case bingeQueue      = "Binge Queue"
        case decade          = "By Decade"
        case director        = "By Director or Cast"
        case criticPicks     = "Critically Acclaimed"
        case genreBlend      = "Genre Blend"
        case foreign         = "Foreign & World"
        case comfortWatch    = "Comfort Watch"
        case soundtrack      = "Great Soundtracks"
        case basedOnBooks    = "Based on Books"

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .discover:        return "sparkles"
            case .librarySearch:   return "magnifyingglass"
            case .buildCollection: return "rectangle.stack.badge.plus"
            case .buildLineup:     return "popcorn"
            case .similarTo:       return "square.on.square"
            case .moodMatch:       return "theatermasks"
            case .franchiseOrder:  return "list.number"
            case .hiddenGems:      return "diamond"
            case .familyFriendly:  return "figure.2.and.child.holdinghands"
            case .quickWatch:      return "timer"
            case .surpriseMe:      return "dice"
            case .fillGaps:        return "puzzlepiece.extension"
            case .buildShelf:      return "rectangle.grid.1x2"
            case .doubleFeature:   return "film.stack"
            case .bingeQueue:      return "rectangle.stack.badge.play"
            case .decade:          return "calendar"
            case .director:        return "person.crop.rectangle"
            case .criticPicks:     return "rosette"
            case .genreBlend:      return "wand.and.rays"
            case .foreign:         return "globe"
            case .comfortWatch:    return "cup.and.saucer"
            case .soundtrack:      return "music.note.list"
            case .basedOnBooks:    return "book"
            }
        }

        /// A short prompt hint shown in the field.
        var placeholder: String {
            switch self {
            case .discover:        return "e.g. dark sci-fi thrillers"
            case .librarySearch:   return "e.g. something funny but not stupid"
            case .buildCollection: return "e.g. best heist movies"
            case .buildLineup:     return "e.g. cozy Friday night, 3 films"
            case .similarTo:       return "e.g. more like Inception"
            case .moodMatch:       return "e.g. I feel nostalgic"
            case .franchiseOrder:  return "e.g. the MCU in story order"
            case .hiddenGems:      return "e.g. underrated 2010s sci-fi"
            case .familyFriendly:  return "e.g. fun for a 7 year old"
            case .quickWatch:      return "e.g. under 100 minutes tonight"
            case .surpriseMe:      return "anything — tap Go"
            case .fillGaps:        return "e.g. classics I should have seen"
            case .buildShelf:      return "e.g. neo-noir crime, save as a shelf"
            case .doubleFeature:   return "e.g. a horror double bill"
            case .bingeQueue:      return "e.g. bingeable sci-fi series"
            case .decade:          return "e.g. the best of the 90s"
            case .director:        return "e.g. Denis Villeneuve films"
            case .criticPicks:     return "e.g. award-winning dramas"
            case .genreBlend:      return "e.g. romantic comedies with sci-fi"
            case .foreign:         return "e.g. Korean thrillers"
            case .comfortWatch:    return "e.g. cozy rewatchable shows"
            case .soundtrack:      return "e.g. films with iconic scores"
            case .basedOnBooks:    return "e.g. great book-to-film adaptations"
            }
        }

        // MARK: Feature menu metadata

        /// Groups used to present the AI features as an organized, browsable menu.
        enum Category: String, CaseIterable, Identifiable {
            case build     = "Build & Organize"
            case discover  = "Discover Something New"
            case taste     = "By Taste & Mood"
            case practical = "Practical Picks"

            var id: String { rawValue }

            var systemImage: String {
                switch self {
                case .build:     return "rectangle.stack.badge.plus"
                case .discover:  return "sparkles"
                case .taste:     return "theatermasks"
                case .practical: return "checklist"
                }
            }
        }

        /// Which menu group this capability belongs to.
        var category: Category {
            switch self {
            case .buildShelf, .buildCollection, .buildLineup, .bingeQueue,
                 .doubleFeature, .franchiseOrder:
                return .build
            case .discover, .surpriseMe, .hiddenGems, .fillGaps, .foreign,
                 .criticPicks, .basedOnBooks, .soundtrack:
                return .discover
            case .similarTo, .moodMatch, .genreBlend, .decade, .director,
                 .comfortWatch:
                return .taste
            case .librarySearch, .familyFriendly, .quickWatch:
                return .practical
            }
        }

        /// One-line description shown on the feature's card in the AI menu.
        var blurb: String {
            switch self {
            case .discover:        return "Describe a vibe and get real titles."
            case .librarySearch:   return "Find things you own by fuzzy memory."
            case .buildCollection: return "Create a themed collection in one tap."
            case .buildLineup:     return "Plan a movie night that flows."
            case .similarTo:       return "More titles like one you love."
            case .moodMatch:       return "Tell it how you feel; it picks."
            case .franchiseOrder:  return "Any saga in the ideal watch order."
            case .hiddenGems:      return "Underrated titles worth your time."
            case .familyFriendly:  return "Safe picks for any age."
            case .quickWatch:      return "Great picks when time is short."
            case .surpriseMe:      return "Zero effort. Tap and go."
            case .fillGaps:        return "Essentials you have missed."
            case .buildShelf:      return "Generate a living shelf for Home."
            case .doubleFeature:   return "Two titles that pair perfectly."
            case .bingeQueue:      return "Series you will not want to stop."
            case .decade:          return "The best of any era."
            case .director:        return "Explore a filmmaker or star."
            case .criticPicks:     return "Award winners and acclaim."
            case .genreBlend:      return "Mash two genres together."
            case .foreign:         return "Standouts from world cinema."
            case .comfortWatch:    return "Cozy, easy, rewatchable."
            case .soundtrack:      return "Films with unforgettable music."
            case .basedOnBooks:    return "Great page-to-screen adaptations."
            }
        }

        /// Whether this capability searches the user's own library (versus the
        /// wider catalog).
        var searchesLibrary: Bool { self == .librarySearch }

        /// Whether the results can be saved as a Home shelf.
        var producesShelf: Bool { self == .buildShelf }

        /// Whether the results can be saved as a new collection.
        var producesCollection: Bool {
            switch self {
            case .buildCollection, .buildLineup, .similarTo, .moodMatch,
                 .franchiseOrder, .hiddenGems, .familyFriendly, .quickWatch,
                 .surpriseMe, .fillGaps, .buildShelf, .doubleFeature, .bingeQueue,
                 .decade, .director, .criticPicks, .genreBlend, .foreign,
                 .comfortWatch, .soundtrack, .basedOnBooks:
                return true
            case .discover, .librarySearch:
                return false
            }
        }

        /// Turns the user's words into a specialized instruction for the Worker.
        func instruction(for userText: String) -> String {
            let text = userText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch self {
            case .discover:
                return text
            case .librarySearch:
                return text
            case .buildCollection:
                return "Build a themed collection of movies and shows for: \(text). Return a cohesive set of titles."
            case .buildLineup:
                return "Plan a movie-night lineup for: \(text). Order the titles so they flow well back to back."
            case .similarTo:
                return "List titles that are similar in tone, theme, and style to: \(text)."
            case .moodMatch:
                return "Recommend titles that fit this mood or feeling: \(text)."
            case .franchiseOrder:
                return "List the titles for \(text) in the ideal watch order. Return them in order."
            case .hiddenGems:
                return "Suggest lesser-known, underrated, high-quality titles for: \(text)."
            case .familyFriendly:
                return "Suggest age-appropriate, family-friendly titles for: \(text)."
            case .quickWatch:
                return "Suggest shorter titles that fit a limited time for: \(text)."
            case .surpriseMe:
                let seed = text.isEmpty ? "a great, well-reviewed mix across genres" : text
                return "Surprise me with an eclectic, high-quality set of titles: \(seed)."
            case .fillGaps:
                return "Suggest well-regarded essential titles someone may have missed for: \(text)."
            case .buildShelf:
                return "Build a themed shelf of movies and shows for: \(text). Return a cohesive, well-rounded set."
            case .doubleFeature:
                return "Pick a double feature (two titles) that pair perfectly for: \(text). Return exactly two."
            case .bingeQueue:
                return "Build a binge queue of highly bingeable series for: \(text). Order them best first."
            case .decade:
                return "List the standout titles from the era or decade described: \(text)."
            case .director:
                return "List notable titles by the director, creator, or cast member described: \(text)."
            case .criticPicks:
                return "List critically acclaimed, award-recognized titles for: \(text)."
            case .genreBlend:
                return "List titles that blend the genres described: \(text)."
            case .foreign:
                return "List great non-English or world-cinema titles for: \(text)."
            case .comfortWatch:
                return "List cozy, easy, rewatchable comfort titles for: \(text)."
            case .soundtrack:
                return "List titles famous for their music or score for: \(text)."
            case .basedOnBooks:
                return "List well-regarded titles adapted from books for: \(text)."
            }
        }
    }

    /// Runs a capability: builds the specialized instruction and resolves catalog
    /// titles. Library-search capabilities are handled separately by the view.
    func run(_ capability: Capability, userText: String, limit: Int = 24) async throws -> [CatalogItem] {
        try await resolveTitles(for: capability.instruction(for: userText), limit: limit)
    }
}

private struct AIWorkerRequest: Codable {
    let query: String
    let mode: String?
    let count: Int?
}

private struct AIWorkerCollectionResponse: Codable {
    let name: String
    let titles: [String]
}

private struct AIWorkerResponse: Codable {
    let titles: [String]
    let collections: [AIWorkerCollectionResponse]?
}
