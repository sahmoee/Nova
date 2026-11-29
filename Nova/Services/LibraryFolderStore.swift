//
//  LibraryFolderStore.swift
//  Nova
//

import Foundation
import Combine
import CryptoKit

struct LibraryFolder: Identifiable, Codable, Hashable {
    var id: UUID
    var shareID: UUID
    var displayName: String
    var path: String
    var lastScanned: Date?
    var lastAddedCount: Int

    init(id: UUID = UUID(), shareID: UUID, displayName: String, path: String,
         lastScanned: Date? = nil, lastAddedCount: Int = 0) {
        self.id = id; self.shareID = shareID; self.displayName = displayName
        self.path = path; self.lastScanned = lastScanned; self.lastAddedCount = lastAddedCount
    }
}

/// A separate iCloud record per folder avoids overwriting unrelated folders
/// when two devices add or remove different locations while disconnected.
enum LibraryFolderMirror {
    static let prefix = "cloud.libraryFolders.v1."

    static func normalize(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.isEmpty ? "" : "/" + parts.joined(separator: "/")
    }

    static func key(shareID: UUID, path: String) -> String {
        let identity = shareID.uuidString + normalize(path)
        let digest = SHA256.hash(data: Data(identity.utf8))
        return prefix + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func key(for folder: LibraryFolder) -> String {
        key(shareID: folder.shareID, path: folder.path)
    }

    // Never send per-device scan state to another device.
    static func definition(_ folder: LibraryFolder) -> LibraryFolder {
        LibraryFolder(id: folder.id, shareID: folder.shareID,
                      displayName: folder.displayName, path: normalize(folder.path))
    }

    // Keep an explicit marker so a device running an older build can't
    // republish its local-only copy when it eventually updates.
    static let removed = Data([0])

    static func merging(_ data: Data, key: String, into folders: inout [LibraryFolder]) {
        if data == removed {
            folders.removeAll { Self.key(for: $0) == key }
            return
        }
        guard let definition = try? JSONDecoder().decode(LibraryFolder.self, from: data),
              Self.key(for: definition) == key else { return }
        let matching = folders.first { Self.key(for: $0) == key }
        var value = Self.definition(definition)
        value.lastScanned = matching?.lastScanned
        value.lastAddedCount = matching?.lastAddedCount ?? 0
        folders.removeAll { Self.key(for: $0) == key }
        folders.append(value)
    }
}

@MainActor
final class LibraryFolderStore: ObservableObject {
    @Published private(set) var folders: [LibraryFolder] = []
    @Published var scanningFolderID: UUID?
    @Published var scanStatus: String?

    private let defaultsKey = "library.folders.v1"
    private let defaults = UserDefaults.standard
    private let maxDepth = 4
    private var cloudChanges: AnyCancellable?

    init() {
        load()
        mergeFromCloud(CloudSync.shared.storedKeys)
        cloudChanges = CloudSync.shared.externalChange
            .receive(on: RunLoop.main)
            .sink { [weak self] keys in self?.mergeFromCloud(Array(keys)) }
    }

    private func mergeFromCloud(_ keys: [String]) {
        var merged = folders
        for key in keys.sorted() where key.hasPrefix(LibraryFolderMirror.prefix) {
            guard let data = CloudSync.shared.data(forKey: key) else { continue }
            LibraryFolderMirror.merging(data, key: key, into: &merged)
        }
        if merged != folders { folders = merged; persist() }
    }

    private func publish(_ folder: LibraryFolder) {
        if let data = try? JSONEncoder().encode(LibraryFolderMirror.definition(folder)) {
            CloudSync.shared.setData(data, forKey: LibraryFolderMirror.key(for: folder))
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([LibraryFolder].self, from: data) else { return }
        folders = decoded
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(folders) { defaults.set(data, forKey: defaultsKey) }
    }

    func addFolder(shareID: UUID, displayName: String, path: String) -> LibraryFolder {
        let normalized = LibraryFolderMirror.normalize(path)
        let key = LibraryFolderMirror.key(shareID: shareID, path: normalized)
        if let existing = folders.first(where: { LibraryFolderMirror.key(for: $0) == key }) {
            publish(existing)
            return existing
        }
        let folder = LibraryFolder(shareID: shareID, displayName: displayName, path: normalized)
        folders.append(folder); persist(); publish(folder)
        return folder
    }

    func removeFolder(_ folder: LibraryFolder) {
        let key = LibraryFolderMirror.key(for: folder)
        folders.removeAll { LibraryFolderMirror.key(for: $0) == key }
        persist()
        CloudSync.shared.setData(LibraryFolderMirror.removed, forKey: key)
    }

    func loadShares() -> [SMBShare] {
        SMBSharesModel.shared.shares
    }

    var availableShares: [SMBShare] { loadShares() }

    private var pendingScanAttempt: [UUID: Date] = [:]

    /// iCloud syncs the folder definition, not private files or a device-local URL.
    /// First-open indexing creates the playable entries on the receiving device.
    func scanNewFolders(using env: AppEnvironment) async {
        for folder in folders where folder.lastScanned == nil {
            guard scanningFolderID == nil, !Task.isCancelled else { return }
            guard Date().timeIntervalSince(pendingScanAttempt[folder.id] ?? .distantPast) >= 30 else { continue }
            guard loadShares().contains(where: { $0.id == folder.shareID }) else { continue }
            pendingScanAttempt[folder.id] = Date()
            await rescan(folder, using: env)
        }
    }

    @discardableResult
    func rescan(_ folder: LibraryFolder, using env: AppEnvironment) async -> Int {
        guard scanningFolderID == nil else { return 0 }
        guard let share = loadShares().first(where: { $0.id == folder.shareID }) else {
            scanStatus = "This folder's share is no longer configured."; return 0
        }
        scanningFolderID = folder.id
        scanStatus = "Connecting…"
        defer { scanningFolderID = nil; scanStatus = nil }
        do { try await env.smb.connect(to: share) }
        catch { scanStatus = "Couldn't connect to \(share.displayName)."; return 0 }

        let root = folder.path.isEmpty ? "/" : folder.path
        guard let rootEntries = try? await env.smb.listDirectory(root) else {
            scanStatus = "Couldn't open \(folder.displayName)."; return 0
        }
        var videos: [RemoteFileItem] = []
        await walk(path: root, depth: 0, env: env, into: &videos, entries: rootEntries)

        let existingByPath = Dictionary(env.library.items.compactMap { item -> (String, MediaItem)? in
            guard item.sourceType == .smb, item.metadata.smbShareID == folder.shareID,
                  let path = item.metadata.smbPath else { return nil }
            return (LibraryFolderMirror.normalize(path), item)
        }, uniquingKeysWith: { first, _ in first })
        var additions: [MediaItem] = []
        var refreshes: [MediaItem] = []
        var artwork: [(URL, Int)] = []
        for (index, file) in videos.enumerated() {
            guard !Task.isCancelled else { return 0 }
            scanStatus = "Indexing \(index + 1) of \(videos.count)…"
            let existing = existingByPath[LibraryFolderMirror.normalize(file.path)]
            if let item = try? await makeItem(for: file, shareID: folder.shareID, existing: existing, env: env) {
                if existing == nil { additions.append(item) }
                else { refreshes.append(item) }
                if let poster = item.posterURL { artwork.append((poster, 700)) }
                if let backdrop = item.backdropURL, backdrop != item.posterURL { artwork.append((backdrop, 1600)) }
            }
        }
        guard let idx = folders.firstIndex(where: { $0.id == folder.id }) else { return 0 }
        // Coalesce hundreds of files into two writes while retaining current user state.
        let current = Dictionary(env.library.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        env.library.update(contentsOf: refreshes.compactMap { incoming in
            guard var latest = current[incoming.id] else { return nil }
            latest.playbackURL = incoming.playbackURL
            if latest.posterURL == nil { latest.posterURL = incoming.posterURL }
            if latest.backdropURL == nil { latest.backdropURL = incoming.backdropURL }
            if latest.contentID == nil { latest.contentID = incoming.contentID }
            return latest
        })
        env.library.add(contentsOf: additions)
        folders[idx].lastScanned = Date()
        folders[idx].lastAddedCount = additions.count
        persist()
        ImageLoader.shared.warmLibraryArtwork(artwork)
        return additions.count
    }

    @discardableResult
    func rescanAll(using env: AppEnvironment) async -> Int {
        var total = 0
        for folder in folders { total += await rescan(folder, using: env) }
        return total
    }

    private func walk(path: String, depth: Int, env: AppEnvironment, into videos: inout [RemoteFileItem],
                      entries preloaded: [RemoteFileItem]? = nil) async {
        guard depth <= maxDepth else { return }
        scanStatus = "Scanning \(path)…"
        let entries: [RemoteFileItem]
        if let preloaded { entries = preloaded }
        else { entries = (try? await env.smb.listDirectory(path)) ?? [] }
        for entry in entries {
            if entry.isDirectory {
                await walk(path: entry.path, depth: depth + 1, env: env, into: &videos)
            } else if VideoFileDetector.isVideoFile(entry.name) {
                videos.append(entry)
            }
        }
    }

    private func makeItem(for file: RemoteFileItem, shareID: UUID, existing: MediaItem?,
                          env: AppEnvironment) async throws -> MediaItem {
        let url = try await env.smb.streamURL(for: file)
        var meta = MetadataParser.parse(filename: file.name, fileSize: file.size)
        meta.smbShareID = shareID
        meta.smbPath = file.path
        let title = MetadataParser.cleanTitle(from: file.name)
        var item = existing ?? MediaItem(title: title, sourceType: .smb,
                                         playbackURL: url, legalAccessConfirmed: true, metadata: meta)
        item.playbackURL = url
        if item.posterURL == nil, env.tmdb.hasKey {
            let query = MetadataParser.smbArtworkLookup(from: title, year: meta.year)
            let identity = MetadataParser.smbArtworkIdentity(query)
            let results: [CatalogItem]
            if meta.season != nil { results = (try? await env.tmdb.searchShows(query)) ?? [] }
            else { results = (try? await env.tmdb.searchMovies(query)) ?? [] }
            // Do not assign a wrong remake or a loosely related result just to
            // fill a blank. Leave uncertain entries available without a poster.
            if !identity.isEmpty, let match = results.first(where: {
                $0.posterURL != nil && MetadataParser.smbArtworkIdentity($0.title) == identity
                    && (meta.year == nil || meta.year == $0.year)
            }) {
                item.posterURL = match.posterURL
                item.backdropURL = match.backdropURL ?? match.posterURL
                if item.contentID == nil { item.contentID = match.contentID }
            }
        }
        return item
    }
}
