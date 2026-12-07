//
//  AddonStore.swift
//  Nova
//
//  Persists the user's installed addons to a local JSON file and exposes them to
//  the rest of the app. Seeds Stremio's public Cinemeta metadata addon on first
//  run so series/episode metadata works out of the box, plus any addon URLs from
//  the optional config file.
//

import Foundation
import Combine

private struct AddonRecoveryCheckpoint: Codable {
    let addons: [InstalledAddon]
    let revision: Double
}

enum AddonCredentialError: LocalizedError {
    case requiresSetup, mismatchedEndpoint, conflictingIdentity

    var errorDescription: String? {
        switch self {
        case .requiresSetup: return "This add-on needs to be set up again."
        case .mismatchedEndpoint: return "A saved setup does not match this add-on's origin."
        case .conflictingIdentity: return "A saved add-on ID is already installed with a different origin."
        }
    }
}

/// Local only. The record contains just Nova's add-on UUID, last confirmed use,
/// and a revocation marker, never an endpoint, provider account, or title.
@MainActor
final class AddonCredentialAudit {
    static let shared = AddonCredentialAudit()

    private struct State: Codable {
        var lastUsed: [UUID: Date] = [:]
        var revoked: Set<UUID> = []
    }

    private var state: State
    private let account = "addon.credential.audit.local.v1"
    let changed = PassthroughSubject<UUID, Never>()

    private init() {
        let bytes = try? KeychainStore.shared.localData(for: account)
        state = bytes.flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    func lastUse(_ id: UUID) -> Date? { state.lastUsed[id] }
    func isRevoked(_ id: UUID) -> Bool { state.revoked.contains(id) }

    func recordConfirmedUse(of addon: InstalledAddon) {
        guard permitsTransport(for: addon) else { return }
        let now = Date()
        if let previous = state.lastUsed[addon.id], now.timeIntervalSince(previous) < 5 { return }
        state.lastUsed[addon.id] = now
        try? persist()
        changed.send(addon.id)
    }

    func permitsTransport(for addon: InstalledAddon) -> Bool {
        addon.manifestURLContainsSensitiveConfiguration && !isRevoked(addon.id)
            && KeychainStore.shared.get(addon.secureManifestAccount) == addon.manifestURL.absoluteString
    }

    func revoke(_ id: UUID) throws {
        state.revoked.insert(id)
        changed.send(id)
        try persist()
    }

    func allowAfterSetup(_ id: UUID) throws {
        guard state.revoked.remove(id) != nil else { return }
        do { try persist() }
        catch { state.revoked.insert(id); throw error }
        changed.send(id)
    }

    private func persist() throws {
        try KeychainStore.shared.setLocalData(JSONEncoder().encode(state), for: account)
    }
}

@MainActor
final class AddonStore: ObservableObject {

    @Published private(set) var addons: [InstalledAddon] = []
    /// Last health-check response time per addon, in milliseconds.
    @Published private(set) var lastPingMS: [UUID: Int] = [:]
    @Published private(set) var lastHealthCheck: [UUID: Date] = [:]
    /// Fresh manifests advertised by installed add-ons. The installed version is
    /// left untouched until the user explicitly applies the update.
    @Published private(set) var availableUpdates: [UUID: InstalledAddon] = [:]
    @Published private(set) var lastPersistenceError: String?
    @Published private(set) var lastRemoved: InstalledAddon?
    private var lastRemovedSecret: String?
    private var hasInventory = false
    private var didSeedDefaults = false
    private var inventoryRevision: Double = 0
    private var checkpointAccount: String { "addon.inventory.recovery.v1." + fileURL.lastPathComponent }
    private var deletionGeneration = 0

    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let client = StremioAddonClient()
    private var cancellables = Set<AnyCancellable>()

    /// iCloud KVS key for the addon list.
    private static let cloudKey = "cloud.addons"
    private static let emptyCloudKey = "cloud.addons.explicitEmpty.v1"

    /// Stremio's official metadata addon (public, no config). Provides meta +
    /// catalogs keyed by IMDB id — not streams.
    static let cinemetaManifest = URL(string: "https://v3-cinemeta.strem.io/manifest.json")!

    init(filename: String = "addons.json") {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent(filename)
        encoder.outputFormatting = [.prettyPrinted]
        load()
        migrateSensitiveURLsToKeychain()
        mergeFromCloud()

        // Sync when another device changes the addon list.
        CloudSync.shared.externalChange
            .receive(on: RunLoop.main)
            .sink { [weak self] keys in
                if keys.contains(Self.cloudKey) || keys.contains(Self.emptyCloudKey)
                    || keys.contains(SettingsDataDomain.addons.deletionKey) {
                    self?.mergeFromCloud()
                }
            }
            .store(in: &cancellables)

        AddonCredentialAudit.shared.changed
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Reload the installed addons after a backup restore writes the new list to
        // disk; otherwise this store keeps the set it read at launch.
        NotificationCenter.default.addObserver(
            forName: .novaBackupRestored, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reload() }
        }
    }

    /// Re-reads the installed addons from disk and iCloud. Used after a restore.
    func reload() {
        load()
        migrateSensitiveURLsToKeychain()
        mergeFromCloud(force: true)
    }

    // MARK: - Persistence

    private func load() {
        let checkpoint = (try? KeychainStore.shared.localData(for: checkpointAccount))
            .flatMap { try? decoder.decode(AddonRecoveryCheckpoint.self, from: $0) }
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? decoder.decode([InstalledAddon].self, from: data) {
            addons = saved
            hasInventory = true
            inventoryRevision = checkpoint?.addons == saved ? checkpoint?.revision ?? 0 : 0
        } else if let checkpoint, !CloudSync.shared.isPaused(.addons) {
            addons = checkpoint.addons
            saveLocally(revision: checkpoint.revision)
        }
    }

    private func persist() {
        let revision = Date().timeIntervalSince1970
        guard let data = saveLocally(revision: revision) else { return }
        CloudSync.shared.setData(data, forKey: Self.cloudKey)
        CloudSync.shared.setBool(addons.isEmpty, forKey: Self.emptyCloudKey)
    }

    @discardableResult
    private func saveLocally(revision: Double) -> Data? {
        // This small atomic write stays ordered with iCloud callbacks and removal.
        // No asynchronous startup write can replace a newer restored inventory.
        let snapshot = addons.map(\.storageRecord)
        hasInventory = true
        inventoryRevision = revision
        do {
            let data = try encoder.encode(snapshot)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic])
            let checkpoint = try encoder.encode(AddonRecoveryCheckpoint(addons: snapshot, revision: revision))
            try KeychainStore.shared.setLocalData(checkpoint, for: checkpointAccount)
            lastPersistenceError = nil
            return data
        } catch {
            lastPersistenceError = error.localizedDescription
            return try? encoder.encode(snapshot)
        }
    }

    private func mergeFromCloud(force: Bool = false) {
        applySettingsDeletion()
        let cloud = CloudSync.shared
        guard cloud.accountAvailable, let data = cloud.data(forKey: Self.cloudKey),
              let cloudAddons = try? decoder.decode([InstalledAddon].self, from: data) else { return }
        let revision = cloud.double(forKey: "nova.data.modified." + Self.cloudKey) ?? 0
        guard AddonInventoryRestorePolicy.acceptsCloud(
            addons: cloudAddons, explicitlyEmpty: cloud.bool(forKey: Self.emptyCloudKey) == true,
            revision: revision, localRevision: inventoryRevision, forcingPull: force
        ) else { return }
        let normalized = migrateSensitiveRecords(cloudAddons)
        if !hasInventory || normalized != addons || revision > inventoryRevision {
            addons = normalized
            saveLocally(revision: revision)
        }
    }

    private func migrateSensitiveRecords(_ records: [InstalledAddon]) -> [InstalledAddon] {
        records.map { addon in
            if addon.manifestURLContainsSensitiveConfiguration,
               !AddonCredentialAudit.shared.isRevoked(addon.id) {
                do {
                    try KeychainStore.shared.set(addon.manifestURL.absoluteString,
                                                 for: addon.secureManifestAccount)
                } catch {
                    lastPersistenceError = error.localizedDescription
                }
            }
            return addon.storageRecord
        }
    }

    private func migrateSensitiveURLsToKeychain() {
        let normalized = migrateSensitiveRecords(addons)
        if normalized != addons { addons = normalized }
        if hasInventory { saveLocally(revision: inventoryRevision) }
    }

    // MARK: - Queries

    /// Enabled addons, unless Safe Mode is on (in which case none are active, so a
    /// misbehaving addon can't stall catalogs, streams, or subtitles).
    var enabled: [InstalledAddon] {
        SafeMode.isOn ? [] : addons.filter { $0.isEnabled }.compactMap(availableTransport)
    }
    var streamAddons: [InstalledAddon] { enabled.filter { $0.supports(resource: "stream") } }
    var subtitleAddons: [InstalledAddon] { enabled.filter { $0.supports(resource: "subtitles") } }
    var metaAddons: [InstalledAddon] { enabled.filter { $0.supports(resource: "meta") } }

    func contains(manifestURL: URL) -> Bool {
        addons.contains { resolved($0).manifestURL == manifestURL || $0.manifestURL == manifestURL.redactedForAddonStorage }
    }

    /// Returns a copy with its Keychain-backed transport URL restored for network
    /// requests. Callers must not persist or display this resolved copy.
    func resolved(_ addon: InstalledAddon) -> InstalledAddon {
        guard !AddonCredentialAudit.shared.isRevoked(addon.id),
              let stored = KeychainStore.shared.get(addon.secureManifestAccount),
              let url = URL(string: stored),
              url.redactedForAddonStorage == addon.redactedManifestURL else { return addon }
        var copy = addon
        copy.manifestURL = url
        return copy
    }

    func resolvedAddon(id: UUID) -> InstalledAddon? {
        addons.first(where: { $0.id == id }).flatMap(availableTransport)
    }

    private func availableTransport(_ addon: InstalledAddon) -> InstalledAddon? {
        let endpoint = resolved(addon)
        if addon.requiresProtectedTransport && endpoint.manifestURL == addon.manifestURL { return nil }
        return endpoint
    }

    func lastConfiguredUse(for addon: InstalledAddon) -> Date? {
        AddonCredentialAudit.shared.lastUse(addon.id)
    }

    func revokeConfiguredCredential(for addon: InstalledAddon) throws {
        guard let index = addons.firstIndex(where: { $0.id == addon.id }),
              addons[index].requiresConfiguredURL else { return }
        let installed = addons[index]
        // Block stale resolved copies before attempting Keychain deletion. Even
        // if a platform denies one deletion, the local tombstone still applies.
        let marker = Result { try AddonCredentialAudit.shared.revoke(installed.id) }
        let deletion = Result { try KeychainStore.shared.delete(installed.secureManifestAccount) }
        addons[index].protectedTransport = true
        availableUpdates.removeValue(forKey: installed.id)
        persist()
        try deletion.get()
        try marker.get()
    }

    /// For the explicit, protected export UI only. Ordinary export stays redacted.
    func configuredEndpointForProtectedExport(_ addon: InstalledAddon) -> URL? {
        guard let installed = addons.first(where: { $0.id == addon.id }),
              let endpoint = availableTransport(installed),
              AddonCredentialAudit.shared.permitsTransport(for: endpoint) else { return nil }
        return endpoint.manifestURL
    }

    /// Credentials arrive only after decrypting and reviewing a protected backup.
    /// This does not fetch endpoints or copy a secret across different origins.
    func restoreProtectedAddon(_ addon: InstalledAddon, endpoint: URL?) throws {
        try restoreProtectedAddons([(addon, endpoint)])
    }

    func validateProtectedAddons(_ entries: [(addon: InstalledAddon, endpoint: URL?)]) throws {
        let existing = Dictionary(addons.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        for (addon, endpoint) in entries {
            guard seen.insert(addon.id).inserted else { throw AddonCredentialError.conflictingIdentity }
            guard addon.manifestURL.scheme?.lowercased() == "https", addon.manifestURL.host != nil,
                  !addon.manifestURLContainsSensitiveConfiguration else { throw AddonCredentialError.mismatchedEndpoint }
            if let local = existing[addon.id], local.redactedManifestURL != addon.manifestURL {
                throw AddonCredentialError.conflictingIdentity
            }
            if let endpoint {
                let configured = InstalledAddon(manifestURL: endpoint, name: "")
                guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil,
                      endpoint.path.lowercased().hasSuffix("/manifest.json"),
                      configured.manifestURLContainsSensitiveConfiguration,
                      configured.redactedManifestURL == addon.manifestURL else {
                    throw AddonCredentialError.mismatchedEndpoint
                }
            }
        }
    }

    func restoreProtectedAddons(_ entries: [(addon: InstalledAddon, endpoint: URL?)]) throws {
        try validateProtectedAddons(entries)
        var updated = false
        defer { if updated { persist() } }
        for (addon, endpoint) in entries {
            let index = addons.firstIndex(where: { $0.id == addon.id })
            let existing = index.map { addons[$0] }
            if let existing {
                // Restore fills gaps; it never replaces a working configuration
                // or rewrites the user's local ordering, filters, or metadata.
                guard endpoint != nil, existing.requiresConfiguredURL,
                      availableTransport(existing) == nil else { continue }
            }
            var record = existing ?? addon.storageRecord
            if let endpoint {
                record.protectedTransport = true
                try KeychainStore.shared.set(endpoint.absoluteString, for: addon.secureManifestAccount)
                try AddonCredentialAudit.shared.allowAfterSetup(addon.id)
            }
            if let index { addons[index] = record }
            else { addons.append(record) }
            updated = true
        }
    }

    // MARK: - Install / remove

    /// Installs an addon by manifest URL. Fetches and parses the manifest first.
    @discardableResult
    func install(manifestURL: URL) async throws -> InstalledAddon {
        let generation = deletionGeneration
        if let existing = addons.first(where: { resolved($0).manifestURL == manifestURL }) {
            return existing
        }
        var addon = try await client.fetchManifest(at: manifestURL)
        guard generation == deletionGeneration else { throw CancellationError() }
        if addon.manifestURLContainsSensitiveConfiguration {
            let previouslyRevoked = addons.filter {
                $0.manifestURL == addon.redactedManifestURL && AddonCredentialAudit.shared.isRevoked($0.id)
            }
            if previouslyRevoked.count == 1, let existing = previouslyRevoked.first {
                // A user may reconfigure a revoked entry without adding a duplicate
                // or resetting its ordering, enabled state, and labels.
                addon.id = existing.id
                addon.isEnabled = existing.isEnabled
                addon.addedDate = existing.addedDate
                addon.category = existing.category
                addon.tags = existing.tags
            }
            try KeychainStore.shared.set(manifestURL.absoluteString, for: addon.secureManifestAccount)
            try AddonCredentialAudit.shared.allowAfterSetup(addon.id)
            let configured = addon
            addon = addon.storageRecord
            if let index = addons.firstIndex(where: { $0.id == addon.id }) { addons[index] = addon }
            else { addons.append(addon) }
            AddonCredentialAudit.shared.recordConfirmedUse(of: configured)
        } else {
            addons.append(addon)
        }
        persist()
        return addon
    }

    func remove(_ addon: InstalledAddon) {
        guard let index = addons.firstIndex(where: { $0.id == addon.id }) else { return }
        let removed = addons.remove(at: index)
        lastRemoved = removed
        lastRemovedSecret = KeychainStore.shared.get(removed.secureManifestAccount)
        try? KeychainStore.shared.delete(removed.secureManifestAccount)
        persist()
    }

    func undoLastRemoval() {
        guard let addon = lastRemoved else { return }
        if let secret = lastRemovedSecret {
            try? KeychainStore.shared.set(secret, for: addon.secureManifestAccount)
        }
        addons.append(addon)
        lastRemoved = nil
        lastRemovedSecret = nil
        persist()
    }

    func setEnabled(_ addon: InstalledAddon, _ enabled: Bool) {
        guard let idx = addons.firstIndex(where: { $0.id == addon.id }) else { return }
        addons[idx].isEnabled = enabled
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        addons.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func move(id: UUID, before destinationID: UUID) {
        guard id != destinationID,
              let source = addons.firstIndex(where: { $0.id == id }),
              let destination = addons.firstIndex(where: { $0.id == destinationID }) else { return }
        let value = addons.remove(at: source)
        let adjusted = source < destination ? destination - 1 : destination
        addons.insert(value, at: adjusted)
        persist()
    }

    func move(id: UUID, offset: Int) {
        guard let source = addons.firstIndex(where: { $0.id == id }) else { return }
        let destination = min(max(source + offset, 0), addons.count - 1)
        guard destination != source else { return }
        addons.swapAt(source, destination)
        persist()
    }

    // MARK: - Categorization

    /// Sets (or clears) the user category for an addon.
    func setCategory(_ category: String?, for addon: InstalledAddon) {
        guard let idx = addons.firstIndex(where: { $0.id == addon.id }) else { return }
        let trimmed = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        addons[idx].category = (trimmed?.isEmpty == false) ? trimmed : nil
        persist()
    }

    /// Replaces the tag list for an addon.
    func setTags(_ tags: [String], for addon: InstalledAddon) {
        guard let idx = addons.firstIndex(where: { $0.id == addon.id }) else { return }
        addons[idx].tags = tags
        persist()
    }

    /// All distinct categories currently in use, sorted.
    var categories: [String] {
        Set(addons.compactMap { $0.category }).sorted()
    }

    /// Enables or disables every addon in a category at once.
    func setEnabledForCategory(_ category: String, _ enabled: Bool) {
        for idx in addons.indices where addons[idx].category == category {
            addons[idx].isEnabled = enabled
        }
        persist()
    }

    // MARK: - Health

    /// A reachability result for an addon's manifest.
    enum Health: Equatable { case unknown, checking, reachable, broken(String) }

    /// Pings each addon's manifest and returns a map of addon id to health. Does not
    /// mutate stored state; the caller decides how to present it.
    func checkHealth() async -> [UUID: Health] {
        var result: [UUID: Health] = [:]
        var timings: [UUID: Int] = [:]
        var checked: [UUID: Date] = [:]
        await withTaskGroup(of: (UUID, Health, Int?).self) { group in
            for addon in addons {
                guard let resolved = resolvedAddon(id: addon.id) else {
                    result[addon.id] = .broken("The saved configuration is not available in Keychain.")
                    continue
                }
                group.addTask {
                    let start = Date()
                    do {
                        _ = try await self.client.probe(addon: resolved)
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        return (addon.id, .reachable, ms)
                    } catch {
                        return (addon.id, .broken(error.localizedDescription), nil)
                    }
                }
            }
            for await (id, health, ms) in group {
                result[id] = health
                checked[id] = Date()
                if let ms { timings[id] = ms }
            }
        }
        lastPingMS = timings
        lastHealthCheck = checked
        return result
    }

    /// Re-fetches every addon's manifest in the background (with retry/backoff),
    /// refreshes stored catalogs/descriptions, and flags addons whose advertised
    /// version is newer than the installed one. Returns how many updates were found.
    @discardableResult
    func refreshManifests() async -> Int {
        var found: [UUID: InstalledAddon] = [:]
        await withTaskGroup(of: (UUID, InstalledAddon?).self) { group in
            for addon in addons {
                guard let resolved = resolvedAddon(id: addon.id) else { continue }
                group.addTask {
                    return (addon.id, try? await self.client.fetchManifestRetrying(at: resolved.manifestURL, installedAddon: resolved))
                }
            }
            for await (id, fresh) in group {
                guard let fresh, let idx = addons.firstIndex(where: { $0.id == id }) else { continue }
                let installed = addons[idx]
                if let newVersion = fresh.version, newVersion != installed.version {
                    found[id] = fresh
                }
            }
        }
        availableUpdates = found
        return found.count
    }

    func applyUpdate(for addon: InstalledAddon) {
        guard let fresh = availableUpdates[addon.id],
              let index = addons.firstIndex(where: { $0.id == addon.id }) else { return }
        addons[index].name = fresh.name
        addons[index].version = fresh.version
        addons[index].description = fresh.description
        addons[index].resources = fresh.resources
        addons[index].types = fresh.types
        addons[index].catalogs = fresh.catalogs
        availableUpdates.removeValue(forKey: addon.id)
        persist()
    }

    // MARK: - Import / Export

    /// A portable snapshot of the installed addons (manifest URLs plus user metadata),
    /// safe to share as a file. Contains no credentials.
    struct Export: Codable {
        struct Entry: Codable {
            var manifestURL: URL
            var name: String
            var isEnabled: Bool
            var category: String?
            var tags: [String]
            var requiresConfiguration: Bool?
        }
        var version: Int = 1
        var entries: [Entry]
    }

    /// Builds an export snapshot of the current addons.
    func makeExport() -> Export {
        Export(entries: addons.map {
            .init(manifestURL: $0.redactedManifestURL, name: $0.name,
                  isEnabled: $0.isEnabled, category: $0.category, tags: $0.tags,
                  requiresConfiguration: $0.requiresConfiguredURL)
        })
    }

    /// Encodes the current addons to pretty-printed JSON data for sharing.
    func exportData() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(makeExport())
    }

    /// Imports addons from an export snapshot. Installs any manifest not already
    /// present, then applies the saved enabled/category/tags. Returns how many were
    /// newly installed.
    @discardableResult
    func importData(_ data: Data) async -> Int {
        guard let snapshot = try? JSONDecoder().decode(Export.self, from: data) else { return 0 }
        var installed = 0
        for entry in snapshot.entries {
            if entry.requiresConfiguration == true { continue }
            if !contains(manifestURL: entry.manifestURL) {
                if (try? await install(manifestURL: entry.manifestURL)) != nil {
                    installed += 1
                }
            }
            if let idx = addons.firstIndex(where: { $0.manifestURL == entry.manifestURL }) {
                addons[idx].isEnabled = entry.isEnabled
                addons[idx].category = entry.category
                addons[idx].tags = entry.tags
            }
        }
        persist()
        return installed
    }

    // MARK: - First-run seeding

    /// Seeds Cinemeta (metadata) and any config-file addons if not present.
    /// Safe to call repeatedly; only installs what's missing.
    func seedDefaultsIfNeeded() async {
        let cloud = CloudSync.shared
        guard !hasInventory, !didSeedDefaults, cloud.deletionDate(.addons) == 0, !cloud.isPaused(.addons) else { return }
        didSeedDefaults = true
        var defaults: [InstalledAddon] = []
        var seen = Set<URL>()
        let generation = deletionGeneration
        for url in [Self.cinemetaManifest] + AppConfig.shared.seedAddonURLs where seen.insert(url).inserted {
            guard let fetched = try? await client.fetchManifest(at: url) else { continue }
            guard !hasInventory, deletionGeneration == generation else { return }
            defaults.append(fetched)
        }
        guard !defaults.isEmpty, !hasInventory, deletionGeneration == generation else { return }
        addons = migrateSensitiveRecords(defaults)
        // Defaults are only a fallback. Do not create a local inventory that
        // masks a pending backup bootstrap or publish them over iCloud KVS.
    }

    func applySettingsDeletion() {
        guard CloudSync.shared.consumeDeletion(.addons, consumer: ".addons") else { return }
        deletionGeneration += 1
        addons = []
        availableUpdates = [:]
        lastRemoved = nil
        lastRemovedSecret = nil
        lastPingMS = [:]
        lastHealthCheck = [:]
        saveLocally(revision: CloudSync.shared.deletionDate(.addons))
    }

    func pushSettingsDataToCloud() {
        CloudSync.shared.resumeSync(.addons)
        persist()
    }

    func pullSettingsDataFromCloud() {
        CloudSync.shared.resumeSync(.addons, pulling: true)
        mergeFromCloud(force: true)
    }
}

private extension URL {
    var redactedForAddonStorage: URL {
        let shell = InstalledAddon(manifestURL: self, name: "")
        return shell.redactedManifestURL
    }
}
