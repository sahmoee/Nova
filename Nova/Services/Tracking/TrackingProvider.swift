//
//  TrackingProvider.swift
//  Nova
//
//  A backend-agnostic abstraction over watch-tracking services (Trakt, SIMKL,
//  TMDB account, …). Each service is optional: the user may connect any number of
//  them. `TrackingHub` fans writes (scrobble/sync) out to every connected provider
//  and merges reads (watchlist/trending), so the rest of the app never depends on a
//  single service. Add a new tracker by conforming to `TrackingProvider` and adding
//  it to the hub in AppEnvironment.
//
//  `ConnectionStatus` and `ScrobbleAction` are defined in TraktClient.swift and
//  shared across all providers.
//

import CryptoKit
import Foundation
import UserNotifications

/// Stable identifier for each supported tracker.
enum TrackerID: String, CaseIterable, Codable, Sendable {
    case trakt
    case simkl
    case tmdb
    case nova
}

/// A watch-tracking backend. All members are async so actor-backed clients can
/// conform directly. Providers are optional and independent of one another.
protocol TrackingProvider: Sendable {
    nonisolated var trackerID: TrackerID { get }
    nonisolated var displayName: String { get }

    /// True when the service has the credentials it needs to attempt a connection.
    func configured() async -> Bool
    /// True when a usable access token is stored.
    func authenticated() async -> Bool
    /// A live, validated status (actually contacts the service).
    func validateConnection() async -> ConnectionStatus
    /// Clears stored tokens for this provider.
    func signOut() async
    /// Renews the access token if needed; returns whether one is usable afterward.
    @discardableResult func refreshIfNeeded() async -> Bool

    /// The user's watchlist / plan-to-watch as catalog items.
    func watchlist() async throws -> [CatalogItem]
    /// Trending shows for a discovery row (may be empty if unsupported).
    func trendingShows() async throws -> [CatalogItem]
    /// The user's watched/completed items (for import). Default: none.
    func watchedItems() async -> [CatalogItem]
    /// The user's rated items (item, 1...10) (for import). Default: none.
    func ratedItems() async -> [(CatalogItem, Int)]
    /// Best-effort pull to refresh local state; never throws.
    func syncNow() async

    /// Reports playback. Providers map this to their own model (Trakt scrobbles in
    /// real time; SIMKL sets a watching status on start and writes history on stop;
    /// TMDB has no watched state and ignores it). Returns whether anything was sent.
    @discardableResult
    func scrobble(action: ScrobbleAction,
                  contentID: ContentID,
                  episode: EpisodeRef?,
                  progress: Double) async -> Bool
}

extension TrackingProvider {
    // Sensible defaults so a provider can omit what it doesn't support.
    func trendingShows() async throws -> [CatalogItem] { [] }
    func syncNow() async { _ = await refreshIfNeeded() }
    func watchedItems() async -> [CatalogItem] { [] }
    func ratedItems() async -> [(CatalogItem, Int)] { [] }
}

/// Aggregates every configured tracker. Writes fan out to all connected providers;
/// reads merge and de-duplicate across them.
final class TrackingHub: Sendable {
    let providers: [any TrackingProvider]

    init(_ providers: [any TrackingProvider]) {
        self.providers = providers
    }

    /// Providers that currently have a usable token.
    func connectedProviders() async -> [any TrackingProvider] {
        var out: [any TrackingProvider] = []
        for p in providers where await p.authenticated() { out.append(p) }
        return out
    }

    /// True if at least one tracker is connected.
    func anyConnected() async -> Bool {
        for p in providers where await p.authenticated() { return true }
        return false
    }

    /// Merged watchlist across all connected trackers, de-duplicated by content key.
    func watchlist() async -> [CatalogItem] {
        var seen = Set<String>()
        var merged: [CatalogItem] = []
        for p in await connectedProviders() {
            guard let items = try? await p.watchlist() else { continue }
            for item in items where seen.insert(item.contentID.stableKey).inserted {
                merged.append(item)
            }
        }
        return merged
    }

    /// Merged trending shows across trackers that support it.
    func trendingShows() async -> [CatalogItem] {
        var seen = Set<String>()
        var merged: [CatalogItem] = []
        for p in providers {
            guard let items = try? await p.trendingShows(), !items.isEmpty else { continue }
            for item in items where seen.insert(item.contentID.stableKey).inserted {
                merged.append(item)
            }
        }
        return merged
    }

    /// Fan a scrobble out to every connected provider. Returns true if any accepted.
    @discardableResult
    func scrobble(action: ScrobbleAction,
                  contentID: ContentID,
                  episode: EpisodeRef?,
                  progress: Double,
                  duration: Double? = nil,
                  sessionID: String? = nil) async -> Bool {
        var any = false
        for provider in await connectedProviders() {
            let accepted: Bool
            if let nova = provider as? NovaTrackingProvider {
                accepted = await nova.scrobble(action: action, contentID: contentID,
                                               episode: episode, progress: progress,
                                               duration: duration, sessionID: sessionID)
            } else {
                accepted = await provider.scrobble(action: action, contentID: contentID,
                                                   episode: episode, progress: progress)
            }
            if accepted { any = true }
        }
        return any
    }

    /// Refresh + pull on every connected provider.
    func syncNow() async {
        for p in await connectedProviders() { await p.syncNow() }
    }

    /// Refresh tokens on every provider that has one (e.g. after a backup restore).
    func refreshAll() async {
        for p in providers { _ = await p.refreshIfNeeded() }
    }

    /// Look up a provider instance by id (for per-service settings screens).
    func provider(_ id: TrackerID) -> (any TrackingProvider)? {
        providers.first { $0.trackerID == id }
    }
}

// MARK: - Trakt conformance (Trakt stays optional, now one provider among several)

extension TraktClient: TrackingProvider {
    nonisolated var trackerID: TrackerID { .trakt }
    nonisolated var displayName: String { "Trakt" }
    func configured() async -> Bool { isConfigured }
    func authenticated() async -> Bool { isAuthenticated }
    // validateConnection, signOut, refreshIfNeeded, watchlist, trendingShows,
    // syncNow, and scrobble already match the protocol.
}

// MARK: - Nova Tracker (first-party; combines the best of Trakt + SIMKL)
// Talks to the dedicated Nova Tracker backend (Cloudflare Worker + D1). It conforms to
// TrackingProvider so it runs in the hub beside Trakt/SIMKL during migration, and adds
// status + rating methods beyond the shared protocol. On-device caching / delta sync is a
// follow-up; v1 writes through and reads the watchlist.
//
// Set the deployed base URL via NovaConfig.json (novaTrackerBaseUrl) or AppConfig. Until a
// real URL is set, the provider reports not-configured so it stays dormant in the hub.

enum NovaTrackerBackupPreview {
    static func summary(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = root["version"] as? Int, version == 2 || version == 3 else { return nil }
        if version == 3 && root["format"] as? String != "nova-tracker-backup" { return nil }
        let sections = ["items", "states", "ratings", "playback", "history", "lists", "listItems", "recommendationFeedback"]
        let required = version == 3 ? sections : ["items", "states", "ratings"]
        let allowed = Set(["version", "exportedAt"] + sections + (version == 3 ? ["format", "counts"] : []))
        guard Set(root.keys).isSubset(of: allowed),
              required.allSatisfy({ root[$0] is [[String: Any]] }),
              sections.allSatisfy({ root[$0] == nil || root[$0] is [[String: Any]] }) else { return nil }
        let counts = root["counts"] as? [String: Int]
        if version == 3 {
            guard let counts, Set(counts.keys) == Set(sections),
                  sections.allSatisfy({ key in
                      guard let rows = root[key] as? [[String: Any]], let count = counts[key] else { return false }
                      return count >= 0 && count == rows.count
                  }) else { return nil }
        }
        let items = (root["items"] as? [Any])?.count ?? 0
        let history = (root["history"] as? [Any])?.count ?? 0
        let lists = (root["lists"] as? [Any])?.count ?? 0
        return "Preview: \(items) titles, \(history) plays, \(lists) lists."
    }
}

enum NovaTrackerAccountScope {
    static func identifier(for token: String) -> String {
        "sha256-" + SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func legacyIdentifier(for token: String) -> String {
        Data(token.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    static func migrateCache(for token: String, defaults: UserDefaults) {
        let old = "novaTracker.cache.\(legacyIdentifier(for: token))"
        let new = "novaTracker.cache.\(identifier(for: token))"
        for field in ["status", "rating", "lastSync", "lastSuccess", "syncIssue"] {
            let oldKey = "\(old).\(field)"
            guard let value = defaults.object(forKey: oldKey) else { continue }
            let newKey = "\(new).\(field)"
            if defaults.object(forKey: newKey) == nil { defaults.set(value, forKey: newKey) }
            defaults.removeObject(forKey: oldKey)
        }
        let oldKey = "\(old).outbox"
        let newKey = "\(new).outbox"
        guard let oldData = defaults.data(forKey: oldKey) else { return }
        if let newData = defaults.data(forKey: newKey) {
            let decoder = JSONDecoder()
            if let legacy = try? decoder.decode([NovaPendingIntent].self, from: oldData),
               let current = try? decoder.decode([NovaPendingIntent].self, from: newData),
               let encoded = try? JSONEncoder().encode(legacy.filter({ old in !current.contains { $0.identity == old.identity } }) + current) {
                defaults.set(encoded, forKey: newKey)
            } else {
                // Keep an undecodable legacy outbox under the non-sensitive scope.
                defaults.set(oldData, forKey: "\(new).outboxLegacyRecovery")
            }
        } else {
            defaults.set(oldData, forKey: newKey)
        }
        defaults.removeObject(forKey: oldKey)
    }
}

struct LocalTrackerAnnotation: Codable {
    let reason: String
    let date: Date
    private static let key = "nova.tracker.privateAnnotations.v1"

    static func identity(accountScope: String, profileID: UUID, contentID: ContentID) -> String {
        "\(accountScope)|\(profileID.uuidString)|\(contentID.type.rawValue):\(contentID.stableKey)"
    }

    static func identity(token: String, profileID: UUID, contentID: ContentID) -> String {
        identity(accountScope: NovaTrackerAccountScope.identifier(for: token), profileID: profileID, contentID: contentID)
    }

    static func migrateLegacyScope(for token: String, defaults: UserDefaults = .standard) {
        let scope = NovaTrackerAccountScope.identifier(for: token)
        if let data = defaults.data(forKey: key),
           var annotations = try? JSONDecoder().decode([String: Self].self, from: data) {
            let legacy = NovaTrackerAccountScope.legacyIdentifier(for: token) + "|"
            let oldKeys = annotations.keys.filter { $0.hasPrefix(legacy) }
            if !oldKeys.isEmpty {
                for old in oldKeys {
                    let value = annotations.removeValue(forKey: old)
                    let new = scope + "|" + old.dropFirst(legacy.count)
                    if annotations[new] == nil { annotations[new] = value }
                }
                if let updated = try? JSONEncoder().encode(annotations) { defaults.set(updated, forKey: key) }
            }
        }
    }

    static func load(_ identity: String) -> Self? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: Self].self, from: data) else { return nil }
        return all[identity]
    }

    static func save(_ annotation: Self, for identity: String) {
        let data = UserDefaults.standard.data(forKey: key)
        var all = data.flatMap { try? JSONDecoder().decode([String: Self].self, from: $0) } ?? [:]
        all[identity] = annotation
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: key)
    }

    static func remove(_ identity: String) {
        let data = UserDefaults.standard.data(forKey: key)
        var all = data.flatMap { try? JSONDecoder().decode([String: Self].self, from: $0) } ?? [:]
        all[identity] = nil
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: key)
    }
}

private struct NovaAccountResponse: Codable { let accountId: String; let token: String }
private struct NovaStatusListResponse: Codable { let items: [NovaStatusItem] }
private struct NovaStatusItem: Codable {
    let tmdb: Int?; let imdb: String?; let title: String?; let year: Int?; let media_type: String?
}

/// A durable absolute intent. It deliberately contains no account identifier or
/// title/note text: the enclosing UserDefaults key is token-account scoped, and
/// the server already has the title record. Keeping the desired final value lets
/// offline changes coalesce safely (including rating/status clears).
private struct NovaPendingIntent: Codable, Equatable {
    enum Kind: String, Codable { case status, rating }
    let kind: Kind
    let key: String
    let mediaType: String
    let status: String?
    let rating: Int?
    let season: Int?
    let episode: Int?
    /// Missing only for pre-upgrade queued edits. Never generated while decoding.
    let revision: String?

    var identity: String { "\(kind.rawValue)|\(key)|\(season ?? -1)|\(episode ?? -1)" }

    init(kind: Kind, key: String, mediaType: String, status: String?, rating: Int?,
         season: Int?, episode: Int?, revision: String? = UUID().uuidString) {
        self.kind = kind; self.key = key; self.mediaType = mediaType
        self.status = status; self.rating = rating; self.season = season
        self.episode = episode; self.revision = revision
    }
}

actor NovaTrackingProvider {
    static let placeholderBaseURL = "https://REPLACE-WITH-DEPLOYED-URL"

    private let session: URLSession
    private let decoder = JSONDecoder()
    private let config = AppConfig.shared
    private let defaults: UserDefaults
    static let cloudIdentityKey = "novaTracker.cloudIdentity.v1"
    private var accountRevision = 0
    private var syncTask: Task<Void, Never>?
    private var syncPending = false
    private var accountRegistration: (revision: Int, task: Task<Bool, Never>)?
    private var resolvedAccountScope: (token: String, identifier: String)?
    private var sendingIntents = Set<String>()

    init(session: URLSession = AppNetworking.shared, defaults: UserDefaults = .standard) {
        self.session = session
        self.defaults = defaults
    }

    private var baseURLString: String { config.novaTrackerBaseURL ?? Self.placeholderBaseURL }
    private var base: URL? { URL(string: baseURLString) }
    private var token: String? { config.value(for: .novaTrackerToken) }

    var isConfigured: Bool { !baseURLString.isEmpty && baseURLString != Self.placeholderBaseURL }
    var isAuthenticated: Bool { token?.isEmpty == false }

    // MARK: - Account (zero-config: auto-register on first use)

    @discardableResult
    private func ensureAccount() async -> Bool {
        guard isConfigured else { return false }
        // Every installation gets a functional account immediately. Once the user's
        // iCloud KVS identity arrives, link/merge it in place so iPhone, iPad, and
        // Apple TV converge without requiring a CloudKit capability or build flag.
        if !isAuthenticated, !(await registerAnonymous()) { return false }
        return await linkCloudIdentityIfNeeded() && isAuthenticated
    }

    private func linkCloudIdentityIfNeeded() async -> Bool {
        guard let base, let token else { return false }
        let linkedKey = "novaTracker.linkedCloudIdentity.v1"
        let linkedIdentity = defaults.string(forKey: linkedKey)
        let revision = accountRevision
        let sourceScope = accountScope
        let external = await MainActor.run { () -> String? in
            let key = Self.cloudIdentityKey
            CloudSync.shared.pull()
            if let existing = CloudSync.shared.string(forKey: key), !existing.isEmpty {
                return existing
            }
            guard linkedIdentity == nil else { return nil }
            // 256 bits of opaque entropy. It identifies only this iCloud KVS account;
            // it contains no email, Apple ID, device name, or other personal detail.
            let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            CloudSync.shared.setString(generated, forKey: key)
            CloudSync.shared.flush()
            return generated
        }
        guard let external, self.token == token, accountRevision == revision else { return false }
        if let linkedIdentity { return linkedIdentity == external }
        var req = URLRequest(url: base.appendingPathComponent("v1/account/link"))
        req.httpMethod = "POST"; req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["provider": "icloud-kvs-v1", "externalId": external])
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let acct = try? decoder.decode(NovaAccountResponse.self, from: data) else { return true }
        guard self.token == token, accountRevision == revision else { return false }
        config.set(acct.token, for: .novaTrackerToken)
        accountRevision += 1
        migratePendingIntents(from: sourceScope)
        defaults.set(external, forKey: linkedKey)
        return true
    }

    private func registerAnonymous() async -> Bool {
        guard !isAuthenticated else { return true }
        if let pending = accountRegistration { return await pending.task.value }
        let revision = accountRevision
        let task = Task { await performRegistration(revision: revision) }
        accountRegistration = (revision, task)
        return await task.value
    }

    private func performRegistration(revision: Int) async -> Bool {
        defer {
            if accountRegistration?.revision == revision { accountRegistration = nil }
        }
        guard accountRevision == revision, let url = base?.appendingPathComponent("v1/account") else { return false }
        var req = URLRequest(url: url); req.httpMethod = "POST"; req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let acct = try? decoder.decode(NovaAccountResponse.self, from: data) else { return false }
        guard !Task.isCancelled, accountRevision == revision, !isAuthenticated, !acct.token.isEmpty else { return false }
        config.set(acct.token, for: .novaTrackerToken)
        accountRevision += 1
        return true
    }

    // MARK: - Offline cache + delta sync

    /// A digest keeps an account's cached state and pending intents isolated
    /// without storing credentials in preference keys.
    private var accountScope: String {
        guard let token, !token.isEmpty else { return "unbound" }
        if let resolvedAccountScope, resolvedAccountScope.token == token { return resolvedAccountScope.identifier }
        let identifier = NovaTrackerAccountScope.identifier(for: token)
        NovaTrackerAccountScope.migrateCache(for: token, defaults: defaults)
        resolvedAccountScope = (token, identifier)
        return identifier
    }
    private var cacheKeyPrefix: String { "novaTracker.cache.\(accountScope)" }

    func syncHealth() -> NovaTrackerSyncHealth {
        let value = defaults.double(forKey: "\(cacheKeyPrefix).lastSuccess")
        return NovaTrackerSyncHealth(lastSuccess: value > 0 ? Date(timeIntervalSince1970: value) : nil,
                                     pending: pendingIntents().count,
                                     issue: defaults.string(forKey: "\(cacheKeyPrefix).syncIssue"))
    }

    private func recordSyncIssue(_ issue: String?) {
        if let issue { defaults.set(issue, forKey: "\(cacheKeyPrefix).syncIssue") }
        else { defaults.removeObject(forKey: "\(cacheKeyPrefix).syncIssue") }
    }
    private func contentCacheKey(_ c: ContentID) -> String? {
        let type = c.type == .series ? "show" : "movie"
        if let t = c.tmdb { return "tmdb:\(type):\(t)" }
        if let i = c.imdb { return "imdb:\(type):\(i)" }
        return nil
    }

    private func typedKey(_ key: String, mediaType: String?) -> String? {
        guard let mediaType, mediaType == "movie" || mediaType == "show" else { return nil }
        let parts = key.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count >= 2, parts[0] == "tmdb" || parts[0] == "imdb" else { return nil }
        return parts.count == 3 ? key : "\(parts[0]):\(mediaType):\(parts[1])"
    }
    private func cachedStatuses() -> [String: String] {
        defaults.dictionary(forKey: "\(cacheKeyPrefix).status") as? [String: String] ?? [:]
    }
    private func cachedRatings() -> [String: Int] {
        defaults.dictionary(forKey: "\(cacheKeyPrefix).rating") as? [String: Int] ?? [:]
    }
    private func writeCachedStatus(_ key: String?, _ status: String?) {
        guard let key else { return }
        var d = cachedStatuses(); if let status, status != "none" { d[key] = status } else { d[key] = nil }
        defaults.set(d, forKey: "\(cacheKeyPrefix).status")
    }
    private func writeCachedRating(_ key: String?, _ rating: Int?) {
        guard let key else { return }
        var d = cachedRatings(); if let rating, rating > 0 { d[key] = rating } else { d[key] = nil }
        defaults.set(d, forKey: "\(cacheKeyPrefix).rating")
    }

    private func pendingIntents() -> [NovaPendingIntent] {
        guard let data = defaults.data(forKey: "\(cacheKeyPrefix).outbox") else { return [] }
        return ((try? JSONDecoder().decode([NovaPendingIntent].self, from: data)) ?? []).map { old in
            guard let key = typedKey(old.key, mediaType: old.mediaType), key != old.key else { return old }
            return NovaPendingIntent(kind: old.kind, key: key, mediaType: old.mediaType,
                                     status: old.status, rating: old.rating, season: old.season, episode: old.episode,
                                     revision: old.revision)
        }
    }

    private func storePending(_ intents: [NovaPendingIntent]) {
        defaults.set(try? JSONEncoder().encode(intents), forKey: "\(cacheKeyPrefix).outbox")
    }

    /// Persist before mutating the visible cache. A later absolute action replaces
    /// the previous one for exactly the same account/title/episode tuple.
    private func enqueue(_ intent: NovaPendingIntent) {
        var intents = pendingIntents()
        intents.removeAll { $0.identity == intent.identity }
        intents.append(intent)
        storePending(intents)
    }

    private func acknowledge(_ intent: NovaPendingIntent) {
        // Equal values can be separate user edits (A → B → A).
        storePending(pendingIntents().filter {
            !($0.identity == intent.identity && $0.revision == intent.revision)
        })
    }

    private func hasPending(kind: NovaPendingIntent.Kind, key: String) -> Bool {
        pendingIntents().contains { $0.kind == kind && $0.key == key && $0.season == nil && $0.episode == nil }
    }

    private func payload(for intent: NovaPendingIntent) -> [String: Any]? {
        let pieces = intent.key.split(separator: ":", maxSplits: 2).map(String.init)
        guard pieces.count >= 2 else { return nil }
        let value = pieces.last ?? ""
        let ids: [String: Any] = pieces[0] == "tmdb" ? ["tmdb": Int(value) as Any] : ["imdb": value]
        if pieces[0] == "tmdb", Int(value) == nil { return nil }
        var body: [String: Any] = ["ids": ids, "type": intent.mediaType]
        switch intent.kind {
        case .status: body["status"] = intent.status
        case .rating:
            body["rating"] = intent.rating
            if let season = intent.season { body["season"] = season }
            if let episode = intent.episode { body["number"] = episode }
        }
        return body
    }

    /// Only one request for an account/item may be in flight. A newer edit made
    /// during a request stays queued and is sent after the prior response. The
    /// bounded pass stops on the first failure; later sync can retry the outbox.
    private func sendPending(identity: String, sendingToken: String, revision: Int,
                             firstBody: [String: Any]? = nil,
                             firstIntentRevision: String? = nil) async -> Bool {
        let lockKey = "\(accountScope)|\(identity)"
        guard sendingIntents.insert(lockKey).inserted else { return false }
        defer { sendingIntents.remove(lockKey) }
        var firstAccepted = false
        for attempt in 0..<16 {
            guard token == sendingToken, accountRevision == revision else { return false }
            guard let intent = pendingIntents().first(where: { $0.identity == identity }) else { return firstAccepted }
            let body = (intent.revision == firstIntentRevision ? firstBody : nil) ?? payload(for: intent)
            guard let body else { return false }
            let path = intent.kind == .status ? "v1/status" : "v1/rating"
            let accepted = await post(path, body: body)
            guard token == sendingToken, accountRevision == revision else { return false }
            guard accepted else { return false }
            if attempt == 0 { firstAccepted = true }
            acknowledge(intent)
        }
        return firstAccepted
    }

    private func flushOutbox() async {
        guard let sendingToken = token else { return }
        let revision = accountRevision
        for intent in pendingIntents() {
            guard token == sendingToken, accountRevision == revision else { return }
            _ = await sendPending(identity: intent.identity, sendingToken: sendingToken, revision: revision)
        }
    }

    /// Linking is the sole account transition that the provider performs. The
    /// Worker has confirmed the merge before we move only unsent intents to the
    /// target scope; cache/cursor values stay isolated and are freshly pulled.
    private func migratePendingIntents(from sourceScope: String) {
        guard sourceScope != accountScope,
              let data = defaults.data(forKey: "novaTracker.cache.\(sourceScope).outbox"),
              let source = try? JSONDecoder().decode([NovaPendingIntent].self, from: data) else { return }
        var target = pendingIntents()
        for intent in source {
            target.removeAll { $0.identity == intent.identity }
            target.append(intent)
        }
        storePending(target)
        defaults.removeObject(forKey: "novaTracker.cache.\(sourceScope).outbox")
    }

    /// Pull everything changed since the last sync into the local cache. Best-effort.
    func sync() async {
        syncPending = true
        if let syncTask {
            await syncTask.value
            return
        }
        let task = Task {
            while syncPending {
                syncPending = false
                await pullChanges()
            }
            syncTask = nil
        }
        syncTask = task
        await task.value
    }

    private func pullChanges() async {
        let startingRevision = accountRevision
        let startingToken = token
        guard await ensureAccount(), let base else {
            if accountRevision == startingRevision, token == startingToken {
                recordSyncIssue("Sign in required or Tracker unavailable")
            }
            return
        }
        guard let sendingToken = token else { return }
        let revision = accountRevision
        await flushOutbox()
        guard token == sendingToken, accountRevision == revision else { return }
        let since = defaults.double(forKey: "\(cacheKeyPrefix).lastSync")
        var statusCursor: String?, ratingCursor: String?, snapshot: Double?, serverNow: Double?
        var statusesDone = false, ratingsDone = false
        // Each request is bounded by the provider. A generous guard protects the
        // app against a broken server cursor without treating partial data as done.
        for _ in 0..<10_000 where !(statusesDone && ratingsDone) {
            var items = [URLQueryItem(name: "v", value: "2"), URLQueryItem(name: "since", value: String(Int(since))), URLQueryItem(name: "limit", value: "500")]
            if let snapshot { items.append(.init(name: "until", value: String(Int(snapshot)))) }
            let streams = [statusesDone ? nil : "statuses", ratingsDone ? nil : "ratings"].compactMap { $0 }.joined(separator: ",")
            items.append(.init(name: "streams", value: streams))
            if let statusCursor { items.append(.init(name: "statusesCursor", value: statusCursor)) }
            if let ratingCursor { items.append(.init(name: "ratingsCursor", value: ratingCursor)) }
            var comps = URLComponents(url: base.appendingPathComponent("v1/sync/pull"), resolvingAgainstBaseURL: false)
            comps?.queryItems = items
            guard let url = comps?.url else { recordSyncIssue("Invalid sync request"); return }
            var req = URLRequest(url: url); req.timeoutInterval = 25
            req.setValue("Bearer \(sendingToken)", forHTTPHeaderField: "Authorization")
            let data: Data; let resp: URLResponse
            do { (data, resp) = try await session.data(for: req) }
            catch {
                guard token == sendingToken, accountRevision == revision else { return }
                recordSyncIssue("Offline or connection interrupted"); return
            }
            guard token == sendingToken, accountRevision == revision else { return }
            guard let http = resp as? HTTPURLResponse else { recordSyncIssue("Invalid Tracker response"); return }
            guard (200...299).contains(http.statusCode) else {
                recordSyncIssue(http.statusCode == 401 ? "Tracker sign in required" : "Tracker server error (\(http.statusCode))")
                return
            }
            guard let pull = try? decoder.decode(NovaPullResponse.self, from: data),
                  let responseSnapshot = pull.snapshot else { recordSyncIssue("Invalid Tracker sync data"); return }
            if let snapshot, snapshot != responseSnapshot { recordSyncIssue("Tracker snapshot changed"); return }
            snapshot = responseSnapshot
            if let responseNow = pull.now { serverNow = min(serverNow ?? responseNow, responseNow) }
            for row in pull.statuses ?? [] {
                guard let key = row.key.flatMap({ typedKey($0, mediaType: row.mediaType) }),
                      !hasPending(kind: .status, key: key) else { continue }
                writeCachedStatus(key, row.status)
            }
            for row in pull.ratings ?? [] {
                guard let key = row.key.flatMap({ typedKey($0, mediaType: row.mediaType) }),
                      !hasPending(kind: .rating, key: key) else { continue }
                writeCachedRating(key, row.rating)
            }
            statusCursor = pull.statusesNext; ratingCursor = pull.ratingsNext
            statusesDone = statusCursor == nil; ratingsDone = ratingCursor == nil
        }
        guard statusesDone, ratingsDone, let snapshot, let serverNow else {
            recordSyncIssue("Tracker sync incomplete; retry to continue")
            return
        }
        // Future-dated restored rows may be read now, but the checkpoint must
        // not jump ahead of normal writes made after this pull.
        defaults.set(max(0, min(snapshot, serverNow) - 1), forKey: "\(cacheKeyPrefix).lastSync")
        defaults.set(Date().timeIntervalSince1970, forKey: "\(cacheKeyPrefix).lastSuccess")
        recordSyncIssue(pendingIntents().isEmpty ? nil : "Pending changes will retry")
    }

    func signOut() {
        accountRevision += 1
        accountRegistration?.task.cancel()
        accountRegistration = nil
        resolvedAccountScope = nil
        config.set(nil, for: .novaTrackerToken)
    }

    @discardableResult
    func refreshIfNeeded() async -> Bool { await ensureAccount() }

    func validateConnection() async -> ConnectionStatus {
        guard isConfigured else { return .notConfigured }
        guard await ensureAccount() else { return .error("Couldn't reach Nova Tracker.") }
        guard let (_, http) = try? await get("v1/settings") else { return .error("Couldn't reach Nova Tracker.") }
        if http.statusCode == 401 { return .expired }
        return (200...299).contains(http.statusCode) ? .connected(name: "Nova") : .error("HTTP \(http.statusCode)")
    }

    // MARK: - Reads

    func watchlist() async throws -> [CatalogItem] {
        guard await ensureAccount() else { throw TraktError.notAuthenticated }
        guard let (data, http) = try? await get("v1/status/plantowatch"),
              (200...299).contains(http.statusCode) else { return [] }
        let list = try? decoder.decode(NovaStatusListResponse.self, from: data)
        return (list?.items ?? []).compactMap { item in
            guard let title = item.title else { return nil }
            let type: ContentType = (item.media_type == "movie") ? .movie : .series
            return CatalogItem(contentID: ContentID(imdb: item.imdb, tmdb: item.tmdb, trakt: nil, type: type),
                               title: title, year: item.year)
        }
    }

    func trendingShows() async throws -> [CatalogItem] { [] }
    func syncNow() async { await sync() }

    // MARK: - Writes: scrobble (Trakt-style real-time)

    @discardableResult
    func scrobble(action: ScrobbleAction, contentID: ContentID,
                  episode: EpisodeRef?, progress: Double) async -> Bool {
        await scrobble(action: action, contentID: contentID, episode: episode,
                       progress: progress, duration: nil, sessionID: nil)
    }

    func scrobble(action: ScrobbleAction, contentID: ContentID, episode: EpisodeRef?,
                  progress: Double, duration: Double?, sessionID: String?) async -> Bool {
        guard await ensureAccount() else { return false }
        var body: [String: Any] = ["ids": ids(contentID), "type": mediaType(contentID), "progress": progress]
        if let episode { body["season"] = episode.season; body["number"] = episode.number }
        if let duration, duration.isFinite, duration > 0 { body["duration"] = duration }
        if let sessionID { body["sessionId"] = sessionID }
        return await post("v1/scrobble/\(action.rawValue)", body: body)
    }

    // MARK: - Writes: status (SIMKL-style lists) + ratings

    /// status: plantowatch | watching | completed | hold | dropped
    @discardableResult
    func setStatus(_ status: String, for item: CatalogItem) async -> Bool {
        guard await ensureAccount() else { return false }
        guard let sendingToken = token else { return false }
        let revision = accountRevision
        guard let key = contentCacheKey(item.contentID) else { return false }
        let intent = NovaPendingIntent(kind: .status, key: key, mediaType: mediaType(item.contentID), status: status, rating: nil, season: nil, episode: nil)
        enqueue(intent)
        writeCachedStatus(key, status)
        let body: [String: Any] = [
            "ids": ids(item.contentID), "type": mediaType(item.contentID),
            "status": status, "title": item.title, "year": item.year as Any
        ]
        return await sendPending(identity: intent.identity, sendingToken: sendingToken, revision: revision,
                                 firstBody: body, firstIntentRevision: intent.revision)
    }

    /// rating 1...10 (0 clears). Optional season/number for per-episode ratings.
    @discardableResult
    func rate(_ rating: Int, contentID: ContentID, season: Int? = nil, number: Int? = nil) async -> Bool {
        guard await ensureAccount() else { return false }
        guard let sendingToken = token else { return false }
        let revision = accountRevision
        guard let key = contentCacheKey(contentID), (0...10).contains(rating) else { return false }
        let intent = NovaPendingIntent(kind: .rating, key: key, mediaType: mediaType(contentID), status: nil, rating: rating, season: season, episode: number)
        enqueue(intent)
        if season == nil, number == nil { writeCachedRating(key, rating) }
        var body: [String: Any] = ["ids": ids(contentID), "type": mediaType(contentID), "rating": rating]
        if let season { body["season"] = season }; if let number { body["number"] = number }
        return await sendPending(identity: intent.identity, sendingToken: sendingToken, revision: revision,
                                 firstBody: body, firstIntentRevision: intent.revision)
    }

    // MARK: - Helpers

    private func ids(_ c: ContentID) -> [String: Any] {
        var d: [String: Any] = [:]
        if let imdb = c.imdb { d["imdb"] = imdb }
        if let tmdb = c.tmdb { d["tmdb"] = tmdb }
        return d
    }
    private func mediaType(_ c: ContentID) -> String { c.type == .movie ? "movie" : "show" }

    private func authHeaders() -> [String: String] {
        var h = ["Content-Type": "application/json"]
        if let token { h["Authorization"] = "Bearer \(token)" }
        return h
    }

    private func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
        guard let url = base?.appendingPathComponent(path) else { throw TraktError.http(-1) }
        let requestToken = token
        let revision = accountRevision
        var req = URLRequest(url: url); req.timeoutInterval = 20
        for (k, v) in authHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard token == requestToken, accountRevision == revision else { throw TraktError.notAuthenticated }
        guard let http = resp as? HTTPURLResponse else { throw TraktError.http(-1) }
        return (data, http)
    }

    @discardableResult
    private func post(_ path: String, body: [String: Any]) async -> Bool {
        guard let url = base?.appendingPathComponent(path),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        let requestToken = token
        let revision = accountRevision
        var req = URLRequest(url: url); req.httpMethod = "POST"; req.httpBody = data; req.timeoutInterval = 20
        for (k, v) in authHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        guard token == requestToken, accountRevision == revision else { return false }
        return (200...299).contains(http.statusCode)
    }
}

/// Aggregate tracking state for one title, for the detail screen.
struct NovaItemState: Sendable {
    var status: String?
    var rating: Int?
    var watched: Bool
    var position: Double?
    var duration: Double?
}
private struct NovaPullRow: Codable {
    let key: String?; let status: String?; let rating: Int?; let mediaType: String?
    enum CodingKeys: String, CodingKey { case key, status, rating; case mediaType = "media_type" }
}
private struct NovaPullResponse: Codable {
    let now: Double?
    let snapshot: Double?
    let complete: Bool?
    let statusesNext: String?
    let ratingsNext: String?
    let statuses: [NovaPullRow]?
    let ratings: [NovaPullRow]?
}
struct NovaItemResponse: Decodable {
    let status: String?
    let rating: Int?
    let watched: Bool?
    let position: Double?
    let duration: Double?

    enum CodingKeys: String, CodingKey { case status, rating, watched, position, duration }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        rating = try values.decodeIfPresent(Int.self, forKey: .rating)
        position = try values.decodeIfPresent(Double.self, forKey: .position)
        duration = try values.decodeIfPresent(Double.self, forKey: .duration)
        if let boolean = try? values.decode(Bool.self, forKey: .watched) {
            watched = boolean
        } else if let numeric = try? values.decode(Int.self, forKey: .watched), numeric == 0 || numeric == 1 {
            watched = numeric == 1
        } else if !values.contains(.watched) {
            watched = nil
        } else if try values.decodeNil(forKey: .watched) {
            watched = nil
        } else {
            throw DecodingError.dataCorruptedError(forKey: .watched, in: values, debugDescription: "Expected a Boolean or 0/1")
        }
    }
}

struct NovaTrackerSyncHealth: Sendable {
    let lastSuccess: Date?
    let pending: Int
    let issue: String?
}

struct NovaTrackerStats: Codable, Sendable {
    let watchlist: Int
    let completed: Int
    let rated: Int
    let averageRating: Double
    let watching: Int
    let collected: Int?
    let favorites: Int?
    let plays: Int?
    let minutesWatched: Int?
}

struct NovaTrackerHistoryItem: Codable, Identifiable, Sendable {
    let id: String; let season: Int; let episode: Int; let watchedAt: Double
    let duration: Double?; let tmdb: Int?; let imdb: String?; let title: String?
    let year: Int?; let mediaType: String?
    enum CodingKeys: String, CodingKey { case id, season, episode, duration, tmdb, imdb, title, year; case watchedAt = "watched_at"; case mediaType = "media_type" }
}

struct NovaTrackerPlaybackItem: Codable, Identifiable, Sendable {
    var id: String { "\(tmdb ?? 0)-\(imdb ?? "")-\(season)-\(episode)" }
    let season: Int; let episode: Int; let position: Double; let duration: Double?
    let updatedAt: Double; let tmdb: Int?; let imdb: String?; let title: String?
    let year: Int?; let mediaType: String?
    enum CodingKeys: String, CodingKey { case season, episode, position, duration, tmdb, imdb, title, year; case updatedAt = "updated_at"; case mediaType = "media_type" }
}

struct NovaTrackerActivity: Codable, Identifiable, Sendable {
    var id: String { "\(createdAt)-\(kind)-\(title ?? "title")" }
    let kind: String
    let detail: String?
    let createdAt: Double
    let title: String?
    let year: Int?
    let mediaType: String?

    enum CodingKeys: String, CodingKey {
        case kind, detail, title, year
        case createdAt = "created_at"
        case mediaType = "media_type"
    }
}

struct NovaTrackerList: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let itemCount: Int
}

/// A provider-neutral row decoded from an offline tracking archive. Trakt IDs are
/// intentionally not retained: Nova Tracker stores portable IMDb/TMDB identifiers.
struct NovaTrackerArchiveItem: Sendable, Hashable {
    let title: String
    let year: Int?
    let type: ContentType
    let imdb: String?
    let tmdb: Int?
    var status: String?
    var rating: Int?
    var collected: Bool = false

    var catalogItem: CatalogItem {
        CatalogItem(contentID: ContentID(imdb: imdb, tmdb: tmdb, trakt: nil, type: type),
                    title: title, year: year)
    }
}

struct NovaTrackerArchiveImportResult: Sendable {
    let imported: Int
    let failed: Int
}

enum NovaTrackerRestoreResult: Sendable {
    case applied
    case rejected
    /// The transport ended before an HTTP response. The server operation is
    /// atomic and retry-safe, but the UI must not assert that nothing happened.
    case uncertain
}

private struct NovaTrackerActivityResponse: Codable { let items: [NovaTrackerActivity] }
private struct NovaTrackerListsResponse: Codable { let items: [NovaTrackerList] }
private struct NovaTrackerHistoryResponse: Codable { let items: [NovaTrackerHistoryItem]; let nextCursor: String?; let complete: Bool? }
private struct NovaTrackerPlaybackResponse: Codable { let items: [NovaTrackerPlaybackItem] }

extension NovaTrackingProvider {
    /// Current status + rating + playback + watched for a title.
    func itemState(_ contentID: ContentID) async -> NovaItemState? {
        guard await ensureAccount(), let base else { return nil }
        guard let readingToken = token else { return nil }
        let revision = accountRevision
        var comps = URLComponents(url: base.appendingPathComponent("v1/item"), resolvingAgainstBaseURL: false)
        var q: [URLQueryItem] = []
        if let imdb = contentID.imdb { q.append(.init(name: "imdb", value: imdb)) }
        if let tmdb = contentID.tmdb { q.append(.init(name: "tmdb", value: String(tmdb))) }
        q.append(.init(name: "type", value: contentID.type == .series ? "show" : "movie"))
        guard !q.isEmpty else { return nil }
        comps?.queryItems = q
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 20
        req.setValue("Bearer \(readingToken)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let r = try? decoder.decode(NovaItemResponse.self, from: data) else {
            guard token == readingToken, accountRevision == revision else { return nil }
            // Offline: answer from the local cache so the UI still shows status/rating.
            let key = contentCacheKey(contentID)
            return NovaItemState(status: key.flatMap { cachedStatuses()[$0] },
                                 rating: key.flatMap { cachedRatings()[$0] },
                                 watched: false, position: nil, duration: nil)
        }
        guard token == readingToken, accountRevision == revision else { return nil }
        // Keep the cache in step with the server on every read.
        let key = contentCacheKey(contentID)
        if let key, !hasPending(kind: .status, key: key) { writeCachedStatus(key, r.status) }
        if let key, !hasPending(kind: .rating, key: key) { writeCachedRating(key, r.rating) }
        return NovaItemState(status: r.status, rating: r.rating, watched: r.watched ?? false,
                             position: r.position, duration: r.duration)
    }
}

extension NovaTrackingProvider {
    /// Feature dashboard data. Each request is independent so one unavailable panel
    /// never prevents the other Tracker tools from loading.
    func trackerStats() async -> NovaTrackerStats? {
        guard await ensureAccount(), let (data, response) = try? await get("v1/stats"),
              (200...299).contains(response.statusCode) else { return nil }
        return try? decoder.decode(NovaTrackerStats.self, from: data)
    }

    func recentActivity() async -> [NovaTrackerActivity] {
        guard await ensureAccount(), let (data, response) = try? await get("v1/activity"),
              (200...299).contains(response.statusCode) else { return [] }
        return (try? decoder.decode(NovaTrackerActivityResponse.self, from: data).items) ?? []
    }

    func customLists() async -> [NovaTrackerList] {
        (try? await loadCustomLists()) ?? []
    }

    func loadCustomLists() async throws -> [NovaTrackerList] {
        guard await ensureAccount() else { throw TraktError.notAuthenticated }
        let (data, response) = try await get("v1/lists")
        guard (200...299).contains(response.statusCode) else { throw TraktError.http(response.statusCode) }
        return try decoder.decode(NovaTrackerListsResponse.self, from: data).items
    }

    func customListItems(_ listID: String) async throws -> [CatalogItem] {
        guard await ensureAccount() else { throw TraktError.notAuthenticated }
        let (data, response) = try await get("v1/lists/\(listID)")
        guard (200...299).contains(response.statusCode) else { throw TraktError.http(response.statusCode) }
        let list = try decoder.decode(NovaStatusListResponse.self, from: data)
        return list.items.compactMap { row in
            guard let title = row.title, row.tmdb != nil || row.imdb != nil else { return nil }
            let type: ContentType = row.media_type == "movie" ? .movie : .series
            return CatalogItem(contentID: ContentID(imdb: row.imdb, tmdb: row.tmdb, trakt: nil, type: type),
                               title: title, year: row.year)
        }
    }

    func renameCustomList(_ listID: String, name: String) async -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, await ensureAccount() else { return false }
        return await listMutation("v1/lists/\(listID)", method: "PATCH", body: ["name": name])
    }

    func deleteCustomList(_ listID: String) async -> Bool {
        guard await ensureAccount() else { return false }
        return await listMutation("v1/lists/\(listID)", method: "DELETE")
    }

    func remove(_ item: CatalogItem, fromCustomList listID: String) async -> Bool {
        guard await ensureAccount(), let key = contentCacheKey(item.contentID), let base else { return false }
        var components = URLComponents(url: base.appendingPathComponent("v1/lists/items"), resolvingAgainstBaseURL: false)
        components?.queryItems = [.init(name: "listId", value: listID), .init(name: "key", value: key)]
        guard let url = components?.url else { return false }
        return await listMutation(url: url, method: "DELETE")
    }

    private func listMutation(_ path: String, method: String, body: [String: Any]? = nil) async -> Bool {
        guard let url = base?.appendingPathComponent(path) else { return false }
        return await listMutation(url: url, method: method, body: body)
    }

    private func listMutation(url: URL, method: String, body: [String: Any]? = nil) async -> Bool {
        let requestToken = token
        let revision = accountRevision
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        for (key, value) in authHeaders() { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
            request.httpBody = data
        }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        guard token == requestToken, accountRevision == revision else { return false }
        return (200...299).contains(http.statusCode)
    }

    func watchHistory() async -> [NovaTrackerHistoryItem] {
        guard await ensureAccount(), let (data, response) = try? await get("v1/history"),
              (200...299).contains(response.statusCode) else { return [] }
        return (try? decoder.decode(NovaTrackerHistoryResponse.self, from: data).items) ?? []
    }

    func watchHistoryPage(cursor: String? = nil, limit: Int = 100) async -> (items: [NovaTrackerHistoryItem], nextCursor: String?, complete: Bool)? {
        guard await ensureAccount(), let base else { return nil }
        let requestToken = token
        let revision = accountRevision
        var components = URLComponents(url: base.appendingPathComponent("v1/history"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "limit", value: String(min(500, max(1, limit))))]
            + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 20
        for (key, value) in authHeaders() { request.setValue(value, forHTTPHeaderField: key) }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let page = try? decoder.decode(NovaTrackerHistoryResponse.self, from: data) else { return nil }
        guard token == requestToken, accountRevision == revision else { return nil }
        return (page.items, page.nextCursor, page.complete ?? (page.nextCursor == nil))
    }

    func deleteHistoryPlay(_ id: String) async -> Bool {
        guard await ensureAccount(), !id.isEmpty else { return false }
        return await listMutation("v1/history/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)", method: "DELETE")
    }

    func continueWatching() async -> [NovaTrackerPlaybackItem] {
        guard await ensureAccount(), let (data, response) = try? await get("v1/playback"),
              (200...299).contains(response.statusCode) else { return [] }
        return (try? decoder.decode(NovaTrackerPlaybackResponse.self, from: data).items) ?? []
    }

    func statusItems(_ status: String) async -> [CatalogItem] {
        guard await ensureAccount(), ["plantowatch", "watching", "completed", "hold", "dropped"].contains(status),
              let (data, response) = try? await get("v1/status/\(status)"),
              (200...299).contains(response.statusCode) else { return [] }
        return catalogItems(from: data)
    }

    func libraryItems(_ field: String) async -> [CatalogItem] {
        guard await ensureAccount(), ["collected", "favorite", "hidden"].contains(field),
              let (data, response) = try? await get("v1/library/\(field)"),
              (200...299).contains(response.statusCode) else { return [] }
        return catalogItems(from: data)
    }

    private func catalogItems(from data: Data) -> [CatalogItem] {
        let list = try? decoder.decode(NovaStatusListResponse.self, from: data)
        return (list?.items ?? []).compactMap { row in
            guard let title = row.title else { return nil }
            let type: ContentType = row.media_type == "movie" ? .movie : .series
            return CatalogItem(contentID: ContentID(imdb: row.imdb, tmdb: row.tmdb, trakt: nil, type: type),
                               title: title, year: row.year)
        }
    }

    @discardableResult
    func setLibraryFlag(_ field: String, enabled: Bool, for item: CatalogItem, note: String? = nil) async -> Bool {
        guard await ensureAccount(), ["collected", "favorite", "hidden"].contains(field) else { return false }
        var body: [String: Any] = ["ids": ids(item.contentID), "type": mediaType(item.contentID),
                                   "title": item.title, "year": item.year as Any,
                                   "field": field, "value": enabled]
        if let note, !note.isEmpty { body["note"] = note }
        return await post("v1/library", body: body)
    }

    @discardableResult
    func sendRecommendationFeedback(_ sentiment: String, for item: CatalogItem) async -> Bool {
        guard await ensureAccount(), ["like", "dislike", "dismiss"].contains(sentiment) else { return false }
        return await post("v1/recommendations/feedback", body: ["ids": ids(item.contentID),
            "type": mediaType(item.contentID), "title": item.title, "year": item.year as Any,
            "sentiment": sentiment])
    }

    @discardableResult
    func createCustomList(named name: String) async -> Bool {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await ensureAccount(), !cleaned.isEmpty else { return false }
        return await post("v1/lists", body: ["name": cleaned])
    }

    @discardableResult
    func add(_ item: CatalogItem, toCustomList listID: String) async -> Bool {
        guard await ensureAccount() else { return false }
        return await post("v1/lists/items", body: [
            "listId": listID,
            "ids": ids(item.contentID),
            "type": mediaType(item.contentID),
            "title": item.title,
            "year": item.year as Any
        ])
    }

    func portableBackup() async -> Data? {
        guard await ensureAccount(), let (data, response) = try? await get("v1/export"),
              (200...299).contains(response.statusCode) else { return nil }
        return data
    }

    func restorePortableBackup(_ data: Data) async -> NovaTrackerRestoreResult {
        guard data.count <= 24 * 1024 * 1024, await ensureAccount(),
              let url = base?.appendingPathComponent("v1/restore") else { return .rejected }
        let requestToken = token
        let revision = accountRevision
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.httpBody = data
        for (key, value) in authHeaders() { request.setValue(value, forHTTPHeaderField: key) }
        do {
            let (_, response) = try await session.data(for: request)
            guard token == requestToken, accountRevision == revision else { return .uncertain }
            guard let http = response as? HTTPURLResponse else { return .uncertain }
            if (200...299).contains(http.statusCode) { return .applied }
            return [400, 413, 422].contains(http.statusCode) ? .rejected : .uncertain
        } catch {
            return .uncertain
        }
    }

    /// Imports normalized offline archive rows into the same status/rating APIs used
    /// by Nova itself. This makes the operation idempotent and keeps every device in
    /// sync through Nova Tracker rather than retaining a dependency on the exporter.
    func importArchive(_ items: [NovaTrackerArchiveItem]) async -> NovaTrackerArchiveImportResult {
        guard await ensureAccount() else {
            return NovaTrackerArchiveImportResult(imported: 0, failed: items.count)
        }
        var imported = 0
        var failed = 0
        for item in items {
            var wrote = false
            if let status = item.status {
                wrote = await setStatus(status, for: item.catalogItem) || wrote
                if status == "completed" {
                    wrote = await scrobble(action: .stop, contentID: item.catalogItem.contentID,
                                           episode: nil, progress: 100) || wrote
                }
            }
            if let rating = item.rating {
                wrote = await rate(rating, contentID: item.catalogItem.contentID) || wrote
            }
            if item.collected {
                wrote = await setLibraryFlag("collected", enabled: true, for: item.catalogItem) || wrote
            }
            if wrote { imported += 1 } else { failed += 1 }
        }
        return NovaTrackerArchiveImportResult(imported: imported, failed: failed)
    }
}

extension NovaTrackingProvider {
    /// One-time import from every connected provider: watchlist -> plan-to-watch,
    /// watched -> completed + history, ratings -> rating. Returns total items written.
    func importEverything(from providers: [any TrackingProvider]) async -> Int {
        guard await ensureAccount() else { return 0 }
        var count = 0
        for p in providers where p.trackerID != .nova {
            guard await p.authenticated() else { continue }
            if let list = try? await p.watchlist() {
                for item in list {
                    if await setStatus("plantowatch", for: item) { count += 1 }
                }
            }
            for item in await p.watchedItems() {
                let a = await setStatus("completed", for: item)
                let b = await scrobble(action: .stop, contentID: item.contentID, episode: nil, progress: 100)
                if a || b { count += 1 }
            }
            for (item, rating) in await p.ratedItems() {
                if await rate(rating, contentID: item.contentID) { count += 1 }
            }
        }
        return count
    }
}

extension NovaTrackingProvider: TrackingProvider {
    nonisolated var trackerID: TrackerID { .nova }
    nonisolated var displayName: String { "Nova" }
    func configured() async -> Bool { isConfigured }
    func authenticated() async -> Bool { isAuthenticated }
}

// MARK: - New-episode availability notifier
// For each tracked series, checks the most recently aired episode and — only if the
// user's own addons actually return a playable stream — posts a local notification
// ("New episode of X available to stream from Y"). Runs opportunistically when the app
// becomes active and from Nova's registered background refresh task.
@MainActor
final class EpisodeAvailabilityNotifier {
    private let library: LibraryStore
    private let tmdb: TMDBClient
    private let catalog: CatalogService
    private var lastRun = Date.distantPast
    private let sentKey = "novaEpisodeNotify.sent"
    private let airDateKey = "novaEpisodeNotify.airDateTitles.v1"
    private let airDateMinuteKey = "novaEpisodeNotify.airDateMinute.v1"
    private let streamAlertsKey = "novaEpisodeNotify.streamAlerts.v1"

    var airDateMinute: Int {
        guard let minute = UserDefaults.standard.object(forKey: airDateMinuteKey) as? Int,
              (0..<1_440).contains(minute) else { return 9 * 60 }
        return minute
    }

    var streamAlertsEnabled: Bool {
        UserDefaults.standard.object(forKey: streamAlertsKey) as? Bool ?? true
    }

    func setStreamAlerts(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: streamAlertsKey)
    }

    #if os(iOS)
    func setAirDateMinute(_ minute: Int) async {
        guard (0..<1_440).contains(minute) else { return }
        UserDefaults.standard.set(minute, forKey: airDateMinuteKey)
        await refreshAirDateAlerts()
    }

    private func refreshAirDateAlerts() async {
        let optedIn = UserDefaults.standard.dictionary(forKey: airDateKey) as? [String: String] ?? [:]
        for (key, title) in optedIn {
            if let id = Int(key) { await scheduleAirDate(tmdbID: id, show: title) }
        }
    }
    #endif

    func airDateAlertsEnabled(tmdbID: Int) -> Bool {
        (UserDefaults.standard.dictionary(forKey: airDateKey) as? [String: String])?[String(tmdbID)] != nil
    }

    func setAirDateAlerts(for item: CatalogItem, enabled: Bool) async {
        guard let tmdbID = item.contentID.tmdb, item.isSeries else { return }
        var selected = UserDefaults.standard.dictionary(forKey: airDateKey) as? [String: String] ?? [:]
        selected[String(tmdbID)] = enabled ? item.title : nil
        UserDefaults.standard.set(selected, forKey: airDateKey)
        #if os(iOS)
        let identifier = "novaAirDate-\(tmdbID)"
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        if enabled { await scheduleAirDate(tmdbID: tmdbID, show: item.title) }
        #endif
    }

    #if os(iOS)
    private func scheduleAirDate(tmdbID: Int, show: String) async {
        let center = UNUserNotificationCenter.current()
        let identifier = "novaAirDate-\(tmdbID)"
        guard (await center.notificationSettings()).authorizationStatus == .authorized else { return }
        let next: TMDBNextEpisode?
        do { next = try await tmdb.nextEpisodeToAir(tmdbID: tmdbID) }
        catch { return } // Keep an already scheduled reminder when the network is unavailable.
        guard airDateAlertsEnabled(tmdbID: tmdbID) else { return }
        guard let day = next?.air_date,
              let date = Self.airDateFormatter.date(from: day) else {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            return
        }
        var parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let minute = airDateMinute
        parts.hour = minute / 60; parts.minute = minute % 60
        guard let fireDate = Calendar.current.date(from: parts), fireDate > Date() else {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Episode air date"
        content.body = "\(show) has an episode scheduled today. Air dates can change; stream availability is unknown."
        content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: identifier, content: content,
                                                    trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
    }

    private static var airDateFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
    #endif

    init(library: LibraryStore, tmdb: TMDBClient, catalog: CatalogService) {
        self.library = library; self.tmdb = tmdb; self.catalog = catalog
    }

    func requestAuthorization() {
        #if os(iOS)
        guard !UserDefaults.standard.bool(forKey: "novaEpisodeNotify.authorizationRequested") else { return }
        UserDefaults.standard.set(true, forKey: "novaEpisodeNotify.authorizationRequested")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        #endif
    }

    /// Checks each tracked series' single latest released episode and notifies once.
    /// It intentionally never walks season lists, so an initial check cannot emit a
    /// notification for every historical episode.
    func checkForNewStreamableEpisodes() async {
        #if os(iOS)
        guard Date().timeIntervalSince(lastRun) > 1800 else { return }   // at most every 30 min
        lastRun = Date()
        let center = UNUserNotificationCenter.current()
        let granted = await center.notificationSettings().authorizationStatus == .authorized
        guard granted else { return }

        // Refresh pending requests by stable title ID. The same identifier
        // replaces a changed date and removes requests with no upcoming date.
        await refreshAirDateAlerts()
        guard streamAlertsEnabled else { return }

        let ymd = DateFormatter(); ymd.dateFormat = "yyyy-MM-dd"; ymd.locale = Locale(identifier: "en_US_POSIX")
        let today = Calendar.current.startOfDay(for: Date())
        var sent = Set(UserDefaults.standard.stringArray(forKey: sentKey) ?? [])

        for m in trackedSeries() {
            guard let tmdbID = m.contentID?.tmdb else { continue }
            guard let last = try? await tmdb.lastEpisodeToAir(tmdbID: tmdbID),
                  let ds = last.air_date, let aired = ymd.date(from: ds),
                  Calendar.current.startOfDay(for: aired) == today,
                  let season = last.season_number, let number = last.episode_number else { continue }
            let key = "tmdb:\(tmdbID)|S\(season)E\(number)"
            if sent.contains(key) { continue }
            let cid = m.contentID ?? ContentID(imdb: nil, tmdb: tmdbID, trakt: nil, type: .series)
            let streams = await catalog.streams(for: cid, episode: EpisodeRef(season: season, number: number),
                                                preferredQuality: nil)
            guard let top = streams.first, streamAlertsEnabled else { continue }
            postNotification(show: m.displayTitle, season: season, episode: number,
                             source: top.addonName, count: streams.count)
            sent.insert(key)
            UserDefaults.standard.set(Array(sent), forKey: sentKey)
        }
        #endif
    }

    private func postNotification(show: String, season: Int, episode: Int, source: String, count: Int) {
        #if os(iOS)
        let content = UNMutableNotificationContent()
        content.title = "New episode available"
        let code = String(format: "S%02dE%02d", season, episode)
        let src = count > 1 ? "\(source) and \(count - 1) more source\(count - 1 == 1 ? "" : "s")" : source
        content.body = "\(show) \(code) is ready to stream from \(src)."
        content.sound = .default
        let req = UNNotificationRequest(identifier: "novaEp-\(show)-\(code)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
        #endif
    }

    private func trackedSeries() -> [MediaItem] {
        var seen = Set<Int>(); var out: [MediaItem] = []
        for m in (library.continueWatching + library.favorites + library.items) where m.isSeries {
            if let t = m.contentID?.tmdb, seen.insert(t).inserted { out.append(m) }
        }
        return out
    }
}
