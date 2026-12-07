//
//  LibraryStore.swift
//  Nova
//
//  Owns the unified media library. Persists to a local Codable JSON file in
//  Application Support. (SwiftData can replace this later behind the same API.)
//
//  Marked @MainActor because it publishes UI state.
//

import Foundation
import Combine

@MainActor
final class LibraryStore: ObservableObject {

    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var collections: [MediaCollection] = []
    @Published private(set) var lastPersistenceError: String?

    private let defaults: UserDefaults
    private let fileURL: URL
    private let collectionsURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var durableItems: [MediaItem] = []
    var playbackDidPersist: ((MediaItem) -> Void)?
    var libraryDidReceiveCloud: (() -> Void)?
    var libraryRecordsDidPersist: (() -> Void)?
    var usesRecordLibrary = false
    var usesRecordPlayback = false
    /// Uptime of the last widget refresh caused by a playback checkpoint.
    private var lastProgressWidgetRefresh: TimeInterval = -.greatestFiniteMagnitude
    private var libraryNeedsRecovery = false
    #if os(iOS)
    var allowsWatchEdits: Bool { !libraryNeedsRecovery }
    #endif
    private var collectionsNeedRecovery = false
    @Published private var homeDismissals: [String: TimeInterval] = [:]
    private let homeDismissalsKey = "nova.home.upNextDismissals"

    // iCloud sync. The library is mirrored to iCloud KVS so favorites, watch
    // progress, and saved items follow the user across iPhone, iPad, and Apple TV.
    private let cloudKey = PrefKey.cloudLibrary
    private let cloudRevisionKey = PrefKey.cloudLibraryRevision
    private var cancellables = Set<AnyCancellable>()
    /// Guards against echoing a remote change straight back to iCloud.
    private var applyingRemoteChange = false

    init(filename: String = "library.json", directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let support = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
        // Ensure the directory exists.
        try? FileManager.default.createDirectory(
            at: support, withIntermediateDirectories: true
        )
        self.fileURL = support.appendingPathComponent(filename)
        self.collectionsURL = support.appendingPathComponent("collections.json")

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        homeDismissals = defaults.dictionary(forKey: homeDismissalsKey) as? [String: TimeInterval] ?? [:]
        load()
        loadCollections()
        startCloudSync()
        loadQueue()
    }

    // MARK: - iCloud sync

    private func startCloudSync() {
        // Adopt a newer cloud copy at launch (e.g. changes made on another device
        // while this one was closed).
        mergeFromCloudIfNewer()

        // React to live changes pushed from other devices.
        CloudSync.shared.externalChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] keys in
                guard let self else { return }
                if keys.contains(self.cloudKey) || keys.contains(self.cloudRevisionKey)
                    || keys.contains(SettingsDataDomain.library.deletionKey)
                    || keys.contains(SettingsDataDomain.history.deletionKey) {
                    self.mergeFromCloudIfNewer()
                }
                if keys.contains(self.collectionsCloudKey) {
                    self.receiveCloudCollections()
                }
                if keys.contains(self.queueDefaultsKey) {
                    self.receiveCloudQueue()
                }
            }
            .store(in: &cancellables)
    }

    /// Loads the library from iCloud if its revision is newer than what we last saw,
    /// then publishes it. Uses a monotonically increasing revision so the most recent
    /// write wins and devices converge.
    @discardableResult
    private func mergeFromCloudIfNewer(force: Bool = false) -> Bool {
        applySettingsDeletions()
        // Progress lives inside the library payload. A device-only history reset
        // must suspend both directions until the user explicitly resumes sync.
        guard !usesRecordLibrary, !CloudSync.shared.isPaused(.history), (!libraryNeedsRecovery || force) else { return false }
        guard let data = CloudSync.shared.data(forKey: cloudKey),
              data.count <= LibraryFilePolicy.maximumLibraryBytes,
              var decoded = try? decoder.decode([MediaItem].self, from: data) else { return false }
        let reconciledPlayback: Bool
        if usesRecordPlayback {
            copyPlayback(from: durableItems, into: &decoded)
            reconciledPlayback = false
        } else {
            reconciledPlayback = !force && mergeNewerPlayback(from: durableItems, into: &decoded)
        }
        applyCloudHistoryCutoff(to: &decoded)

        let cloudRev = CloudSync.shared.double(forKey: cloudRevisionKey) ?? 0
        let localRev = defaults.double(forKey: cloudRevisionKey)
        // Only adopt if the cloud copy is at least as new, and actually differs.
        // FIX: the "actually differs" half was never enforced, so every KVS
        // notification republished the whole library (invalidating all observing
        // views) and rewrote the local file even when nothing changed.
        guard cloudRev.isFinite, cloudRev >= 0, (force || cloudRev >= localRev) else { return false }
        guard decoded != items || force else {
            if reconciledPlayback { pushToCloud() }
            return false
        }
        // Publish a remote snapshot only after it is durable locally. Cancel the
        // pending local echo before accepting its revision.
        do {
            try LibraryFilePolicy.write(try encoder.encode(decoded), to: fileURL,
                                        maximumBytes: LibraryFilePolicy.maximumLibraryBytes)
        } catch {
            lastPersistenceError = error.localizedDescription
            return false
        }
        cloudPushTask?.cancel()
        libraryNeedsRecovery = false
        lastPersistenceError = nil

        applyingRemoteChange = true
        items = decoded
        durableItems = decoded
        defaults.set(cloudRev, forKey: cloudRevisionKey)
        applyingRemoteChange = false
        if reconciledPlayback { pushToCloud() }
        libraryDidReceiveCloud?()
        SpotlightIndexer.reindex(items)
        writeWidgetSnapshot()
        return true
    }

    /// Pushes the current library to iCloud with a fresh revision stamp.
    private var cloudPushTask: Task<Void, Never>?

    /// Debounced: a burst of mutations (bulk tag, merge, import) collapses into a
    /// single iCloud write ~0.6s after the last change. Local persistence is
    /// unaffected — persistLocalOnly() still runs immediately on every mutation.
    private func pushToCloud() {
        guard !applyingRemoteChange else { return }
        cloudPushTask?.cancel()
        cloudPushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.pushToCloudNow()
        }
    }

    private func pushToCloudNow(replacingPlayback: Bool = false) {
        guard !usesRecordLibrary, !applyingRemoteChange, !libraryNeedsRecovery, !CloudSync.shared.isPaused(.history) else { return }
        var mirror = items
        let legacy = CloudSync.shared.data(forKey: cloudKey)
            .flatMap { $0.count <= LibraryFilePolicy.maximumLibraryBytes
                ? try? decoder.decode([MediaItem].self, from: $0) : nil } ?? []
        if usesRecordPlayback {
            copyPlayback(from: legacy, into: &mirror)
        } else if !replacingPlayback, mergeNewerPlayback(from: legacy, into: &mirror) {
            // A checkpoint may have landed remotely before we received its KVS notification.
            applyCloudHistoryCutoff(to: &mirror)
            if mirror != items {
                items = mirror
                guard persistLocalOnly(notifyPlayback: false) else {
                    items = durableItems
                    return
                }
                writeWidgetSnapshot()
            }
        }
        guard let data = try? encoder.encode(mirror) else { return }
        // Skip if the payload exceeds iCloud KVS's per-value limit (~1MB); the local
        // file still holds everything, we just can't mirror an oversized library.
        guard data.count < 900_000 else {
            NovaLog.sync.error("Library too large to sync to iCloud (\(data.count) bytes)")
            return
        }
        let knownRevisions = [defaults.double(forKey: cloudRevisionKey),
                              CloudSync.shared.double(forKey: cloudRevisionKey) ?? 0]
        let latestKnown = knownRevisions.filter { $0.isFinite && $0 >= 0 }.max() ?? 0
        let rev = max(Date().timeIntervalSince1970, latestKnown.nextUp)
        guard rev.isFinite else { return }
        defaults.set(rev, forKey: cloudRevisionKey)
        CloudSync.shared.setData(data, forKey: cloudKey)
        CloudSync.shared.setDouble(rev, forKey: cloudRevisionKey)
        CloudSync.shared.flush()
    }

    private func copyPlayback(from source: [MediaItem], into destination: inout [MediaItem]) {
        let playback = Dictionary(source.map { ($0.contentKey, $0) }, uniquingKeysWith: { first, _ in first })
        for index in destination.indices {
            let saved = playback[destination[index].contentKey]
            destination[index].lastPlayedPosition = saved?.lastPlayedPosition ?? 0
            destination[index].lastPlayedDate = saved?.lastPlayedDate
            destination[index].manualWatchedAt = saved?.manualWatchedAt
            if destination[index].isLegacyAmbiguousPlayback && saved?.isLegacyAmbiguousPlayback != true {
                destination[index].duration = nil
            }
            destination[index].isLegacyAmbiguousPlayback = saved?.isLegacyAmbiguousPlayback ?? false
            destination[index].playbackRevision = saved?.playbackRevision
            if let duration = saved?.duration { destination[index].duration = duration }
        }
    }

    /// Keep snapshot membership/metadata and reconcile only existing titles by watch-state revision.
    private func mergeNewerPlayback(from source: [MediaItem], into target: inout [MediaItem]) -> Bool {
        let byKey = Dictionary(source.map { ($0.contentKey, $0) }, uniquingKeysWith: {
            $0.playbackFreshness >= $1.playbackFreshness ? $0 : $1
        })
        let cutoff = CloudSync.shared.deletionDate(.history)
        var changed = false
        for index in target.indices {
            guard let saved = byKey[target[index].contentKey],
                  saved.playbackFreshness > max(cutoff, target[index].playbackFreshness) else { continue }
            target[index].lastPlayedPosition = saved.lastPlayedPosition
            target[index].lastPlayedDate = saved.lastPlayedDate
            target[index].manualWatchedAt = saved.manualWatchedAt
            if target[index].isLegacyAmbiguousPlayback && !saved.isLegacyAmbiguousPlayback {
                target[index].duration = nil
            }
            target[index].isLegacyAmbiguousPlayback = saved.isLegacyAmbiguousPlayback
            target[index].playbackRevision = saved.playbackRevision
            if let duration = saved.duration { target[index].duration = duration }
            changed = true
        }
        return changed
    }

    private func applyCloudHistoryCutoff(to rows: inout [MediaItem]) {
        let cutoff = CloudSync.shared.deletionDate(.history)
        guard cutoff > 0 else { return }
        for index in rows.indices where rows[index].playbackFreshness <= cutoff {
            rows[index].clearWatchState()
            rows[index].playbackRevision = nil
        }
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            items = []
            return
        }
        do {
            let data = try LibraryFilePolicy.read(fileURL, maximumBytes: LibraryFilePolicy.maximumLibraryBytes)
            let decoded = try decoder.decode([MediaItem].self, from: data)
            // One-time cleanup: collapse duplicates (same content saved multiple
            // times before dedup-by-contentKey existed), keeping the first.
            var seen = Set<String>()
            var deduped: [MediaItem] = []
            for item in decoded where seen.insert(item.contentKey).inserted {
                deduped.append(item)
            }
            // Remove the old seeded sample items (Google sample-video bucket) that the
            // user never favorited or started watching, so the library isn't filled
            // with placeholder rows that have no real artwork.
            let cleaned = deduped.filter { item in
                let isSample = item.playbackURL.absoluteString.contains("gtv-videos-bucket")
                let engaged = item.isFavorite || item.lastPlayedPosition > 0 || item.lastPlayedDate != nil
                    || item.manualWatchedAt != nil
                return !(isSample && !engaged)
            }
            items = cleaned
            durableItems = cleaned
            if cleaned.count != decoded.count { persist() }
            // Index the freshly loaded library into Spotlight (no-op on tvOS).
            SpotlightIndexer.reindex(items)
            // Seed the widget snapshot on launch (no-op effect on tvOS).
            writeWidgetSnapshot()
        } catch {
            // Keep unreadable user data intact; ordinary mutations must never
            // overwrite it with the empty recovery view.
            libraryNeedsRecovery = true
            lastPersistenceError = error.localizedDescription
            items = []
        }
    }

    // MARK: - Collections

    private let collectionsCloudKey = PrefKey.cloudCollections

    private func loadCollections() {
        if FileManager.default.fileExists(atPath: collectionsURL.path) {
            do {
                let data = try LibraryFilePolicy.read(collectionsURL, maximumBytes: LibraryFilePolicy.maximumCollectionsBytes)
                collections = try decoder.decode([MediaCollection].self, from: data)
            } catch {
                collectionsNeedRecovery = true
                lastPersistenceError = error.localizedDescription
            }
            return
        }
        receiveCloudCollections()
    }

    private func receiveCloudCollections() {
        guard !usesRecordLibrary, !CloudSync.shared.isPaused(.library),
              let json = CloudSync.shared.string(forKey: collectionsCloudKey),
              let data = json.data(using: .utf8), data.count <= LibraryFilePolicy.maximumCollectionsBytes,
              let decoded = try? decoder.decode([MediaCollection].self, from: data),
              decoded != collections else { return }
        _ = persistCollections(decoded, publishToCloud: false)
    }

    @discardableResult
    private func persistCollections(_ candidate: [MediaCollection]? = nil, publishToCloud: Bool = true) -> Bool {
        do {
            guard !collectionsNeedRecovery else { throw LibraryFilePolicy.Failure.recoveryRequired }
            let value = candidate ?? collections
            let data = try encoder.encode(value)
            try LibraryFilePolicy.write(data, to: collectionsURL, maximumBytes: LibraryFilePolicy.maximumCollectionsBytes)
            if value != collections { collections = value }
            if publishToCloud {
                libraryRecordsDidPersist?()
                if !usesRecordLibrary, let json = String(data: data, encoding: .utf8) {
                    CloudSync.shared.setString(json, forKey: collectionsCloudKey)
                }
            }
            if !libraryNeedsRecovery { lastPersistenceError = nil }
            return true
        } catch {
            lastPersistenceError = error.localizedDescription
            return false
        }
    }

    /// Save ordered catalog items through the durable library path, without
    /// replacing a known media source or watch history with catalog metadata.
    func saveBuiltCollection(name: String, items proposed: [MediaItem]) -> MediaCollection? {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(96))
        let keys = LibraryMutationPolicy.unique(proposed.map(\.contentKey))
        guard !trimmed.isEmpty, !keys.isEmpty else { return nil }
        func numbered(_ suffix: Int) -> String { suffix == 1 ? trimmed : "\(trimmed) (\(suffix))" }
        var suffix = 1
        while let existing = collections.first(where: { $0.name.caseInsensitiveCompare(numbered(suffix)) == .orderedSame }) {
            if existing.contentKeys == keys { return existing }
            suffix += 1
        }
        let collection = MediaCollection(name: numbered(suffix), contentKeys: keys)
        let known = Set(items.map(\.contentKey))
        let candidate = LibraryMutationPolicy.adding(proposed.filter { !known.contains($0.contentKey) }, to: items)
        guard Set(keys).isSubset(of: Set(candidate.map(\.contentKey))) else { return nil }
        return commitLibraryChange(candidate, collections: collections + [collection], queue: queueIDs) ? collection : nil
    }

    /// Creates a new empty collection and returns it.
    @discardableResult
    func createCollection(name: String, systemImage: String = "rectangle.stack") -> MediaCollection? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let collection = MediaCollection(name: name, systemImage: systemImage)
        return persistCollections(collections + [collection]) ? collection : nil
    }

    func renameCollection(_ id: UUID, to name: String) {
        guard let idx = collections.firstIndex(where: { $0.id == id }) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, collections[idx].name != name else { return }
        var candidate = collections
        candidate[idx].name = name
        _ = persistCollections(candidate)
    }

    func deleteCollection(_ id: UUID) {
        let candidate = collections.filter { $0.id != id }
        guard candidate != collections else { return }
        _ = persistCollections(candidate)
    }

    /// Adds an item to a collection (no-op if already present).
    func addToCollection(_ collectionID: UUID, item: MediaItem) {
        guard let idx = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        if !collections[idx].contentKeys.contains(item.contentKey) {
            var candidate = collections
            candidate[idx].contentKeys.append(item.contentKey)
            _ = persistCollections(candidate)
        }
    }

    /// Bulk counterpart used by list imports. It preserves collection order while
    /// collapsing duplicates, and persists once regardless of list size.
    func addToCollection(_ collectionID: UUID, items newItems: [MediaItem]) {
        guard let idx = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        var candidate = collections
        var seen = Set(candidate[idx].contentKeys)
        var changed = false
        for item in newItems where seen.insert(item.contentKey).inserted {
            candidate[idx].contentKeys.append(item.contentKey)
            changed = true
        }
        if changed { _ = persistCollections(candidate) }
    }

    func removeFromCollection(_ collectionID: UUID, contentKey: String) {
        guard let idx = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        var candidate = collections
        candidate[idx].contentKeys.removeAll { $0 == contentKey }
        guard candidate != collections else { return }
        _ = persistCollections(candidate)
    }

    /// Whether an item is in a given collection.
    func isInCollection(_ collectionID: UUID, item: MediaItem) -> Bool {
        collections.first(where: { $0.id == collectionID })?
            .contentKeys.contains(item.contentKey) ?? false
    }

    /// The library items that belong to a collection, in collection order.
    func items(in collection: MediaCollection) -> [MediaItem] {
        LibraryMutationPolicy.orderedValues(keys: collection.contentKeys, values: items, key: \.contentKey)
    }

    // MARK: - Persistence

    private func persist() {
        guard persistLocalOnly() else {
            cloudPushTask?.cancel()
            if items != durableItems { items = durableItems }
            return
        }
        pushToCloud()
        // Keep iOS Spotlight in sync with the current library (no-op on tvOS).
        SpotlightIndexer.reindex(items)
        // Refresh the widget snapshot (iOS widgets read this; harmless on tvOS).
        writeWidgetSnapshot()
    }

    /// Builds and stores the compact snapshot the iOS widget reads from the shared
    /// App Group container, and asks WidgetKit to refresh.
    func writeWidgetSnapshot() {
        #if !os(macOS)
        func entry(_ item: MediaItem) -> WidgetEntry {
            let isShow = item.contentID?.type == .series
            let subtitle: String
            if let ep = item.episode {
                subtitle = "S\(ep.season) E\(ep.number)"
            } else {
                var parts = [isShow ? "Show" : "Movie"]
                if let y = item.metadata.year { parts.append(String(y)) }
                subtitle = parts.joined(separator: " · ")
            }
            let key = item.contentID?.stableKey ?? item.contentKey
            let link = "nova://\(isShow ? "show" : "movie")/\(key)"
            return WidgetEntry(
                id: item.contentKey,
                title: item.seriesTitle ?? item.title,
                subtitle: subtitle,
                posterURLString: item.posterURL?.absoluteString,
                progress: item.progressFraction,
                deepLink: link
            )
        }
        let snapshot = WidgetSnapshot(
            continueWatching: continueWatching.prefix(8).map(entry),
            recentlyAdded: recentlyAdded.prefix(8).map(entry),
            updated: Date()
        )
        #if os(tvOS)
        guard let optedInProfile = UserDefaults.standard.string(forKey: TopShelfPolicy.optInKey),
              !optedInProfile.isEmpty else { TopShelfStorage.publish(nil); return }
        let profiles = ViewingProfileStore.shared
        if TopShelfPolicy.canPublish(optedIn: optedInProfile == profiles.activeProfile.id.uuidString,
                                     guest: SettingsStore.isGuestModeOnThisTV,
                                     profileCount: profiles.profiles.count,
                                     kids: profiles.profiles.first?.isKidsProfile != false) {
            TopShelfStorage.publish(snapshot)
        } else {
            TopShelfStorage.disable()
        }
        #else
        WidgetShared.write(snapshot)
        WidgetRefresher.reload()
        #endif
        #endif
    }

    /// Writes only the local file, without touching iCloud (used when applying a
    /// change that came *from* iCloud, to avoid an echo).
    @discardableResult
    private func persistLocalOnly(notifyPlayback: Bool = true) -> Bool {
        do {
            guard !libraryNeedsRecovery else { throw LibraryFilePolicy.Failure.recoveryRequired }
            let previous = durableItems
            var candidate = items
            if notifyPlayback {
                let oldByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let now = Date().timeIntervalSince1970
                for index in candidate.indices {
                    guard let old = oldByID[candidate[index].id],
                          candidate[index].hasDifferentWatchState(from: old) else { continue }
                    candidate[index].playbackRevision = max(now, old.playbackFreshness.nextUp)
                }
            }
            let data = try encoder.encode(candidate)
            try LibraryFilePolicy.write(data, to: fileURL, maximumBytes: LibraryFilePolicy.maximumLibraryBytes)
            if candidate != items { items = candidate }
            durableItems = candidate
            if notifyPlayback {
                notifyPlaybackChanges(since: previous)
                libraryRecordsDidPersist?()
            }
            if !collectionsNeedRecovery { lastPersistenceError = nil }
            return true
        } catch {
            lastPersistenceError = error.localizedDescription
            return false
        }
    }

    private func notifyPlaybackChanges(since previous: [MediaItem]) {
        guard let playbackDidPersist else { return }
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in items where item.sourceType != .liveTV {
            if let prior = old[item.id] {
                guard item.hasDifferentWatchState(from: prior) else { continue }
            } else {
                guard item.lastPlayedDate != nil || item.manualWatchedAt != nil else { continue }
            }
            playbackDidPersist(item)
        }
    }

    func cloudLibraryRecords() -> [CloudLibraryRecord] {
        let portable = items.compactMap { item -> MediaItem? in
            guard var content = item.contentID,
                  content.imdb != nil || content.tmdb != nil || content.trakt != nil else { return nil }
            content.addonItemID = nil
            var copy = item
            copy.contentID = content
            copy.playbackURL = content.catalogPlaceholderURL
            copy.sourceType = .addon
            copy.posterURL = nil
            copy.backdropURL = nil
            // Artwork overrides are device-local, like the artwork URLs themselves.
            copy.editedFields = nil
            copy.metadata = MediaMetadata(year: item.metadata.year)
            copy.subtitles = []
            copy.alternateSources = []
            copy.clearWatchState()
            copy.playbackRevision = nil
            copy.duration = nil
            copy.isLegacyAmbiguousPlayback = false
            copy.legalAccessConfirmed = false
            return copy
        }
        let byID = Dictionary(portable.map { ($0.id, $0.contentKey) }, uniquingKeysWith: { first, _ in first })
        let keys = Set(byID.values)
        var records: [CloudLibraryRecord] = []
        for var item in portable {
            records.append(.favorite(item.contentKey, item.isFavorite))
            item.isFavorite = false
            records.append(.item(item.contentKey, item))
        }
        for collection in collections {
            records.append(.collection(collection.id, .init(name: collection.name, systemImage: collection.systemImage,
                                                            createdDate: collection.createdDate)))
            for (index, key) in collection.contentKeys.enumerated() where keys.contains(key) {
                records.append(.membership(collection.id, key, index))
            }
        }
        for (index, id) in queueIDs.enumerated() {
            if let key = byID[id] { records.append(.watchlist(key, index)) }
        }
        return records
    }

    func applyCloudLibraryRecords(_ records: [CloudLibraryRecord]) {
        guard !libraryNeedsRecovery, !collectionsNeedRecovery, !CloudSync.shared.isPaused(.library) else { return }
        var candidate = items
        var headers = Dictionary(collections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var favorites: [String: Bool] = [:]
        var membership: [UUID: [(key: String, order: Int?)]] = [:]
        var watchlist: [(key: String, order: Int?)] = []
        for record in records {
            switch record {
            case .item(let key, let value):
                if let value, value.contentKey == key {
                    if let index = candidate.firstIndex(where: { $0.contentKey == key }) {
                        candidate[index].isHidden = value.isHidden
                        candidate[index].tags = value.tags
                    } else {
                        candidate.append(value)
                    }
                } else if value == nil {
                    candidate.removeAll { $0.contentKey == key }
                }
            case .favorite(let key, let value):
                favorites[key] = value ?? false
            case .collection(let id, let header):
                if let header {
                    headers[id] = MediaCollection(id: id, name: header.name, systemImage: header.systemImage,
                                                  contentKeys: headers[id]?.contentKeys ?? [], createdDate: header.createdDate)
                } else {
                    headers.removeValue(forKey: id)
                }
            case .membership(let id, let key, let order):
                membership[id, default: []].append((key, order))
            case .watchlist(let key, let order):
                watchlist.append((key, order))
            }
        }
        for index in candidate.indices {
            if let favorite = favorites[candidate[index].contentKey] { candidate[index].isFavorite = favorite }
        }
        for (id, members) in membership {
            guard var collection = headers[id] else { continue }
            let managed = Set(members.map(\.key))
            collection.contentKeys = orderedCloudKeys(members) + collection.contentKeys.filter { !managed.contains($0) }
            headers[id] = collection
        }
        let byKey = Dictionary(candidate.map { ($0.contentKey, $0.id) }, uniquingKeysWith: { first, _ in first })
        let managedIDs = Set(watchlist.compactMap { byKey[$0.key] })
        let retainedIDs = Set(byKey.values)
        let queue = LibraryMutationPolicy.unique(orderedCloudKeys(watchlist).compactMap { byKey[$0] }
            + queueIDs.filter { retainedIDs.contains($0) && !managedIDs.contains($0) })
        let nextCollections = headers.values.sorted { ($0.createdDate, $0.id.uuidString) < ($1.createdDate, $1.id.uuidString) }

        if candidate != items {
            items = candidate
            guard persistLocalOnly(notifyPlayback: false) else { items = durableItems; return }
            SpotlightIndexer.reindex(items)
            writeWidgetSnapshot()
        }
        if nextCollections != collections { _ = persistCollections(nextCollections, publishToCloud: false) }
        if queue != queueIDs, let data = try? Coders.encoder.encode(queue) {
            defaults.set(data, forKey: queueDefaultsKey)
            queueIDs = queue
        }
    }

    private func orderedCloudKeys(_ values: [(key: String, order: Int?)]) -> [String] {
        values.compactMap { value in value.order.map { (key: value.key, order: $0) } }
            .sorted { ($0.order, $0.key) < ($1.order, $1.key) }
            .map(\.key)
    }

    // MARK: - CRUD

    func add(_ item: MediaItem) {
        merge(item)
        persist()
    }

    /// Imports a list with one local/iCloud publication instead of rewriting the
    /// library for every title. `merge` retains the same durable watch state as add().
    func add(contentsOf newItems: [MediaItem]) {
        guard !newItems.isEmpty else { return }
        let candidate = LibraryMutationPolicy.adding(newItems, to: items)
        guard candidate != items else { return }
        items = candidate
        persist()
    }

    /// Atomically replaces the portion of the index owned by one media server.
    /// User state survives through `merge`, while titles removed from that server
    /// disappear without touching SMB, direct-link, addon, or other-server rows.
    @discardableResult
    func reconcileMediaServer(_ newItems: [MediaItem], connectionID: UUID) -> Bool {
        guard newItems.allSatisfy({ $0.metadata.mediaServerID == connectionID && $0.metadata.mediaServerItemID?.isEmpty == false }) else { return false }
        guard !libraryNeedsRecovery else {
            lastPersistenceError = LibraryFilePolicy.Failure.recoveryRequired.localizedDescription
            return false
        }
        let result = LibraryMutationPolicy.reconcile(newItems, existing: items, connectionID: connectionID)
        guard result.items != items else { return true }
        let remapped = LibraryMutationPolicy.remapping(collections, keys: result.renamedKeys)
        return commitLibraryChange(result.items, collections: remapped, queue: queueIDs)
    }

    /// Bridge references before replacing the independent files. On failure, keep
    /// the old published state and restore the original references where writable.
    private func commitLibraryChange(_ candidate: [MediaItem], collections nextCollections: [MediaCollection], queue nextQueue: [UUID]) -> Bool {
        guard !libraryNeedsRecovery else {
            lastPersistenceError = LibraryFilePolicy.Failure.recoveryRequired.localizedDescription
            return false
        }
        let oldCollections = collections, oldQueue = queueIDs
        let nextByID = Dictionary(nextCollections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var bridge = collections
        for index in bridge.indices {
            if let next = nextByID[bridge[index].id] {
                bridge[index].contentKeys = LibraryMutationPolicy.unique(bridge[index].contentKeys + next.contentKeys)
            }
        }
        if nextCollections != collections {
            // Even an unchanged bridge must be writable before records disappear.
            guard persistCollections(bridge) else { return false }
        }
        let queueBridge = LibraryMutationPolicy.unique(queueIDs + nextQueue)
        if queueBridge != queueIDs { queueIDs = queueBridge; persistQueue() }
        do {
            try LibraryFilePolicy.write(try encoder.encode(candidate), to: fileURL,
                                        maximumBytes: LibraryFilePolicy.maximumLibraryBytes)
        } catch {
            cloudPushTask?.cancel()
            if collections != oldCollections { _ = persistCollections(oldCollections) }
            if queueIDs != oldQueue { queueIDs = oldQueue; persistQueue() }
            lastPersistenceError = error.localizedDescription
            return false
        }
        items = candidate
        durableItems = candidate
        if nextQueue != queueIDs { queueIDs = nextQueue; persistQueue() }
        let referencesSaved = nextCollections == collections || persistCollections(nextCollections)
        if referencesSaved && !collectionsNeedRecovery { lastPersistenceError = nil }
        libraryRecordsDidPersist?()
        pushToCloud()
        SpotlightIndexer.reindex(items)
        writeWidgetSnapshot()
        return referencesSaved
    }

    private func merge(_ item: MediaItem) {
        if let idx = items.firstIndex(where: { LibraryMutationPolicy.safeMergeKey($0) == LibraryMutationPolicy.safeMergeKey(item) }) {
            let updated = LibraryMutationPolicy.merged(item, preserving: items[idx])
            if updated != items[idx] { items[idx] = updated }
        } else {
            items.insert(item, at: 0)
        }
    }

    func update(_ item: MediaItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard items[idx] != item else { return }
        items[idx] = item
        persist()
    }

    /// Playback checkpoints change only position, date and duration. They commit to
    /// disk and mirror to iCloud exactly like `update(_:)`, but skip the Spotlight
    /// reindex (titles are unchanged) and refresh widgets at most once a minute unless
    /// the caller asks for an immediate refresh (pause, stop, completion).
    func updateProgress(_ item: MediaItem, immediate: Bool, publishToCloud: Bool = true) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard items[idx] != item else { return }
        items[idx] = item
        guard persistLocalOnly(notifyPlayback: publishToCloud) else {
            cloudPushTask?.cancel()
            if items != durableItems { items = durableItems }
            return
        }
        if publishToCloud && !usesRecordPlayback {
            // A pause or stop can be followed by suspension before the debounce fires.
            if immediate {
                cloudPushTask?.cancel()
                pushToCloudNow()
            } else {
                pushToCloud()
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if immediate || now - lastProgressWidgetRefresh >= 60 {
            lastProgressWidgetRefresh = now
            writeWidgetSnapshot()
        }
    }

    /// Batch variant of `update(_:)`: applies every changed item in one pass and
    /// persists (disk write, iCloud push, Spotlight reindex, widget snapshot)
    /// exactly once, instead of once per item. Items not in the library, or
    /// identical to the stored copy, are ignored. Returns the number applied.
    @discardableResult
    func update(contentsOf updatedItems: [MediaItem]) -> Int {
        guard !updatedItems.isEmpty else { return 0 }
        var candidate = items
        var indexByID: [UUID: Int] = [:]
        for (idx, existing) in candidate.enumerated() where indexByID[existing.id] == nil {
            indexByID[existing.id] = idx
        }
        var applied = 0
        for item in updatedItems {
            guard let idx = indexByID[item.id], candidate[idx] != item else { continue }
            candidate[idx] = item
            applied += 1
        }
        guard applied > 0 else { return 0 }
        items = candidate
        persist()
        return applied
    }

    func remove(_ item: MediaItem) {
        items.removeAll { $0.id == item.id }
        persist()
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        persist()
    }

    func toggleFavorite(_ item: MediaItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].isFavorite.toggle()
        persist()
    }

    // MARK: - Tags, hiding, subtitle offset (Batch B/C)

    /// Hide or unhide an item from the main library view.
    func toggleHidden(_ item: MediaItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].isHidden.toggle()
        persist()
    }

    func setHidden(_ hidden: Bool, for ids: Set<UUID>) {
        var candidate = items
        for index in candidate.indices where ids.contains(candidate[index].id) { candidate[index].isHidden = hidden }
        guard candidate != items else { return }
        items = candidate
        persist()
    }

    /// Add a tag (case-insensitive de-dupe) to an item.
    func addTag(_ tag: String, to item: MediaItem) {
        guard let clean = LibraryMutationPolicy.normalizedTag(tag), let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        if !items[idx].tags.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            items[idx].tags.append(clean)
            persist()
        }
    }

    func removeTag(_ tag: String, from item: MediaItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].tags.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame }
        persist()
    }

    /// Apply a tag to many items at once (bulk edit).
    func addTag(_ tag: String, to ids: Set<UUID>) {
        guard let clean = LibraryMutationPolicy.normalizedTag(tag) else { return }
        var candidate = items
        for index in candidate.indices where ids.contains(candidate[index].id)
            && !candidate[index].tags.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            candidate[index].tags.append(clean)
        }
        guard candidate != items else { return }
        items = candidate
        persist()
    }

    /// Every distinct tag used across the library, sorted.
    var allTags: [String] {
        var set = Set<String>()
        var ordered: [String] = []
        for item in items {
            for tag in item.tags where !set.contains(tag.lowercased()) {
                set.insert(tag.lowercased()); ordered.append(tag)
            }
        }
        return ordered.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Remember a subtitle timing offset (seconds) for an item.
    func setSubtitleOffset(_ offset: Double, for item: MediaItem) {
        guard offset.isFinite, let idx = items.firstIndex(where: { $0.id == item.id }),
              items[idx].subtitleOffset != offset else { return }
        items[idx].subtitleOffset = offset
        persist()
    }

    /// Bulk favorite/unfavorite.
    func setFavorite(_ favorite: Bool, for ids: Set<UUID>) {
        var candidate = items
        for index in candidate.indices where ids.contains(candidate[index].id) { candidate[index].isFavorite = favorite }
        guard candidate != items else { return }
        items = candidate
        persist()
    }

    /// Bulk remove.
    func remove(ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        persist()
    }

    func clearAll() {
        items.removeAll()
        persist()
    }

    /// Explicit Settings resets are local writes. Cloud deletion is represented
    /// separately by a tombstone, never by an ambiguous empty merge.
    func applySettingsDeletions() {
        let cloud = CloudSync.shared
        if cloud.consumeDeletion(.library, consumer: ".library") {
            cloudPushTask?.cancel()
            libraryNeedsRecovery = false
            collectionsNeedRecovery = false
            items = []
            collections = []
            queueIDs = []
            homeDismissals = [:]
            defaults.removeObject(forKey: homeDismissalsKey)
            var saved = persistLocalOnly(notifyPlayback: false)
            do { try encoder.encode(collections).write(to: collectionsURL, options: .atomic) }
            catch { saved = false; lastPersistenceError = error.localizedDescription }
            if !saved { cloud.retryDeletion(.library, consumer: ".library") }
            defaults.set(try? encoder.encode(queueIDs), forKey: queueDefaultsKey)
            SpotlightIndexer.clear()
            writeWidgetSnapshot()
        }
        if cloud.consumeDeletion(.history, consumer: ".library") {
            cloudPushTask?.cancel()
            for index in items.indices {
                items[index].clearWatchState()
                items[index].playbackRevision = nil
            }
            homeDismissals = [:]
            defaults.removeObject(forKey: homeDismissalsKey)
            if !persistLocalOnly(notifyPlayback: false) { cloud.retryDeletion(.history, consumer: ".library") }
            writeWidgetSnapshot()
        }
    }

    func pushSettingsDataToCloud() {
        guard persistLocalOnly() else { return }
        CloudSync.shared.resumeSync(.library)
        CloudSync.shared.resumeSync(.history)
        pushToCloudNow(replacingPlayback: true)
        persistCollections()
        persistQueue()
    }

    func pullSettingsDataFromCloud() {
        CloudSync.shared.resumeSync(.library, pulling: true)
        CloudSync.shared.resumeSync(.history, pulling: true)
        // This is an explicit replacement request, including queue and collections.
        guard mergeFromCloudIfNewer(force: true) else { return }
        if let data = CloudSync.shared.data(forKey: queueDefaultsKey),
           let decoded = try? decoder.decode([UUID].self, from: data) {
            queueIDs = LibraryMutationPolicy.unique(decoded)
            defaults.set(try? encoder.encode(queueIDs), forKey: queueDefaultsKey)
        }
        if let string = CloudSync.shared.string(forKey: collectionsCloudKey),
           let data = string.data(using: .utf8),
           let decoded = try? decoder.decode([MediaCollection].self, from: data) {
            let wasBlocked = collectionsNeedRecovery
            collectionsNeedRecovery = false
            if !persistCollections(decoded, publishToCloud: false) { collectionsNeedRecovery = wasBlocked }
        }
    }

    func redactCloudWatchHistory() {
        guard let data = CloudSync.shared.rawMirrorData(forKey: cloudKey),
              var shared = try? decoder.decode([MediaItem].self, from: data) else { return }
        for index in shared.indices {
            shared[index].clearWatchState()
            if shared[index].isLegacyAmbiguousPlayback {
                shared[index].duration = nil
                shared[index].isLegacyAmbiguousPlayback = false
            }
            shared[index].playbackRevision = nil
        }
        if let redacted = try? encoder.encode(shared) {
            CloudSync.shared.replaceMirrorAfterDeletion(redacted, forKey: cloudKey)
        }
    }

    /// Resets only watch progress across the whole library.
    func clearWatchHistory() {
        for idx in items.indices {
            items[idx].clearWatchState()
        }
        persist()
    }

    /// Removes a single item from Continue Watching by resetting its progress.
    func clearProgress(for id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].clearWatchState()
        persist()
    }

    /// Clears everything from Continue Watching at once.
    func clearContinueWatching() {
        for idx in items.indices where items[idx].hasResumePoint {
            items[idx].clearWatchState()
        }
        persist()
    }

    /// Marks an item watched without fabricating a playback position or date.
    func markWatched(_ item: MediaItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].manualWatchedAt = Date()
        // Queue means "plan to watch" — once watched, it leaves the queue.
        if queueIDs.contains(items[idx].id) {
            queueIDs.removeAll { $0 == items[idx].id }
            persistQueue()
        }
        persist()
    }

    /// Marks an item as unwatched (clears progress and last-played date).
    func markUnwatched(_ item: MediaItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].clearWatchState()
        persist()
    }

    /// Bulk watched/unwatched with one persist, using the same rules as the single-item
    /// actions (including leaving the queue once watched).
    func setWatched(_ watched: Bool, for ids: Set<UUID>) {
        var candidate = items
        let now = Date()
        for index in candidate.indices where ids.contains(candidate[index].id) {
            if watched {
                candidate[index].manualWatchedAt = now
            } else {
                candidate[index].clearWatchState()
            }
        }
        guard candidate != items else { return }
        items = candidate
        if watched, queueIDs.contains(where: ids.contains) {
            queueIDs.removeAll { ids.contains($0) }
            persistQueue()
        }
        persist()
    }

    // MARK: - Watchlist Queue
    //
    // A dedicated "I plan to watch this" list, separate from Favorites ("I like
    // this"). Stored as an ordered list of item IDs, persisted locally and synced
    // via iCloud KVS so the queue follows the user across iPhone, iPad, and tvOS.

    @Published private(set) var queueIDs: [UUID] = []

    private var queueDefaultsKey: String { PrefKey.libraryQueue }

    /// Loads the queue from local storage (called from init via loadQueue()).
    func loadQueue() {
        if let data = defaults.data(forKey: queueDefaultsKey),
           let ids = try? Coders.decoder.decode([UUID].self, from: data) {
            queueIDs = LibraryMutationPolicy.unique(ids)
            return // A deliberately empty local queue must not resurrect an old cloud copy.
        }
        receiveCloudQueue()
    }

    private func receiveCloudQueue() {
        guard !usesRecordLibrary, !CloudSync.shared.isPaused(.library),
              let data = CloudSync.shared.data(forKey: queueDefaultsKey),
              let ids = try? Coders.decoder.decode([UUID].self, from: data) else { return }
        let uniqueIDs = LibraryMutationPolicy.unique(ids)
        guard let encoded = try? Coders.encoder.encode(uniqueIDs) else { return }
        defaults.set(encoded, forKey: queueDefaultsKey)
        if uniqueIDs != queueIDs { queueIDs = uniqueIDs }
    }

    private func persistQueue() {
        if let data = try? Coders.encoder.encode(queueIDs) {
            defaults.set(data, forKey: queueDefaultsKey)
            libraryRecordsDidPersist?()
            if !usesRecordLibrary { CloudSync.shared.setData(data, forKey: queueDefaultsKey) }
        }
    }

    /// Whether an item is currently in the queue.
    func isQueued(_ item: MediaItem) -> Bool { queueIDs.contains(item.id) }

    /// Adds an item to the end of the queue (no duplicates).
    func addToQueue(_ item: MediaItem) {
        showOnHomeAgain([item.contentKey])
        guard !queueIDs.contains(item.id) else { return }
        queueIDs.append(item.id)
        persistQueue()
    }

    func removeFromQueue(_ item: MediaItem) {
        removeFromQueue(ids: [item.id])
    }

    /// Resolve edit-list offsets against the rendered rows first, then perform one mutation.
    func removeFromQueue(ids: Set<UUID>) {
        guard queueIDs.contains(where: ids.contains) else { return }
        queueIDs.removeAll(where: ids.contains)
        persistQueue()
    }

    /// Dismiss the combined Home row without deleting the resume point or watch history.
    /// A later checkpoint or explicitly adding it back to the queue shows it again.
    func dismissFromHomeUpNext(_ item: MediaItem) {
        homeDismissals[item.contentKey] = max(Date().timeIntervalSince1970, item.playbackFreshness)
        defaults.set(homeDismissals, forKey: homeDismissalsKey)
        removeFromQueue(item)
    }

    func isDismissedFromHomeUpNext(_ item: MediaItem) -> Bool {
        guard let dismissedAt = homeDismissals[item.contentKey] else { return false }
        return item.playbackFreshness <= dismissedAt
    }

    private func showOnHomeAgain(_ keys: [String]) {
        var changed = false
        for key in keys {
            if homeDismissals.removeValue(forKey: key) != nil { changed = true }
        }
        if changed { defaults.set(homeDismissals, forKey: homeDismissalsKey) }
    }

    /// Adds many items at once, keeping their order and skipping ones already queued.
    func addToQueue(ids: [UUID]) {
        let known = Dictionary(items.map { ($0.id, $0.contentKey) }, uniquingKeysWith: { first, _ in first })
        showOnHomeAgain(ids.compactMap { known[$0] })
        let additions = ids.filter { known[$0] != nil && !queueIDs.contains($0) }
        guard !additions.isEmpty else { return }
        queueIDs = LibraryMutationPolicy.unique(queueIDs + additions)
        persistQueue()
    }

    /// Moves a queued item to the front ("Play Next").
    func moveToFrontOfQueue(_ item: MediaItem) {
        guard let index = queueIDs.firstIndex(of: item.id), index > 0 else { return }
        queueIDs.remove(at: index)
        queueIDs.insert(item.id, at: 0)
        persistQueue()
    }

    func clearQueue() {
        guard !queueIDs.isEmpty else { return }
        queueIDs = []
        persistQueue()
    }

    /// The exact queued library rows in order (no series collapsing), for management UI.
    var queuedEntries: [MediaItem] {
        LibraryMutationPolicy.orderedValues(keys: queueIDs, values: items, key: \.id)
    }

    /// Reorder the displayed IDs in their occupied slots. Unresolved IDs are preserved;
    /// a stale gesture must not move a different title after a sync refresh.
    func moveQueueRows(_ displayedIDs: [UUID], from source: IndexSet, to destination: Int) {
        let visibleIDs = Set(displayedIDs)
        guard visibleIDs.count == displayedIDs.count,
              queueIDs.filter(visibleIDs.contains) == displayedIDs,
              let order = LibraryMutationPolicy.moving(displayedIDs, from: source, to: destination),
              order != displayedIDs else { return }
        var next = order.makeIterator()
        queueIDs = queueIDs.map { visibleIDs.contains($0) ? (next.next() ?? $0) : $0 }
        persistQueue()
    }

    /// Reorders the queue (list-style move).
    func moveInQueue(from source: IndexSet, to destination: Int) {
        guard let candidate = LibraryMutationPolicy.moving(queueIDs, from: source, to: destination),
              candidate != queueIDs else { return }
        queueIDs = candidate
        persistQueue()
    }

    /// The queued items in order, skipping any that were removed from the library.
    var queuedItems: [MediaItem] {
        collapseToShow(LibraryMutationPolicy.orderedValues(keys: queueIDs, values: items, key: \.id))
    }

    /// The next thing to watch tonight: the first queued item, preferring one that is
    /// already in progress so an unfinished pick surfaces first.
    var upNextInQueue: MediaItem? {
        queuedItems.first(where: { $0.hasResumePoint }) ?? queuedItems.first
    }

    /// Items that have been watched or partially played, most recent first — powers a
    /// "Recently Watched" rail.
    var recentlyWatched: [MediaItem] {
        collapseToShow(
            items
                .filter { $0.lastPlayedDate != nil }
                .sorted { ($0.lastPlayedDate ?? .distantPast) > ($1.lastPlayedDate ?? .distantPast) }
        )
    }
}
// MARK: - Duplicate detection & merge

extension LibraryStore {

    /// A group of library items that appear to be the same title from different
    /// sources (matched by shared imdb/tmdb id, or by normalized title + year).
    struct DuplicateGroup: Identifiable {
        var id: UUID { items.map(\.id).min(by: { $0.uuidString < $1.uuidString }) ?? UUID() }
        let items: [MediaItem]
        var title: String { items.first?.title ?? "" }
    }

    /// Finds groups of likely-duplicate items. Only movies/standalone titles are
    /// grouped (episodes are matched precisely by contentKey already). A group needs
    /// at least two items.
    func duplicateGroups() -> [DuplicateGroup] {
        // Only consider non-episode items (episodes dedupe exactly by contentKey).
        let candidates = items.filter { $0.episode == nil }
        var buckets: [String: [MediaItem]] = [:]
        for item in candidates {
            buckets[duplicateKey(for: item), default: []].append(item)
        }
        return buckets.values
            .filter { $0.count > 1 }
            .map { DuplicateGroup(items: $0.sorted { $0.addedDate < $1.addedDate }) }
            .sorted { $0.title.lowercased() < $1.title.lowercased() }
    }

    /// A stable identity key for duplicate review; title/year guesses are excluded.
    private func duplicateKey(for item: MediaItem) -> String {
        LibraryMutationPolicy.duplicateKey(item)
    }

    /// Merges a duplicate group into a single item: keeps the most-complete record
    /// (most progress / has artwork), unions favorite status and the furthest watch
    /// progress, repoints any collections to the survivor, and removes the rest.
    func mergeDuplicates(_ group: DuplicateGroup) {
        let requested = Set(group.items.map(\.id))
        let current = items.filter { requested.contains($0.id) }
        guard current.count > 1, Set(current.map { duplicateKey(for: $0) }).count == 1 else { return }
        let group = DuplicateGroup(items: current)
        // Choose a survivor: prefer one with a contentID, then artwork, then most progress.
        let survivor = group.items.max { a, b in
            score(a) < score(b)
        } ?? group.items[0]

        guard let sIdx = items.firstIndex(where: { $0.id == survivor.id }) else { return }

        // Merge state from the others into the survivor.
        var merged = items[sIdx]
        for other in group.items where other.id != survivor.id {
            merged.isFavorite = merged.isFavorite || other.isFavorite
            merged.legalAccessConfirmed = merged.legalAccessConfirmed || other.legalAccessConfirmed
            merged.tags = LibraryMutationPolicy.unique(merged.tags + other.tags)
            let sources = merged.alternateSources + [LibraryMutationPolicy.location(other)] + other.alternateSources
            var seenSources: Set<String> = [LibraryMutationPolicy.location(merged).identity]
            merged.alternateSources = sources.filter { seenSources.insert($0.identity).inserted }
            if other.lastPlayedPosition > merged.lastPlayedPosition {
                merged.lastPlayedPosition = other.lastPlayedPosition
                merged.lastPlayedDate = other.lastPlayedDate ?? merged.lastPlayedDate
                merged.isLegacyAmbiguousPlayback = other.isLegacyAmbiguousPlayback
            }
            if let manual = other.manualWatchedAt, manual > (merged.manualWatchedAt ?? .distantPast) {
                merged.manualWatchedAt = manual
            }
            if merged.duration == nil { merged.duration = other.duration }
            if merged.posterURL == nil, merged.editedFields?.contains(.poster) != true { merged.posterURL = other.posterURL }
            if merged.backdropURL == nil, merged.editedFields?.contains(.backdrop) != true { merged.backdropURL = other.backdropURL }
            merged.addedDate = min(merged.addedDate, other.addedDate)
        }
        let removeIDs = Set(group.items.filter { $0.id != survivor.id }.map(\.id))
        let removedKeys = Dictionary(group.items.filter { $0.id != survivor.id }.map { ($0.contentKey, merged.contentKey) }, uniquingKeysWith: { first, _ in first })
        let remappedCollections = LibraryMutationPolicy.remapping(collections, keys: removedKeys)
        let remappedQueue = LibraryMutationPolicy.unique(queueIDs.map { removeIDs.contains($0) ? merged.id : $0 })
        var candidate = items
        candidate[sIdx] = merged
        candidate.removeAll { removeIDs.contains($0.id) }
        _ = commitLibraryChange(candidate, collections: remappedCollections, queue: remappedQueue)
    }

    /// Merges every detected duplicate group at once.
    func mergeAllDuplicates() {
        for group in duplicateGroups() { mergeDuplicates(group) }
    }

    /// Completeness score for choosing a merge survivor.
    private func score(_ item: MediaItem) -> Int {
        var s = 0
        if item.contentID != nil { s += 100 }
        if item.posterURL != nil { s += 20 }
        if item.lastPlayedPosition > 0 { s += 10 }
        if item.isFavorite { s += 5 }
        return s
    }
}

// MARK: - Queries (used by Home/Library rows)

extension LibraryStore {

    /// The only media eligible for app-level hero placement. In-progress titles
    /// lead, followed by recently played/watched titles. Keeping this rule here
    /// prevents individual screens from quietly falling back to favorites,
    /// recently-added catalog items, recommendations, or bundled hero artwork.
    var viewingHistoryHeroItems: [MediaItem] {
        var seen = Set<String>()
        return (continueWatching + recentlyWatched)
            .filter { !$0.isHidden }
            .filter { seen.insert($0.contentKey).inserted }
            .prefix(10)
            .map { $0 }
    }

    var favorites: [MediaItem] {
        collapseToShow(items.filter { $0.isFavorite })
    }

    var continueWatching: [MediaItem] {
        // Collapse to one entry per show: the most recently played in-progress episode
        // represents the whole series, so a show isn't listed once per episode.
        collapseToShow(
            items
                .filter { $0.hasResumePoint }
                .sorted { ($0.lastPlayedDate ?? .distantPast) > ($1.lastPlayedDate ?? .distantPast) }
        )
    }

    var recentlyAdded: [MediaItem] {
        collapseToShow(items.sorted { $0.addedDate > $1.addedDate })
    }

    /// Collapses episodes so each series appears once (its most recent episode
    /// represents the whole show), while movies and non-episodic items stay
    /// individual. Used by Home rows so a show isn't listed once per episode.
    func collapseToShow(_ input: [MediaItem]) -> [MediaItem] {
        var showSlots: [String: Int] = [:]
        var result: [MediaItem] = []
        for item in input {
            if item.isSeries {
                let showKey = LibraryMutationPolicy.visibleIdentity(item)
                if let slot = showSlots[showKey] {
                    if prefersAsSeriesRepresentative(item, over: result[slot]) {
                        result[slot] = item
                    }
                } else {
                    showSlots[showKey] = result.count
                    result.append(item)
                }
            } else {
                result.append(item)
            }
        }
        return result
    }

    /// A series is represented by the episode the user watched most recently. When
    /// neither episode has playback history, keep the newest added/highest numbered
    /// episode as a stable fallback. This rule is shared by every library-derived row.
    private func prefersAsSeriesRepresentative(_ candidate: MediaItem, over current: MediaItem) -> Bool {
        let candidatePlayed = candidate.lastPlayedDate ?? .distantPast
        let currentPlayed = current.lastPlayedDate ?? .distantPast
        if candidatePlayed != currentPlayed { return candidatePlayed > currentPlayed }
        if candidate.addedDate != current.addedDate { return candidate.addedDate > current.addedDate }
        let cSeason = candidate.episode?.season ?? 0
        let oSeason = current.episode?.season ?? 0
        if cSeason != oSeason { return cSeason > oSeason }
        return (candidate.episode?.number ?? 0) > (current.episode?.number ?? 0)
    }

    /// The library grid's entries: standalone movies as-is, but episodes collapsed so
    /// each series shows a single entry (represented by its most recently added
    /// episode) instead of one card per episode or per season. The individual episodes
    /// live under the show on its detail screen. Sorted by most recently added.
    var libraryEntries: [MediaItem] {
        let sorted = items.sorted {
            ($0.lastPlayedDate ?? $0.addedDate) > ($1.lastPlayedDate ?? $1.addedDate)
        }
        var seenShowKeys = Set<String>()
        var movieSlots: [String: Int] = [:]
        var result: [MediaItem] = []
        for item in sorted {
            if item.isSeries {
                // Group key: series identity — one entry for the whole show.
                let seriesKey = item.seriesTitle?.lowercased()
                    ?? item.contentID?.stableKey
                    ?? item.title.lowercased()
                if seenShowKeys.insert(seriesKey).inserted {
                    result.append(item)   // first (most recent) episode represents the show
                }
            } else {
                // Movies: never show the same title twice. Prefer a real content ID,
                // falling back to normalized title + year. The recently played copy wins.
                let key: String
                if let raw = item.contentID?.stableKey, !raw.hasPrefix("unknown:") {
                    key = raw
                } else {
                    let year = item.metadata.year.map(String.init) ?? ""
                    key = "movie:\(item.title.lowercased())|\(year)"
                }
                if let slot = movieSlots[key] {
                    if prefersForDedupe(item, over: result[slot]) { result[slot] = item }
                } else {
                    movieSlots[key] = result.count
                    result.append(item)
                }
            }
        }
        return result
    }

    /// True when candidate should represent the deduped entry: the more recently
    /// played copy wins; then playback progress; otherwise the newest addition stays.
    private func prefersForDedupe(_ candidate: MediaItem, over current: MediaItem) -> Bool {
        switch (candidate.lastPlayedDate, current.lastPlayedDate) {
        case let (c?, e?): return c > e
        case (.some, .none): return true
        case (.none, .some): return false
        case (.none, .none):
            return candidate.lastPlayedPosition > 0 && current.lastPlayedPosition == 0
        }
    }

    func items(for source: SourceType) -> [MediaItem] {
        items.filter { $0.sourceType == source }
    }

    func item(id: UUID) -> MediaItem? {
        items.first { $0.id == id }
    }

    /// Finds a library item matching a series (by IMDB/TMDB id) and a specific
    /// season+episode, if one has been played before.
    func episodeItem(imdb: String?, tmdb: Int?, season: Int, number: Int) -> MediaItem? {
        items.first { item in
            guard let ep = item.episode, ep.season == season, ep.number == number else { return false }
            if let imdb, item.contentID?.imdb == imdb { return true }
            if let tmdb, item.contentID?.tmdb == tmdb { return true }
            return false
        }
    }

    /// Latest episode milestone for series navigation (playback or a manual
    /// completion). An explicit mark still advances episode navigation.
    func latestPlayedEpisode(imdb: String?, tmdb: Int?) -> EpisodeRef? {
        items.filter { item in
            guard item.episode != nil,
                  item.lastPlayedDate != nil || item.lastPlayedPosition > 0 || item.manualWatchedAt != nil else { return false }
            return (imdb != nil && item.contentID?.imdb == imdb) || (tmdb != nil && item.contentID?.tmdb == tmdb)
        }
        .max { lhs, rhs in
            let ld = max(lhs.lastPlayedDate ?? .distantPast, lhs.manualWatchedAt ?? .distantPast)
            let rd = max(rhs.lastPlayedDate ?? .distantPast, rhs.manualWatchedAt ?? .distantPast)
            if ld != rd { return ld < rd }
            let le = lhs.episode!, re = rhs.episode!
            return le.season == re.season ? le.number < re.number : le.season < re.season
        }
        .flatMap { $0.episode.map { EpisodeRef(season: $0.season, number: $0.number) } }
    }

    /// Whether a specific episode has been watched (>= 90%).
    func isEpisodeWatched(imdb: String?, tmdb: Int?, season: Int, number: Int) -> Bool {
        episodeItem(imdb: imdb, tmdb: tmdb, season: season, number: number)?.isWatched ?? false
    }

    /// Whether a specific episode is partially watched (has a resume point).
    func isEpisodeInProgress(imdb: String?, tmdb: Int?, season: Int, number: Int) -> Bool {
        episodeItem(imdb: imdb, tmdb: tmdb, season: season, number: number)?.hasResumePoint ?? false
    }

    /// Marks a specific episode watched or unwatched, if it exists in the library.
    /// Episodes not yet in the library (never played) can't be marked; returns
    /// whether a matching item was found.
    @discardableResult
    func setEpisodeWatched(_ watched: Bool, imdb: String?, tmdb: Int?, season: Int, number: Int) -> Bool {
        guard let ep = episodeItem(imdb: imdb, tmdb: tmdb, season: season, number: number) else { return false }
        if watched { markWatched(ep) } else { markUnwatched(ep) }
        return true
    }
}
