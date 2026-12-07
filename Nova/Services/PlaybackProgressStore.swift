//
//  PlaybackProgressStore.swift
//  Nova
//
//  Saves and restores playback positions. Progress is resolved by the stable content
//  identity as well as UUID, because stream resolution can create a fresh MediaItem
//  instance while the library intentionally keeps the original persisted UUID.
//

import Foundation
import CloudKit
import SwiftUI
import CoreImage
import ImageIO
import CryptoKit

@MainActor
final class PlaybackProgressStore: ObservableObject {

    private unowned let library: LibraryStore
    private var cloudPlayback: CloudPlaybackSync?
    private var openingCloudPlayback = false
    private var libraryRecordSnapshot: [String: CloudLibraryRecord] = [:]
    private var cloudLibraryApplyTask: Task<Void, Never>?
    /// Uptime of the last library write per title, used to coalesce the players'
    /// five-second safety checkpoints.
    private var lastWriteUptime: [String: TimeInterval] = [:]
    /// Periodic checkpoints reach disk at most this often. Pause, stop, minimize,
    /// background and completion always write immediately.
    static let periodicWriteInterval: TimeInterval = 30

    init(library: LibraryStore) {
        self.library = library
    }

    func refreshCloudPlayback() async {
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "NovaCloudPlaybackPilot") else { return }
        #endif
        guard !openingCloudPlayback,
              !CloudSync.shared.isPaused(.history),
              !CloudSync.shared.isPaused(.library) else { return }
        openingCloudPlayback = true
        defer { openingCloudPlayback = false }
        let container = CKContainer(identifier: "iCloud.com.nova.ios")
        do {
            let account = try await container.userRecordID()
            let accountKey = CloudPlaybackSync.recordName(for: account.recordName)
            let ownerKey = "nova.cloudPlayback.owner"
            let defaults = UserDefaults.standard
            if let owner = defaults.string(forKey: ownerKey), owner != accountKey {
                library.usesRecordPlayback = false
                library.usesRecordLibrary = false
                library.playbackDidPersist = nil
                library.libraryDidReceiveCloud = nil
                library.libraryRecordsDidPersist = nil
                cloudPlayback = nil
                return
            }
            if let cloudPlayback {
                if await cloudPlayback.refresh(importLegacy: legacyPlaybackCheckpoints) {
                    activateRecordSync(cloudPlayback)
                }
                return
            }
            defaults.set(accountKey, forKey: ownerKey)
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                      in: .userDomainMask, appropriateFor: nil, create: true)
            let sync = try CloudPlaybackSync(
                database: container.privateCloudDatabase, account: account,
                file: support.appendingPathComponent("nova-playback-\(accountKey).json"),
                apply: { [weak self] name, checkpoint in
                    self?.applyCloudPlayback(checkpoint, for: name)
                },
                report: { [weak self] message in
                    NovaLog.sync.error("CloudKit playback: \(message)")
                    if self?.cloudPlayback?.isConnected == false {
                        self?.library.usesRecordPlayback = false
                        self?.library.usesRecordLibrary = false
                    }
                }
            )
            cloudPlayback = sync
            library.playbackDidPersist = { [weak self] item in self?.queueCloudPlayback(item) }
            library.libraryDidReceiveCloud = { [weak self] in self?.cloudPlayback?.replay() }
            library.libraryRecordsDidPersist = { [weak self] in _ = self?.queueCloudLibraryChanges() }
            if await sync.refresh(importLegacy: legacyPlaybackCheckpoints) {
                activateRecordSync(sync)
            }
        } catch {
            NovaLog.sync.error("CloudKit playback: \(error.localizedDescription)")
        }
    }

    private func legacyPlaybackCheckpoints() -> [String: CloudPlaybackSync.Checkpoint] {
        let cloud = CloudSync.shared
        guard !cloud.isPaused(.history), !cloud.isPaused(.library) else { return [:] }
        let deletedAt = max(cloud.deletionDate(.history), cloud.deletionDate(.library))
        var checkpoints: [String: CloudPlaybackSync.Checkpoint] = [:]
        for item in library.items where item.sourceType != .liveTV {
            guard item.playbackFreshness > deletedAt,
                  item.lastPlayedPosition.isFinite, item.lastPlayedPosition >= 0 else { continue }
            let revision = Date(timeIntervalSince1970: item.playbackFreshness)
            let name = CloudPlaybackSync.recordName(for: item.contentKey)
            if let existing = checkpoints[name], existing.revision >= revision { continue }
            let checkpoint = CloudPlaybackSync.Checkpoint(
                position: item.lastPlayedPosition, duration: MediaReliabilityPolicy.validDuration(item.duration),
                lastPlayed: item.lastPlayedDate, revision: revision, operation: item.id,
                manualWatchedAt: item.manualWatchedAt, isLegacyAmbiguousPlayback: item.isLegacyAmbiguousPlayback)
            checkpoints[name] = checkpoint
            addHistoryEvent(for: item, name: name, checkpoint: checkpoint, into: &checkpoints)
        }
        if !library.usesRecordLibrary {
            libraryRecordSnapshot = recordSnapshot()
            for (name, record) in libraryRecordSnapshot {
                checkpoints[name] = libraryCheckpoint(record, revision: Date())
            }
        }
        return checkpoints
    }

    private func activateRecordSync(_ sync: CloudPlaybackSync) {
        library.usesRecordPlayback = true
        library.usesRecordLibrary = true
        applyCloudLibrary(sync)
    }

    private func recordSnapshot() -> [String: CloudLibraryRecord] {
        Dictionary(library.cloudLibraryRecords().map {
            (CloudPlaybackSync.recordName(for: $0.identity), $0)
        }, uniquingKeysWith: { first, _ in first })
    }

    private func libraryCheckpoint(_ record: CloudLibraryRecord, revision: Date) -> CloudPlaybackSync.Checkpoint {
        CloudPlaybackSync.Checkpoint(position: 0, duration: nil, lastPlayed: nil,
                                     revision: revision, operation: UUID(), libraryRecord: record)
    }

    @discardableResult
    private func queueCloudLibraryChanges() -> Bool {
        guard library.usesRecordLibrary, !CloudSync.shared.isPaused(.library), let cloudPlayback else { return false }
        let snapshot = recordSnapshot()
        let now = Date()
        var changes: [String: CloudPlaybackSync.Checkpoint] = [:]
        for (name, record) in snapshot where libraryRecordSnapshot[name] != record {
            changes[name] = libraryCheckpoint(record, revision: now)
        }
        for (name, record) in libraryRecordSnapshot where snapshot[name] == nil {
            changes[name] = libraryCheckpoint(record.tombstone, revision: now)
        }
        guard cloudPlayback.enqueue(changes) else { return false }
        libraryRecordSnapshot = snapshot
        return true
    }

    private func applyCloudLibrary(_ sync: CloudPlaybackSync) {
        guard sync.isConnected, queueCloudLibraryChanges() else { return }
        let deletedAt = CloudSync.shared.deletionDate(.library)
        library.applyCloudLibraryRecords(sync.libraryRecords(after: deletedAt))
        libraryRecordSnapshot = recordSnapshot()
        sync.replay()
    }

    private func applyCloudPlayback(_ checkpoint: CloudPlaybackSync.Checkpoint, for name: String) {
        if checkpoint.libraryRecord != nil {
            guard library.usesRecordLibrary else { return }
            cloudLibraryApplyTask?.cancel()
            cloudLibraryApplyTask = Task { [weak self] in
                guard !Task.isCancelled, let self, let sync = cloudPlayback else { return }
                applyCloudLibrary(sync)
            }
            return
        }
        guard checkpoint.historyTitle == nil,
              !CloudSync.shared.isPaused(.history), !CloudSync.shared.isPaused(.library),
              checkpoint.revision.timeIntervalSince1970 > CloudSync.shared.deletionDate(.history),
              checkpoint.revision.timeIntervalSince1970 > CloudSync.shared.deletionDate(.library),
              var item = library.items.first(where: { CloudPlaybackSync.recordName(for: $0.contentKey) == name })
        else { return }
        guard item.playbackFreshness <= checkpoint.revision.timeIntervalSince1970 else { return }
        item.lastPlayedPosition = checkpoint.position
        item.lastPlayedDate = checkpoint.lastPlayed
        item.manualWatchedAt = checkpoint.manualWatchedAt
        let legacyAmbiguity = checkpoint.isLegacyAmbiguousPlayback ?? MediaItem.matchesLegacyWatchSentinel(
            position: checkpoint.position, duration: checkpoint.duration, date: checkpoint.lastPlayed)
        if item.isLegacyAmbiguousPlayback && !legacyAmbiguity { item.duration = nil }
        item.isLegacyAmbiguousPlayback = legacyAmbiguity
        item.playbackRevision = checkpoint.revision.timeIntervalSince1970
        if let duration = MediaReliabilityPolicy.validDuration(checkpoint.duration) {
            item.duration = duration
        }
        library.updateProgress(item, immediate: true, publishToCloud: false)
    }

    private func queueCloudPlayback(_ item: MediaItem) {
        guard !CloudSync.shared.isPaused(.history), !CloudSync.shared.isPaused(.library),
              item.lastPlayedPosition.isFinite, item.lastPlayedPosition >= 0 else { return }
        let checkpoint = CloudPlaybackSync.Checkpoint(
            position: item.lastPlayedPosition, duration: item.duration,
            lastPlayed: item.lastPlayedDate,
            revision: item.playbackFreshness > 0 ? Date(timeIntervalSince1970: item.playbackFreshness) : Date(),
            operation: UUID(), manualWatchedAt: item.manualWatchedAt,
            isLegacyAmbiguousPlayback: item.isLegacyAmbiguousPlayback)
        let name = CloudPlaybackSync.recordName(for: item.contentKey)
        var changes = [name: checkpoint]
        addHistoryEvent(for: item, name: name, checkpoint: checkpoint, into: &changes)
        _ = cloudPlayback?.enqueue(changes)
    }

    private func addHistoryEvent(for item: MediaItem, name: String, checkpoint: CloudPlaybackSync.Checkpoint,
                                 into changes: inout [String: CloudPlaybackSync.Checkpoint]) {
        guard item.manualWatchedAt == nil, !item.isLegacyAmbiguousPlayback,
              let played = item.lastPlayedDate, !item.hasResumePoint,
              item.isWatched || item.lastPlayedPosition == 0 else { return }
        var event = checkpoint
        event.historyTitle = name
        let eventName = CloudPlaybackSync.recordName(for: "history:\(name):\(played.timeIntervalSince1970)")
        changes[eventName] = event
    }

    /// The players' background safety checkpoint. Writing the whole library every
    /// five seconds re-encoded it, pushed it to iCloud and re-rendered every library
    /// observer mid-playback; periodic saves now coalesce to one write per interval
    /// while explicit saves stay exact.
    func save(position: TimeInterval, duration: TimeInterval?, for item: MediaItem, periodic: Bool,
              captureStill: ((MediaItem) -> Void)? = nil) {
        if periodic, let last = lastWriteUptime[item.contentKey],
           ProcessInfo.processInfo.systemUptime - last < Self.periodicWriteInterval { return }
        write(position: position, duration: duration, for: item, immediate: !periodic,
              captureStill: captureStill)
    }

    /// Records the exact current position for the matching persisted library item.
    /// A terminal checkpoint retains the measured runtime for Watch Stats,
    /// but isn't resumable; pausing late still resumes at that exact timestamp.
    func save(position: TimeInterval, duration: TimeInterval?, for item: MediaItem) {
        write(position: position, duration: duration, for: item, immediate: true)
    }

    private func write(position: TimeInterval, duration: TimeInterval?, for item: MediaItem, immediate: Bool,
                       captureStill: ((MediaItem) -> Void)? = nil) {
        guard item.sourceType != .liveTV, position.isFinite, position >= 0 else { return }
        lastWriteUptime[item.contentKey] = ProcessInfo.processInfo.systemUptime

        // Playback normally adds the resolved item before presenting the player, but
        // direct/deep-link routes can bypass that step. Persist it here as a safety net
        // so every playable title can resume on the next launch.
        if persistedItem(matching: item) == nil {
            library.add(item)
        }
        guard var persisted = persistedItem(matching: item) else { return }

        let reachedEnd = persisted.recordPlayback(position: position, duration: duration, at: Date())
        library.updateProgress(persisted, immediate: immediate || reachedEnd)
        // LibraryStore restores its durable copy on a write error. Only use a frame
        // once the exact checkpoint is present after its normal persistence path.
        if !reachedEnd, let captureStill, let saved = library.item(id: persisted.id), saved.hasResumePoint,
           saved.lastPlayedPosition == position, saved.lastPlayedDate == persisted.lastPlayedDate {
            captureStill(saved)
        }
    }

    /// Backward-compatible UUID API for non-player callers.
    func save(position: TimeInterval, duration: TimeInterval?, for itemID: UUID) {
        guard let item = library.item(id: itemID) else { return }
        save(position: position, duration: duration, for: item)
    }

    /// Returns a meaningful resume position for the persisted item (> 5s, not done).
    func resumePosition(for item: MediaItem) -> TimeInterval? {
        guard let persisted = persistedItem(matching: item), persisted.hasResumePoint else { return nil }
        return persisted.lastPlayedPosition
    }

    /// Backward-compatible UUID API for non-player callers.
    func resumePosition(for itemID: UUID) -> TimeInterval? {
        guard let item = library.item(id: itemID) else { return nil }
        return resumePosition(for: item)
    }

    /// Clears progress for a single item (the "Start Over" action).
    func reset(for item: MediaItem) {
        guard var persisted = persistedItem(matching: item) else { return }
        persisted.clearWatchState()
        library.updateProgress(persisted, immediate: true)
    }

    func reset(for itemID: UUID) {
        guard let item = library.item(id: itemID) else { return }
        reset(for: item)
    }

    /// Prefer exact UUID, then fall back to the stable content key. This is what keeps
    /// resume reliable when a newly resolved stream has a new transient UUID.
    private func persistedItem(matching item: MediaItem) -> MediaItem? {
        library.item(id: item.id)
            ?? library.items.first(where: { $0.contentKey == item.contentKey })
    }
}

// MARK: - Device-local Continue Watching stills

/// Uses the persisted item's episode identity and revision, never a source URL or
/// a stale guess. The path is opaque and images never travel with cloud records.
struct ResumeStillKey: Hashable, Sendable {
    let fileID: String
    let position: TimeInterval
    let revision: TimeInterval

    init?(item: MediaItem, profileID: UUID) {
        guard item.hasResumePoint, item.playbackURL.scheme != "nova-tracker",
              item.playbackFreshness.isFinite, item.playbackFreshness > 0 else { return nil }
        let identity = "\(profileID.uuidString)|\(item.id.uuidString)|\(item.contentKey)"
        fileID = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        position = item.lastPlayedPosition
        revision = item.playbackFreshness
    }

    func matches(frameTime: TimeInterval) -> Bool {
        frameTime.isFinite && abs(position - frameTime) <= 0.75
    }
}

/// AVFoundation owns the decoded frame. We retain it across the actor hop and
/// only read it for a bounded, synchronous Core Image encode on the cache actor.
struct ResumeStillFrame: @unchecked Sendable {
    let pixels: CVPixelBuffer
    let transform: CGAffineTransform
}

actor ResumeStillCache {
    static let shared = ResumeStillCache()
    static let changed = Notification.Name("Nova.ResumeStillCache.Changed")

    private struct Record: Codable {
        let position: TimeInterval
        let revision: TimeInterval
        let jpeg: Data
    }

    private static let maxRecordBytes = 320_000
    private let maxCount = 48
    private let lifetime: TimeInterval = 30 * 24 * 60 * 60
    private lazy var imageContext = CIContext(options: [.cacheIntermediates: false])
    private let root: URL?

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("NovaResumeStills-v1", isDirectory: true)) {
        root = directory
    }

    func image(for key: ResumeStillKey) -> CGImage? {
        guard let record = record(at: url(for: key)), record.position == key.position,
              record.revision == key.revision,
              let src = CGImageSourceCreateWithData(record.jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    func store(_ frame: ResumeStillFrame, for key: ResumeStillKey) -> Bool {
        guard let root, let url = url(for: key) else { return false }
        if let existing = record(at: url), existing.revision >= key.revision {
            return existing.revision == key.revision && existing.position == key.position
        }

        let source = CIImage(cvPixelBuffer: frame.pixels).transformed(by: frame.transform)
        let extent = source.extent
        let side = max(extent.width, extent.height)
        guard side.isFinite, side > 0, extent.width > 0, extent.height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let scale = min(1, 768 / side)
        let resized = source
            .transformed(by: .init(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: .init(scaleX: scale, y: scale))
        let compression = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpeg = imageContext.jpegRepresentation(of: resized, colorSpace: colorSpace,
                                                           options: [compression: 0.72]),
              jpeg.count <= Self.maxRecordBytes - 2048 else { return false }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let blob = try? encoder.encode(Record(position: key.position, revision: key.revision, jpeg: jpeg)),
              blob.count <= Self.maxRecordBytes else { return false }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            #if os(iOS) || os(tvOS)
            try blob.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try blob.write(to: url, options: .atomic)
            #endif
            trim(root)
            return true
        } catch { return false }
    }

    private func url(for key: ResumeStillKey) -> URL? {
        root?.appendingPathComponent(key.fileID).appendingPathExtension("still")
    }

    private func record(at url: URL?) -> Record? {
        guard let url, let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let n = info.fileSize, n > 0, n <= Self.maxRecordBytes,
              let modified = info.contentModificationDate, Date().timeIntervalSince(modified) <= lifetime,
              let blob = try? Data(contentsOf: url), blob.count <= Self.maxRecordBytes else { return nil }
        return try? PropertyListDecoder().decode(Record.self, from: blob)
    }

    private func trim(_ root: URL) {
        let fields: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: root,
                              includingPropertiesForKeys: Array(fields), options: .skipsHiddenFiles)) ?? []
        let snapshots = files.compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "still", let info = try? url.resourceValues(forKeys: fields),
                  info.isRegularFile == true, let date = info.contentModificationDate else { return nil }
            return (url, date)
        }.sorted { $0.1 > $1.1 }
        let now = Date()
        for (index, entry) in snapshots.enumerated()
        where index >= maxCount || now.timeIntervalSince(entry.1) > lifetime {
            try? FileManager.default.removeItem(at: entry.0)
        }
    }
}

/// Only a verified local frame can replace the ordinary episode/title artwork.
/// The caller controls the artwork's dimensions; the still never changes layout.
struct ResumeStillView<Fallback: View>: View {
    let item: MediaItem
    @ViewBuilder var fallback: () -> Fallback

    @ObservedObject private var profiles = ViewingProfileStore.shared
    @State private var loaded: (key: ResumeStillKey, image: CGImage)?
    @State private var refresh = 0

    private var key: ResumeStillKey? {
        guard !profiles.spoilerSafeEpisodes || item.episode == nil else { return nil }
        return ResumeStillKey(item: item, profileID: profiles.activeProfileID)
    }

    private struct Request: Hashable {
        var key: ResumeStillKey?
        var refresh: Int
    }

    var body: some View {
        let currentKey = key
        Group {
            if let loaded, loaded.key == currentKey {
                GeometryReader { geometry in
                    Image(decorative: loaded.image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
            } else {
                fallback()
            }
        }
        .task(id: Request(key: currentKey, refresh: refresh)) {
            guard let currentKey else { loaded = nil; return }
            let result = await ResumeStillCache.shared.image(for: currentKey)
            guard !Task.isCancelled, currentKey == key else { return }
            loaded = result.map { (currentKey, $0) }
        }
        .onReceive(NotificationCenter.default.publisher(for: ResumeStillCache.changed)) { event in
            guard let changed = event.object as? ResumeStillKey, changed == key else { return }
            refresh &+= 1
        }
    }
}
