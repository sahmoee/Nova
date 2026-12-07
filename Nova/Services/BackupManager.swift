//
//  BackupManager.swift
//  Nova
//
//  Creates a single "snapshot" that captures everything needed to reproduce the
//  user's setup on another device: preferences, SMB sources (with passwords), Live
//  TV playlists (with any logins), installed addons, and supported non-AI logins.
//  Private iCloud snapshots follow the user's Apple ID; user-selected contents
//  can also move through a file, link, or encrypted Nova share code.
//
//  Snapshots are platform-neutral JSON, so a snapshot written on iPhone, iPad, or
//  Apple TV restores on any of the others. Every field is optional, so snapshots
//  stay forward and backward compatible across app versions.
//
//  AI provider suggestions travel only as settings. AI sign-ins, bearer tokens,
//  self-hosted service URLs, and Safe Mode are always device-local on restore.
//

import Foundation
import CryptoKit
#if os(iOS)
import UIKit
#endif

/// Distinguishes a Bool stored in UserDefaults from a numeric value. UserDefaults
/// bridges both to NSNumber, so this checks the underlying CoreFoundation type.
/// Broadcast after a backup snapshot's data has been written to disk / Keychain /
/// UserDefaults, so live in-memory stores (Live TV sources, Trakt, addons, SMB)
/// reload the restored state instead of keeping the stale values they loaded at
/// launch. Without this, a restore "shows as there but doesn't work": the files on
/// disk are correct but the running stores never re-read them. The userInfo carries
/// the restored BackupContents rawValue under "contents".
extension Notification.Name {
    static let novaBackupRestored = Notification.Name("nova.backupRestored")
}

private extension NSNumber {
    var isBool: Bool { CFGetTypeID(self) == CFBooleanGetTypeID() }
}

// MARK: - Snapshot model

struct BackupSnapshot: Codable, Equatable {
    // v2 adds liveTVJSON. Older apps ignore unknown/optional fields, and this app
    // treats every snapshot field as optional, so v1 and v2 snapshots restore on
    // any device (iPhone, iPad, Apple TV) regardless of which version wrote them.
    var version: Int = 2
    var createdAt: Date = Date()
    var deviceName: String = ""

    /// Non-secret preference key/values mirrored from iCloud KVS / UserDefaults.
    var settings: [String: BackupValue] = [:]
    /// Raw JSON for SMB shares, addons, and Live TV sources (as stored locally).
    var smbSharesJSON: Data?
    var addonsJSON: Data?
    var liveTVJSON: Data?
    /// Keychain secrets: account -> value. Includes API keys, tokens, and the
    /// per-share SMB passwords (accounts of the form "smb.<uuid>").
    var secrets: [String: String] = [:]
    /// Additive acknowledgement: legacy snapshots lack this and cannot resurrect
    /// a category after a newer client has recorded a shared deletion.
    var deletionAcknowledgements: [String: Double] = [:]

    private enum CodingKeys: String, CodingKey {
        case version, createdAt, deviceName, settings
        case smbSharesJSON, addonsJSON, liveTVJSON, secrets, deletionAcknowledgements
    }

    init() {}

    /// Early v1 snapshots predate some fields. Decode missing
    /// values defensively so a valid older snapshot never fails just because a
    /// newer Nova field did not exist when it was written.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        deviceName = try values.decodeIfPresent(String.self, forKey: .deviceName) ?? "Legacy device"
        settings = try values.decodeIfPresent([String: BackupValue].self, forKey: .settings) ?? [:]
        smbSharesJSON = try values.decodeIfPresent(Data.self, forKey: .smbSharesJSON)
        addonsJSON = try values.decodeIfPresent(Data.self, forKey: .addonsJSON)
        liveTVJSON = try values.decodeIfPresent(Data.self, forKey: .liveTVJSON)
        secrets = try values.decodeIfPresent([String: String].self, forKey: .secrets) ?? [:]
        deletionAcknowledgements = try values.decodeIfPresent([String: Double].self, forKey: .deletionAcknowledgements) ?? [:]
    }
}

// MARK: - Selectable contents

/// The categories of a snapshot a user can choose to include when exporting or to
/// apply when restoring. Lets a household share a complete backup (secrets included)
/// while keeping the choice explicit on both ends.
struct BackupContents: OptionSet, Hashable {
    let rawValue: Int
    static let preferences = BackupContents(rawValue: 1 << 0)   // app settings
    static let sources     = BackupContents(rawValue: 1 << 1)   // SMB shares (no passwords)
    static let addons      = BackupContents(rawValue: 1 << 2)   // installed addons
    static let secrets     = BackupContents(rawValue: 1 << 3)   // passwords, tokens, API keys

    /// Everything except secrets — the safe default for a shareable file.
    static let safe: BackupContents = [.preferences, .sources, .addons]
    /// Everything, including logins. For trusted household sharing.
    static let all: BackupContents = [.preferences, .sources, .addons, .secrets]

    /// Describes each toggleable category for the export/import UI.
    struct Item: Identifiable {
        var id: Int { option.rawValue }
        let option: BackupContents
        let title: String
        let detail: String
        let systemImage: String
        let sensitive: Bool
    }

    /// The ordered list of categories shown to the user, with copy.
    static let catalog: [Item] = [
        Item(option: .preferences, title: "Preferences",
             detail: "App settings: playback, subtitles, quality, shelves, and an AI setup suggestion. AI sign-ins, tokens, and custom service addresses stay on each device.",
             systemImage: "slider.horizontal.3", sensitive: false),
        Item(option: .sources, title: "Sources",
             detail: "Your SMB network shares and Live TV playlists (addresses and usernames).",
             systemImage: "externaldrive.connected.to.line.below", sensitive: false),
        Item(option: .addons, title: "Addons",
             detail: "Installed addon catalogs and their configuration.",
             systemImage: "puzzlepiece.extension", sensitive: false),
        Item(option: .secrets, title: "Logins & API keys",
             detail: "Includes Trakt, Real-Debrid, TMDB, OpenSubtitles, OMDb, SMB and Live TV logins. AI sign-ins and worker tokens never transfer. Only share with people you trust.",
             systemImage: "key.fill", sensitive: true)
    ]
}

/// A small sum type so we can round-trip the handful of value kinds in settings.
enum BackupValue: Codable, Equatable {
    case bool(Bool)
    case string(String)
    case double(Double)
    case data(Data)
}

// MARK: - Backup origin

enum BackupOrigin: String, Equatable {
    case nova
    /// A snapshot whose schema predates the current writer marker; shown generically.
    case imported

    var displayName: String {
        switch self {
        case .nova: return "Nova"
        case .imported: return "an earlier version"
        }
    }

    var isLegacy: Bool { self != .nova }
}

struct DecodedBackupSnapshot {
    var snapshot: BackupSnapshot
    var origin: BackupOrigin
    var wasNormalized: Bool
}

enum BackupCompatibility {
    // The stable production key for the snapshot in iCloud KVS. Duplicating the
    // snapshot under a second key would waste KVS's 1 MB total budget.
    static let currentCloudKey = "backup.snapshot.v1"
    static let writerCloudKey = "backup.snapshot.writer"
    static let supportedFileExtensions = ["nova", "json"]

    static func decode(_ data: Data,
                       fileName: String? = nil,
                       defaultOrigin: BackupOrigin = .nova) throws -> DecodedBackupSnapshot {
        let original = try JSONDecoder().decode(BackupSnapshot.self, from: data)
        let snapshot = normalize(original)
        return DecodedBackupSnapshot(
            snapshot: snapshot,
            origin: origin(fileName: fileName, snapshotVersion: snapshot.version) ?? defaultOrigin,
            wasNormalized: snapshot != original
        )
    }

    static func origin(fileName: String?, snapshotVersion: Int) -> BackupOrigin? {
        guard let fileName else { return snapshotVersion <= 1 ? .imported : nil }
        let lower = fileName.lowercased()
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        if ext == "nova" || lower.hasPrefix("nova-") { return .nova }
        return snapshotVersion <= 1 ? .imported : nil
    }

    /// Normalizes supported JSON blobs and drops device-only AI state and unknown
    /// secret accounts before any import/preview can see them.
    static func normalize(_ input: BackupSnapshot) -> BackupSnapshot {
        var output = input
        output.settings = input.settings.mapValues { value in
            switch value {
            case .string(let string): return .string(normalizeURLScheme(in: string))
            case .data(let data): return .data(normalizeJSONData(data))
            case .bool, .double: return value
            }
        }
        output.smbSharesJSON = input.smbSharesJSON.map(normalizeJSONData)
        output.addonsJSON = input.addonsJSON.map(normalizeJSONData)
        output.liveTVJSON = input.liveTVJSON.map(normalizeJSONData)
        return NovaPortableAISettings.normalizedSnapshot(output)
    }

    static func normalizeURLScheme(in string: String) -> String {
        // Nova is the only supported deep-link scheme; nothing to rewrite.
        string
    }

    static func normalizeJSONData(_ data: Data) -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return data
        }
        let (normalized, changed) = normalizeJSONObject(object)
        guard changed else { return data }
        return (try? JSONSerialization.data(
            withJSONObject: normalized,
            options: [.fragmentsAllowed, .sortedKeys]
        )) ?? data
    }

    private static func normalizeJSONObject(_ object: Any) -> (value: Any, changed: Bool) {
        switch object {
        case let string as String:
            let normalized = normalizeURLScheme(in: string)
            return (normalized, normalized != string)
        case let array as [Any]:
            var changed = false
            let normalized = array.map { value -> Any in
                let result = normalizeJSONObject(value)
                changed = changed || result.changed
                return result.value
            }
            return (normalized, changed)
        case let dictionary as [String: Any]:
            var changed = false
            let normalized = dictionary.mapValues { value -> Any in
                let result = normalizeJSONObject(value)
                changed = changed || result.changed
                return result.value
            }
            return (normalized, changed)
        default:
            return (object, false)
        }
    }
}

// A code is scoped to Nova's first-party sharing service. Never follow a
// redirect with a share lookup or encrypted payload.
private final class NovaShareNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - Manager

@MainActor
final class BackupManager: ObservableObject {

    static let shared = BackupManager()

    @Published private(set) var lastBackupDate: Date?
    @Published private(set) var lastBackupOrigin: BackupOrigin?

    /// Lightweight, view-facing summary of the newest iCloud snapshot. Views read
    /// this cached value; the iCloud container lookup, file read and JSON decode
    /// happen once, off the main thread, in `refreshCloudStatus()`. Doing that work
    /// inside a SwiftUI body (as this screen used to) blocks the main thread on
    /// `url(forUbiquityContainerIdentifier:)` several times per redraw and froze
    /// Settings > iCloud Sync & Backup on macOS.
    struct CloudSnapshotSummary {
        let date: Date
        let device: String
        let origin: BackupOrigin
        let contents: BackupContents
    }
    @Published private(set) var cloudSummary: CloudSnapshotSummary?
    @Published private(set) var hasLoadedCloudStatus = false
    private var cloudRecord: DecodedBackupSnapshot?
    private var cloudRefreshTask: Task<Void, Never>?
    private var cloudRefreshPending = false

    private let lastAutoSyncKey = "backup.lastAutoSyncedSnapshot"
    private let ubiquityContainerIdentifier = "iCloud.com.nova.ios"
    private let ubiquityBackupName = "Nova Setup.nova"

    private let keychain = KeychainStore.shared

    // FIX: one shared formatter instead of allocating a fresh ISO8601DateFormatter
    // at three call sites (auto-sync stamp, export filename, share-code expiry).
    // ISO8601DateFormatter is expensive to create and thread-safe to reuse. It isn't
    // `Sendable`, and this instance is never reconfigured, so opt out of the
    // concurrency check the same way the app does for other shared statics.
    nonisolated(unsafe) private static let isoFormatter = ISO8601DateFormatter()

    init() {
        Task { [weak self] in await self?.refreshCloudStatus() }
    }

    // MARK: - Cloud snapshot cache (all iCloud I/O stays off the main thread)

    /// Re-reads the iCloud Documents mirror (off-main) and the KVS fallback, then
    /// publishes the result. Concurrent callers share one in-flight refresh; a
    /// request that arrives mid-flight schedules one more pass so it never reads stale.
    func refreshCloudStatus() async {
        if let task = cloudRefreshTask {
            cloudRefreshPending = true
            await task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                self.cloudRefreshPending = false
                let id = self.ubiquityContainerIdentifier
                let name = self.ubiquityBackupName
                let data = await Task.detached(priority: .userInitiated) {
                    BackupManager.readUbiquityDocument(containerID: id, name: name)
                }.value
                self.applyCloudDocument(data)
            } while self.cloudRefreshPending
            self.cloudRefreshTask = nil
        }
        cloudRefreshTask = task
        await task.value
    }

    private func applyCloudDocument(_ documentData: Data?) {
        let document = documentData.flatMap {
            try? BackupCompatibility.decode($0, defaultOrigin: .nova)
        }
        let kvs = loadKVSSnapshotRecord()
        let record: DecodedBackupSnapshot?
        switch (document, kvs) {
        case let (document?, kvs?):
            record = document.snapshot.createdAt >= kvs.snapshot.createdAt ? document : kvs
        case let (document?, nil): record = document
        case let (nil, kvs?): record = kvs
        case (nil, nil): record = nil
        }
        cloudRecord = record
        hasLoadedCloudStatus = true
        if let record {
            let sanitized = sanitizedForCurrentDeletionState(record.snapshot)
            cloudSummary = CloudSnapshotSummary(date: record.snapshot.createdAt,
                                                device: record.snapshot.deviceName,
                                                origin: record.origin,
                                                contents: availableContents(in: sanitized))
            lastBackupDate = record.snapshot.createdAt
            lastBackupOrigin = record.origin
        } else {
            cloudSummary = nil
        }
    }

    /// Resolves the iCloud container and reads the setup document. Blocking, so it
    /// must only ever run off the main thread.
    nonisolated private static func readUbiquityDocument(containerID: String, name: String) -> Data? {
        guard let root = FileManager.default.url(forUbiquityContainerIdentifier: containerID) else {
            return nil
        }
        let url = root.appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    private enum UbiquityWriteOutcome: Sendable {
        case written, unavailable, failed(String)
    }

    nonisolated private static func writeUbiquityDocument(_ data: Data, containerID: String,
                                                          name: String) -> UbiquityWriteOutcome {
        guard let root = FileManager.default.url(forUbiquityContainerIdentifier: containerID) else {
            return .unavailable
        }
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        do {
            try data.write(to: documents.appendingPathComponent(name), options: [.atomic])
            return .written
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Settings keys to capture

    /// JSON-backed preference blobs stored in UserDefaults (not in a support file).
    /// These are captured explicitly because dictionaryRepresentation surfaces them as
    /// Data, which the prefix scan also handles, but listing them documents intent.
    private let settingDataKeys = [
        "home.shelves.v1",                       // customized home/discover shelves
        "stream.history.v1",                     // last-used stream per movie/episode
        "reco.feedback.v1"                       // recommendation feedback (hidden/genres)
    ]

    /// Captures every app-owned preference into the snapshot, by scanning all
    /// UserDefaults keys under the known prefixes and encoding each by its real type.
    private func captureAllSettings(into snap: inout BackupSnapshot) {
        let defaults = UserDefaults.standard
        // Export selected behavior, not account state or endpoint configuration.
        if let suggestion = NovaPortableAISettings.validatedProvider(AISearchService.provider.rawValue) {
            snap.settings[NovaPortableAISettings.preferenceKey] = .string(suggestion)
        }
        let all = defaults.dictionaryRepresentation()
        for (key, value) in all {
            guard SettingsDataPolicy.domain(for: key) == .preferences else { continue }
            switch value {
            case let n as NSNumber:
                // UserDefaults bridges Bool and numbers to NSNumber; tell them apart.
                if n.isBool { snap.settings[key] = .bool(n.boolValue) }
                else { snap.settings[key] = .double(n.doubleValue) }
            case let s as String:
                snap.settings[key] = .string(s)
            case let d as Data:
                snap.settings[key] = .data(d)
            case let values as [String]:
                if let data = try? JSONEncoder().encode(values) { snap.settings[key] = .data(data) }
            default:
                break   // arrays/dicts are captured via their own JSON keys
            }
        }
    }

    /// All Keychain accounts to capture. Driven by the CredentialKey enum so adding a
    /// new credential automatically includes it in the backup. Adds the Real-Debrid
    /// token and any per-share SMB password accounts derived from the shares.
    private func secretAccounts(smbShareIDs: [UUID]) -> [String] {
        var accounts = CredentialKey.allCases.map { $0.rawValue }
        accounts.append(KeychainStore.realDebridTokenAccount)
        accounts.append(contentsOf: smbShareIDs.map { "smb.\($0.uuidString)" })
        return accounts.filter(NovaPortableAISettings.allowsBackupSecret)
    }

    // MARK: - Create

    /// Builds a snapshot from the current device state and writes it to iCloud.
    func createBackup() {
        var snap = BackupSnapshot()
        snap.deviceName = deviceName()
        captureDeletionAcknowledgements(into: &snap)

        // Settings: capture every app-owned preference by prefix, plus the JSON blobs.
        captureAllSettings(into: &snap)
        let defaults = UserDefaults.standard
        for k in settingDataKeys {
            if let v = defaults.data(forKey: k) { snap.settings[k] = .data(v) }
        }

        // Sources + addons: copy the raw JSON files if present.
        snap.smbSharesJSON = readSupportFile("smb_shares.json")
        snap.addonsJSON = AddonInventoryRestorePolicy.sanitizedData(readSupportFile("addons.json"))
        // Live TV sources (with any usernames/passwords) go in full — the iCloud
        // snapshot lives only in the user's private iCloud. Credentials are held in
        // the Keychain, so write them back inline for the snapshot.
        snap.liveTVJSON = liveTVJSONWithCredentials(liveTVJSON())

        // Secrets from Keychain.
        let shareIDs = smbShareIDs(from: snap.smbSharesJSON)
        for account in secretAccounts(smbShareIDs: shareIDs) {
            if let value = keychain.get(account) {
                snap.secrets[account] = value
            }
        }

        // Device-only resets must not alter the shared automatic setup backup.
        // Preserve those categories from the previous mirror, or omit them if no
        // shared version exists. Local export remains an explicit separate action.
        let previous = loadSnapshotRecordFromCloud()?.snapshot
        snap = SettingsDataPolicy.preservingPausedCategories(in: snap, previous: previous,
            paused: Set(SettingsDataDomain.allCases.filter { CloudSync.shared.isPaused($0) }))

        // Persist to iCloud.
        if let data = try? JSONEncoder().encode(snap) {
            // Keep a full-size durable copy in the user's private iCloud Documents
            // container. KVS remains the fast cross-device signal/fallback.
            writeUbiquityBackup(data)
            // Write the stable production key plus a tiny marker recording the writer.
            CloudSync.shared.setData(data, forKey: BackupCompatibility.currentCloudKey)
            CloudSync.shared.setString(BackupOrigin.nova.rawValue,
                                       forKey: BackupCompatibility.writerCloudKey)
            CloudSync.shared.flush()
            lastBackupDate = snap.createdAt
            lastBackupOrigin = .nova
            NovaLog.sync.info("Created backup snapshot (\(snap.secrets.count) secrets)")
        }
    }

    // MARK: - Restore

    /// Whether a snapshot exists in iCloud that could be restored.
    func hasCloudSnapshot() -> Bool { cloudSummary != nil }

    /// Returns metadata about the available snapshot for confirmation UI.
    func availableSnapshotInfo() -> (date: Date, device: String, origin: BackupOrigin)? {
        guard let summary = cloudSummary else { return nil }
        return (summary.date, summary.device, summary.origin)
    }

    /// Applies a newer iCloud snapshot from the user's other devices silently on
    /// launch and foreground, so preferences, sources, and addons follow them across
    /// iPhone, iPad, and Apple TV. Secrets stay opt in. Applied at most once per
    /// snapshot per device. Returns true if anything was applied.
    @discardableResult
    func autoSyncOnLaunch() -> Bool {
        CloudSync.shared.pull()
        guard let snap = loadSnapshotFromCloud() else { return false }
        let defaults = UserDefaults.standard
        let stamp = Self.isoFormatter.string(from: snap.createdAt)
        if snap.deviceName == deviceName(), defaults.string(forKey: lastAutoSyncKey) == nil {
            defaults.set(stamp, forKey: lastAutoSyncKey)
            return false
        }
        if defaults.string(forKey: lastAutoSyncKey) == stamp { return false }
        let cloud = CloudSync.shared
        var bootstrap = snap
        bootstrap.settings = snap.settings.filter { key, _ in
            defaults.object(forKey: SettingsDataPolicy.localPreferenceKey(for: key)) == nil
                && cloud.object(forKey: SettingsDataPolicy.cloudPreferenceKey(for: key)) == nil
        }
        if readSupportFile("smb_shares.json") != nil || cloud.data(forKey: "cloud.smbShares") != nil {
            bootstrap.smbSharesJSON = nil
        }
        if readSupportFile("addons.json") != nil || cloud.data(forKey: "cloud.addons") != nil {
            bootstrap.addonsJSON = nil
        }
        if liveTVJSON() != nil || cloud.data(forKey: LiveTVSourceStore.cloudKey) != nil {
            bootstrap.liveTVJSON = nil
        } else {
            bootstrap.liveTVJSON = liveTVJSONStrippingCredentials(bootstrap.liveTVJSON)
        }
        let contents = availableContents(in: bootstrap).subtracting(.secrets)
        defaults.set(stamp, forKey: lastAutoSyncKey)
        guard !contents.isEmpty else { return false }
        cloud.withoutCloudWrites {
            apply(bootstrap, restoring: contents)
        }
        return true
    }

    /// Restores the selected categories from the iCloud snapshot onto this device.
    /// Returns true on success. By default everything is restored, including logins.
    @discardableResult
    func restoreFromCloud(restoring contents: BackupContents = .all) -> Bool {
        guard let snap = loadSnapshotFromCloud() else { return false }
        apply(snap, restoring: contents)
        // Mirror sources/addons to iCloud KVS as well, so other devices stay in sync.
        if contents.contains(.sources), let data = snap.smbSharesJSON {
            CloudSync.shared.setData(data, forKey: "cloud.smbShares")
        }
        if contents.contains(.sources), let data = snap.liveTVJSON {
            CloudSync.shared.setData(LiveTVSource.migratingCredentialsToKeychain(data),
                                     forKey: LiveTVSourceStore.cloudKey)
        }
        CloudSync.shared.flush()
        NovaLog.sync.info("Restored backup snapshot from \(snap.deviceName, privacy: .public)")
        return true
    }

    /// The categories available in the current iCloud snapshot, for the restore UI.
    func cloudSnapshotContents() -> BackupContents? {
        cloudSummary?.contents
    }

    /// What this device can currently export. Preferences and secrets are effectively
    /// always present; sources/addons only if the user has configured them.
    func currentDeviceContents() -> BackupContents {
        var c: BackupContents = [.preferences]
        if readSupportFile("smb_shares.json") != nil || liveTVJSON() != nil { c.insert(.sources) }
        if readSupportFile("addons.json") != nil { c.insert(.addons) }
        // Secrets are offerable if any credential exists in the Keychain.
        let shareIDs = smbShareIDs(from: readSupportFile("smb_shares.json"))
        if secretAccounts(smbShareIDs: shareIDs).contains(where: { keychain.get($0) != nil }) {
            c.insert(.secrets)
        }
        return c
    }

    // MARK: - Helpers

    private func loadSnapshotFromCloud() -> BackupSnapshot? {
        loadSnapshotRecordFromCloud().map { sanitizedForCurrentDeletionState($0.snapshot) }
    }

    /// Reads both the iCloud Documents mirror and the KVS fallback, preferring the
    /// newest valid snapshot. The document copy is not constrained by KVS's 1 MB cap.
    private func loadSnapshotRecordFromCloud() -> DecodedBackupSnapshot? { cloudRecord }

    private func loadKVSSnapshotRecord() -> DecodedBackupSnapshot? {
        let cloud = CloudSync.shared
        if let data = cloud.data(forKey: BackupCompatibility.currentCloudKey) {
            let recordedOrigin = cloud.string(forKey: BackupCompatibility.writerCloudKey)
                .flatMap(BackupOrigin.init(rawValue:))
            if let decoded = try? BackupCompatibility.decode(
                data,
                defaultOrigin: recordedOrigin ?? .imported
            ) {
                if recordedOrigin == nil {
                    cloud.setString(decoded.origin.rawValue,
                                    forKey: BackupCompatibility.writerCloudKey)
                }
                if decoded.wasNormalized,
                   let normalized = try? JSONEncoder().encode(decoded.snapshot) {
                    cloud.setData(normalized, forKey: BackupCompatibility.currentCloudKey)
                    cloud.flush()
                    NovaLog.sync.info("Normalized an imported iCloud snapshot")
                }
                return decoded
            }
        }
        return nil
    }

    /// Writes the setup document to iCloud Documents off the main thread, then
    /// refreshes the cached status so the UI reflects the new backup.
    private func writeUbiquityBackup(_ data: Data) {
        let id = ubiquityContainerIdentifier
        let name = ubiquityBackupName
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                BackupManager.writeUbiquityDocument(data, containerID: id, name: name)
            }.value
            switch outcome {
            case .written: NovaLog.sync.info("Updated iCloud Documents setup backup")
            case .unavailable:
                NovaLog.sync.warning("iCloud Documents container is unavailable; using KVS backup")
            case .failed(let message):
                NovaLog.sync.error("Could not write iCloud Documents backup: \(message)")
            }
            await self?.refreshCloudStatus()
        }
    }

    private func smbShareIDs(from json: Data?) -> [UUID] {
        guard let json,
              let shares = try? JSONDecoder().decode([SMBShare].self, from: json) else { return [] }
        return shares.map { $0.id }
    }

    /// The current Live TV source list as JSON, read straight from its iCloud KVS
    /// mirror (falling back to the local UserDefaults copy). Only user-added sources
    /// are worth moving; built-ins are re-seeded on every device anyway, but keeping
    /// them is harmless and keeps the blob self-contained.
    private func liveTVJSON() -> Data? {
        if let data = CloudSync.shared.data(forKey: LiveTVSourceStore.cloudKey) { return data }
        return UserDefaults.standard.data(forKey: "livetv.sources.v1")
    }

    /// Returns a copy of a Live TV source JSON blob with each source's Keychain-held
    /// username/password written back inline (the pre-Keychain backup format, which
    /// older app versions can also read). Used only when the backup includes secrets;
    /// restore moves them back into the Keychain.
    private func liveTVJSONWithCredentials(_ data: Data?) -> Data? {
        guard let data,
              let sources = try? JSONDecoder().decode([LiveTVSource].self, from: data) else { return data }
        let encoder = JSONEncoder()
        encoder.userInfo[LiveTVSource.includeCredentialsKey] = true
        return (try? encoder.encode(sources.map { $0.withKeychainCredentials() })) ?? data
    }

    /// Returns a copy of a Live TV source JSON blob with any embedded usernames and
    /// passwords removed, so the source list can travel without its logins when the
    /// user hasn't opted into including secrets.
    private func liveTVJSONStrippingCredentials(_ data: Data?) -> Data? {
        guard let data,
              var sources = try? JSONDecoder().decode([LiveTVSource].self, from: data) else { return data }
        for i in sources.indices {
            sources[i].username = nil
            sources[i].password = nil
        }
        return try? JSONEncoder().encode(sources)
    }

    private func supportURL(_ name: String) -> URL {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    private func readSupportFile(_ name: String) -> Data? {
        try? Data(contentsOf: supportURL(name))
    }

    private func writeSupportFile(_ name: String, _ data: Data) {
        try? data.write(to: supportURL(name), options: [.atomic])
    }

    private func deviceName() -> String {
        #if os(iOS)
        return UIDevice.current.name
        #elseif os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return "Apple TV"
        #endif
    }

    // MARK: - Household sync support

    /// The complete setup (including logins) for household sync, plus a fingerprint
    /// of its CONTENT that ignores the timestamp and device name, so "has anything
    /// actually changed on this device?" has a stable answer.
    func householdSnapshot() -> (data: Data, fingerprint: String)? {
        guard let data = buildSnapshotData(including: .all),
              var snap = (try? BackupCompatibility.decode(data))?.snapshot else { return nil }
        snap.createdAt = Date(timeIntervalSince1970: 0)
        snap.deviceName = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let canonical = try? encoder.encode(snap) else { return nil }
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        return (data, digest)
    }

    /// Applies a household snapshot (everything, including logins) to this device.
    func applyHouseholdSnapshot(_ data: Data) -> Bool {
        importSnapshotData(data, restoring: .all)
    }

    /// Keeps the three most recent local setups that a household sync replaced, so a
    /// simultaneous edit on two devices is never silently lost.
    func saveHouseholdConflictCopy(_ data: Data) {
        guard let snapshot = try? BackupCompatibility.decode(data).snapshot,
              let safe = try? JSONEncoder().encode(snapshot) else { return }
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = support.appendingPathComponent("HouseholdConflictCopies", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Self.isoFormatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? safe.write(to: dir.appendingPathComponent("Nova-local-\(stamp).nova"), options: [.atomic])
        let existing = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "nova" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for stale in existing.dropFirst(3) { try? fm.removeItem(at: stale) }
    }

    // MARK: - Export / Import (shareable file)

    /// Builds a snapshot of the current setup and writes it to a temporary .nova
    /// file suitable for sharing. The caller chooses which categories to include via
    /// `contents`. By default secrets are excluded so the file is safe to share; a
    /// household can opt to include secrets to move logins between trusted devices.
    func exportSnapshotFile(including contents: BackupContents = .safe) -> URL? {
        let createdAt = Date()
        guard let data = buildSnapshotData(including: contents, createdAt: createdAt) else { return nil }

        let stamp = Self.isoFormatter.string(from: createdAt)
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Nova-\(stamp).nova")
        do {
            try data.write(to: url, options: .atomic)
            NovaLog.sync.info("Exported snapshot file (secrets included: \(contents.contains(.secrets), privacy: .public))")
            return url
        } catch {
            NovaLog.sync.error("Failed to write snapshot export: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Builds the encoded snapshot blob for the chosen categories (the same content
    /// rules as the shareable file, including credential stripping when secrets are
    /// not opted in). Shared by file export and code sharing.
    private func buildSnapshotData(including contents: BackupContents, createdAt: Date = Date()) -> Data? {
        var snap = BackupSnapshot()
        snap.createdAt = createdAt
        snap.deviceName = deviceName()
        captureDeletionAcknowledgements(into: &snap)
        if contents.contains(.preferences) {
            captureAllSettings(into: &snap)
            // Shared setups use the existing hosted relay, even if their
            // sender prefers a personal sign-in on their own devices.
            snap.settings[NovaPortableAISettings.preferenceKey] = .string(AIProvider.worker.rawValue)

            let defaults = UserDefaults.standard
            for k in settingDataKeys {
                if let v = defaults.data(forKey: k) { snap.settings[k] = .data(v) }
            }
        }
        if contents.contains(.sources) {
            snap.smbSharesJSON = readSupportFile("smb_shares.json")
            let liveTV = liveTVJSON()
            snap.liveTVJSON = contents.contains(.secrets)
                ? liveTVJSONWithCredentials(liveTV)
                : liveTVJSONStrippingCredentials(liveTV)
        }
        if contents.contains(.addons) {
            snap.addonsJSON = AddonInventoryRestorePolicy.sanitizedData(readSupportFile("addons.json"))
        }
        if contents.contains(.secrets) {
            let shareIDs = smbShareIDs(from: snap.smbSharesJSON ?? readSupportFile("smb_shares.json"))
            for account in secretAccounts(smbShareIDs: shareIDs) {
                if let value = keychain.get(account) { snap.secrets[account] = value }
            }
        }
        return try? JSONEncoder().encode(snap)
    }

    // MARK: - Share via code (peer-to-peer, via the Worker)

    /// The result of creating a share code.
    struct ShareCodeResult {
        let code: String
        let expiresAt: Date?
    }

    private struct ShareCreateResponse: Decodable { let code: String; let expiresAt: String? }
    private struct ShareFetchResponse: Decodable { let snapshot: String; let contents: Int?; let enc: Bool? }

    /// Sharing is independent of anyone's AI mode, custom endpoint, and token.
    private var shareWorkerURL: URL? { NovaWorkerConfiguration.baseURL(NovaWorkerConfiguration.defaultBaseURL) }

    private func sendShareRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NovaShareNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    /// Code sharing does not need a configured AI service.
    var canShareViaCode: Bool { shareWorkerURL != nil }

    /// Uploads a snapshot (with the chosen categories) to the Worker and returns a
    /// short code another person can enter to restore it. Nil on failure.
    func createShareCode(including contents: BackupContents,
                         ttlDays: Int = 7) async -> ShareCodeResult? {
        guard let base = shareWorkerURL,
              let data = buildSnapshotData(including: contents) else { return nil }
        let url = NovaWorkerConfiguration.endpoint(base: base, path: NovaIdentifiers.WorkerPath.shareCreate)
        // Encrypt on-device (AES-GCM). The Worker only ever stores ciphertext; the
        // decryption key travels inside the share code, never to the server.
        let key = SymmetricKey(size: .bits256)
        guard let sealed = try? AES.GCM.seal(data, using: key), let combined = sealed.combined else {
            return nil
        }
        let payload: [String: Any] = [
            "snapshot": combined.base64EncodedString(),
            "contents": contents.rawValue,
            "enc": true,
            "ttlDays": ttlDays
        ]
        do {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            req.timeoutInterval = 30
            let (respData, response) = try await sendShareRequest(req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                NovaLog.sync.error("Share create failed (bad status)")
                return nil
            }
            let decoded = try JSONDecoder().decode(ShareCreateResponse.self, from: respData)
            let expires = decoded.expiresAt.flatMap { Self.isoFormatter.date(from: $0) }
            // Full share code = lookup code + "~" + base64(key). The "~" separator is
            // outside the base64 alphabet, and the lookup code is A-Z0-9 only.
            let keyB64 = key.withUnsafeBytes { Data($0) }.base64EncodedString()
            let fullCode = "\(decoded.code.uppercased())~\(keyB64)"
            NovaLog.sync.info("Created encrypted share code")
            return ShareCodeResult(code: fullCode, expiresAt: expires)
        } catch {
            NovaLog.sync.error("Share create error: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Fetches a shared snapshot by code from the Worker. Returns the raw snapshot
    /// Data (ready for contentsOfSnapshotData / importSnapshotData), or nil.
    func fetchSharedSnapshot(code: String) async -> Data? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = shareWorkerURL, trimmed.utf8.count <= 53 else { return nil }
        // Split "<lookup>~<base64 key>". Uppercase ONLY the lookup part (the key is
        // case-sensitive base64).
        let parts = trimmed.split(separator: "~", maxSplits: 1, omittingEmptySubsequences: false)
        guard let lookup = parts.first.map({ String($0).uppercased() }),
              lookup.range(of: "^[A-Z2-9]{8}$", options: .regularExpression) != nil else { return nil }
        let keyB64 = parts.count > 1 ? String(parts[1]) : nil
        if let keyB64, Data(base64Encoded: keyB64)?.count != 32 { return nil }
        let url = NovaWorkerConfiguration.endpoint(base: base, path: NovaIdentifiers.WorkerPath.shareFetch)
        do {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["code": lookup])
            req.timeoutInterval = 30
            let (respData, response) = try await sendShareRequest(req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                NovaLog.sync.error("Share fetch failed (bad status)")
                return nil
            }
            let decoded = try JSONDecoder().decode(ShareFetchResponse.self, from: respData)
            guard let blob = Data(base64Encoded: decoded.snapshot) else { return nil }
            // Encrypted payload: decrypt with the key from the code. If the key is
            // missing we can't recover it — fail rather than returning ciphertext.
            let plaintext: Data
            if decoded.enc == true {
                guard let keyB64, let keyData = Data(base64Encoded: keyB64),
                      let box = try? AES.GCM.SealedBox(combined: blob),
                      let plain = try? AES.GCM.open(box, using: SymmetricKey(data: keyData)) else {
                    NovaLog.sync.error("Share fetch: decryption failed (bad or missing key)")
                    return nil
                }
                plaintext = plain
            } else {
                plaintext = blob // legacy first-party code
            }
            guard let safe = try? BackupCompatibility.decode(plaintext).snapshot else { return nil }
            return try? JSONEncoder().encode(safe)
        } catch {
            NovaLog.sync.error("Share fetch error: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Inspects a snapshot file and returns which categories it actually contains, so
    /// the import UI can show only the relevant toggles.
    func contentsOfSnapshotFile(_ url: URL) -> BackupContents? {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? BackupCompatibility.decode(data, fileName: url.lastPathComponent) else {
            return nil
        }
        return availableContents(in: sanitizedForCurrentDeletionState(decoded.snapshot))
    }

    /// Downloads a snapshot from a URL (e.g. a link or one encoded in a QR code) and
    /// returns it as Data for inspection/import. Only http(s) URLs are fetched.
    func downloadSnapshot(from url: URL) async -> Data? {
        guard SettingsDataPolicy.validSnapshotURL(url.absoluteString) != nil else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            let limit = 10 * 1024 * 1024
            guard response.expectedContentLength <= Int64(limit) else { return nil }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < limit else { return nil }
                data.append(byte)
            }
            // Validate it actually decodes as a snapshot before handing it back.
            guard let safe = try? BackupCompatibility.decode(data, fileName: url.lastPathComponent).snapshot else {
                return nil
            }
            return try? JSONEncoder().encode(safe)
        } catch {
            NovaLog.sync.error("Snapshot download failed or was cancelled")
            return nil
        }
    }

    /// Returns which categories a raw snapshot blob contains.
    func contentsOfSnapshotData(_ data: Data) -> BackupContents? {
        guard let decoded = try? BackupCompatibility.decode(data) else { return nil }
        return availableContents(in: sanitizedForCurrentDeletionState(decoded.snapshot))
    }

    func snapshotPreview(_ data: Data) -> BackupSnapshot? {
        guard data.count <= 10 * 1024 * 1024,
              let decoded = try? BackupCompatibility.decode(data) else { return nil }
        return sanitizedForCurrentDeletionState(decoded.snapshot)
    }

    /// Deletion markers also apply to automatic/explicit backup restoration. An
    /// old setup backup must never silently reinstate a category the user cleared.
    private func sanitizedForCurrentDeletionState(_ original: BackupSnapshot) -> BackupSnapshot {
        let cloud = CloudSync.shared
        return SettingsDataPolicy.sanitizeSnapshot(original,
            deletedAt: Dictionary(uniqueKeysWithValues: SettingsDataDomain.allCases.map { ($0, cloud.deletionDate($0)) }),
            paused: Set(SettingsDataDomain.allCases.filter { cloud.isPaused($0) }))
    }

    private func captureDeletionAcknowledgements(into snapshot: inout BackupSnapshot) {
        snapshot.deletionAcknowledgements = Dictionary(uniqueKeysWithValues: SettingsDataDomain.allCases.map {
            ($0.rawValue, CloudSync.shared.acknowledgedDeletion($0))
        })
    }

    /// Remove deleted categories from both stored backup mirrors while preserving
    /// every unrelated category. Tombstones remain authoritative if a mirror is
    /// temporarily unavailable or an older device later sends its old backup.
    func redactDeletedCategoryFromCloudBackup(_ domain: SettingsDataDomain) {
        guard let record = loadSnapshotRecordFromCloud() else { return }
        var snapshot = record.snapshot
        if domain == .addons { snapshot.addonsJSON = nil }
        snapshot.settings = snapshot.settings.filter { SettingsDataPolicy.snapshotDomain(for: $0.key) != domain }
        snapshot.deletionAcknowledgements[domain.rawValue] = CloudSync.shared.deletionDate(domain)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        writeUbiquityBackup(data)
        CloudSync.shared.setData(data, forKey: BackupCompatibility.currentCloudKey)
        CloudSync.shared.flush()
    }

    /// Imports a snapshot from a raw blob (from a URL download or QR payload),
    /// applying only the selected categories.
    @discardableResult
    func importSnapshotData(_ data: Data, restoring contents: BackupContents = .all) -> Bool {
        guard let decoded = try? BackupCompatibility.decode(data) else {
            NovaLog.sync.error("Snapshot import failed: unreadable data")
            return false
        }
        apply(decoded.snapshot, restoring: contents)
        NovaLog.sync.info("Imported \(decoded.origin.displayName, privacy: .public) snapshot from data")
        return true
    }

    /// The categories present (non-empty) in a snapshot.
    private func availableContents(in snap: BackupSnapshot) -> BackupContents {
        var c: BackupContents = []
        if !snap.settings.isEmpty { c.insert(.preferences) }
        if snap.smbSharesJSON != nil || snap.liveTVJSON != nil { c.insert(.sources) }
        if snap.addonsJSON != nil { c.insert(.addons) }
        if !snap.secrets.isEmpty { c.insert(.secrets) }
        return c
    }

    /// Imports a snapshot file, applying only the categories the user selected. If the
    /// file includes secrets and the user opts in, passwords/keys are restored too.
    @discardableResult
    func importSnapshotFile(_ url: URL, restoring contents: BackupContents = .all) -> Bool {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url),
              let decoded = try? BackupCompatibility.decode(data, fileName: url.lastPathComponent) else {
            NovaLog.sync.error("Snapshot import failed: unreadable file")
            return false
        }
        apply(decoded.snapshot, restoring: contents)
        NovaLog.sync.info("Imported \(decoded.origin.displayName, privacy: .public) snapshot file")
        return true
    }

    /// Applies a snapshot's selected categories to this device.
    private func apply(_ snap: BackupSnapshot, restoring contents: BackupContents) {
        let snap = sanitizedForCurrentDeletionState(snap)
        let defaults = UserDefaults.standard
        if contents.contains(.preferences) {
            if let suggestion = NovaPortableAISettings.suggestedProvider(in: snap.settings) {
                if suggestion == AISearchService.provider.rawValue {
                    defaults.removeObject(forKey: NovaPortableAISettings.preferenceKey)
                } else {
                    defaults.set(suggestion, forKey: NovaPortableAISettings.preferenceKey)
                }
            }
            // Imported AI intent stays a suggestion. Do not mirror it through KVS,
            // modify Safe Mode, or overwrite the active provider/configuration.
            for (k, v) in snap.settings {
                guard SettingsDataPolicy.domain(for: k) == .preferences else { continue }
                let localKey = SettingsDataPolicy.localPreferenceKey(for: k)
                let cloudKey = k == "stream.history.v1" ? StreamHistoryStore.cloudKey
                    : SettingsDataPolicy.cloudPreferenceKey(for: k)
                switch v {
                case .bool(let b):   defaults.set(b, forKey: localKey); CloudSync.shared.setBool(b, forKey: cloudKey)
                case .string(let s): defaults.set(s, forKey: localKey); CloudSync.shared.setString(s, forKey: cloudKey)
                case .double(let d):
                    guard d.isFinite else { continue }
                    defaults.set(d, forKey: localKey); CloudSync.shared.setDouble(d, forKey: cloudKey)
                case .data(let d):
                    if k == "settings.pinnedCollections", let pins = try? JSONDecoder().decode([String].self, from: d) {
                        defaults.set(pins, forKey: localKey)
                    } else { defaults.set(d, forKey: localKey) }
                    CloudSync.shared.setData(d, forKey: cloudKey)
                }
            }
        }
        if contents.contains(.sources), let smb = snap.smbSharesJSON {
            writeSupportFile("smb_shares.json", smb)
        }
        if contents.contains(.sources), let liveTV = snap.liveTVJSON {
            // Restore Live TV both locally and to its iCloud mirror so the store
            // and every other device converge on it. Any inline credentials from
            // the backup go to the Keychain, never to UserDefaults/iCloud KVS.
            let sanitized = LiveTVSource.migratingCredentialsToKeychain(liveTV)
            UserDefaults.standard.set(sanitized, forKey: "livetv.sources.v1")
            CloudSync.shared.setData(sanitized, forKey: LiveTVSourceStore.cloudKey)
        }
        if contents.contains(.addons),
           let safe = AddonInventoryRestorePolicy.sanitizedData(snap.addonsJSON),
           let list = try? JSONDecoder().decode([InstalledAddon].self, from: safe) {
            writeSupportFile("addons.json", safe)
            CloudSync.shared.setData(safe, forKey: "cloud.addons")
            CloudSync.shared.setBool(list.isEmpty, forKey: "cloud.addons.explicitEmpty.v1")
        }
        if contents.contains(.secrets) {
            for (account, value) in snap.secrets where NovaPortableAISettings.allowsBackupSecret(account) {
                try? keychain.set(value, for: account)
            }
        }
        CloudSync.shared.flush()

        // Tell the running stores to reload the freshly-restored data. Everything
        // above only touched disk/Keychain/iCloud; the live objects still hold what
        // they loaded at launch until they hear this.
        NotificationCenter.default.post(
            name: .novaBackupRestored,
            object: nil,
            userInfo: ["contents": contents.rawValue]
        )
    }
}
