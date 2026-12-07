import Foundation
import Combine

struct ViewingProfile {
    var name: String
    var preferredTags: [String]
}
struct AppleTVExperiencePreferences {
    var autoAdvanceHero = true
    var reduceArtworkMotion = false
}

// Isolated adapters for app-only services. The production LibraryStore, models,
// mutation policy and file policy are compiled unchanged by the runner.
enum PrefKey { static let cloudLibrary = "fixture.library", cloudLibraryRevision = "fixture.revision", cloudCollections = "fixture.collections", libraryQueue = "fixture.queue" }
enum SettingsDataDomain: Hashable { case library, history; var deletionKey: String { "fixture.delete.\(self)" } }
@MainActor final class CloudSync {
    static let shared = CloudSync()
    var values: [String: Any] = [:]
    var writes = 0
    var deletions = Set<SettingsDataDomain>()
    let externalChange = PassthroughSubject<[String], Never>()
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func double(forKey key: String) -> Double? { values[key] as? Double }
    func setData(_ data: Data, forKey key: String) { values[key] = data; writes += 1 }
    func setString(_ value: String, forKey key: String) { values[key] = value; writes += 1 }
    func setDouble(_ value: Double, forKey key: String) { values[key] = value; writes += 1 }
    func isPaused(_ domain: SettingsDataDomain) -> Bool { false }
    func deletionDate(_ domain: SettingsDataDomain) -> Double { 0 }
    func consumeDeletion(_ domain: SettingsDataDomain, consumer: String) -> Bool { deletions.remove(domain) != nil }
    func retryDeletion(_ domain: SettingsDataDomain, consumer: String) { deletions.insert(domain) }
    func resumeSync(_ domain: SettingsDataDomain, pulling: Bool = false) {}
    func rawMirrorData(forKey key: String) -> Data? { data(forKey: key) }
    func replaceMirrorAfterDeletion(_ data: Data, forKey key: String) { setData(data, forKey: key) }
    func flush() {}
}
enum Coders { static var encoder: JSONEncoder { JSONEncoder() }; static var decoder: JSONDecoder { JSONDecoder() } }
enum NovaLog { struct Log { func error(_ value: String) {} }; static let sync = Log() }
enum SpotlightIndexer { static func reindex(_ items: [MediaItem]) {}; static func clear() {} }
struct WidgetEntry { var id: String; var title: String; var subtitle: String; var posterURLString: String?; var progress: Double; var deepLink: String }
struct WidgetSnapshot { var continueWatching: [WidgetEntry]; var recentlyAdded: [WidgetEntry]; var updated: Date }
enum WidgetShared { static func write(_ value: WidgetSnapshot) {} }
enum WidgetRefresher { static func reload() {} }

@main @MainActor struct LibraryReliabilityChecks {
    static var count = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message); count += 1 }
    static func rejects(_ message: String, _ work: () throws -> Void) { do { try work(); fatalError(message) } catch { count += 1 } }
    static func item(_ title: String, server: UUID? = nil, native: String? = nil, tmdb: Int? = nil, addon: String? = nil) -> MediaItem {
        MediaItem(title: title, sourceType: server == nil ? .directURL : .jellyfin,
                  playbackURL: URL(string: "https://fixture.invalid/\(UUID().uuidString)")!,
                  metadata: MediaMetadata(mediaServerID: server, mediaServerItemID: native),
                  contentID: (tmdb != nil || addon != nil) ? ContentID(tmdb: tmdb, addonItemID: addon, type: .movie) : nil)
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nova-library-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "nova-library-fixture-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = root.appendingPathComponent("nested/library.json")
        let sample = Data("fixture".utf8)
        try LibraryFilePolicy.write(sample, to: file, maximumBytes: 20)
        check(tryData(file) == sample, "Writes recreate parent folder")
        rejects("Oversized read must fail") { _ = try LibraryFilePolicy.read(file, maximumBytes: 2) }
        rejects("Oversized write must fail") { try LibraryFilePolicy.write(Data(repeating: 1, count: 21), to: file, maximumBytes: 20) }
        check(tryData(file) == sample, "Rejected write preserves original")
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        rejects("Do not follow library symlink") { _ = try LibraryFilePolicy.read(link, maximumBytes: 20) }
        rejects("Do not read directory as library") { _ = try LibraryFilePolicy.read(root, maximumBytes: 20) }

        check(LibraryMutationPolicy.unique([3,1,3,2,1]) == [3,1,2], "Ordered de-duplication")
        check(LibraryMutationPolicy.moving([1,2,3,4], from: IndexSet([0,2]), to: 4) == [2,4,1,3], "Noncontiguous reorder")
        check(LibraryMutationPolicy.moving([1,2], from: IndexSet([4]), to: 0) == nil, "Stale source cannot crash reorder")
        check(LibraryMutationPolicy.moving([1,2], from: IndexSet([0]), to: -1) == nil, "Negative move rejected")
        check(LibraryMutationPolicy.moving([1,2], from: IndexSet([0]), to: 3) == nil, "Oversized move rejected")
        check(LibraryMutationPolicy.normalizedTag("\n   \n") == nil, "Blank newline tag rejected")
        check(LibraryMutationPolicy.normalizedTag("\n Favorite \t") == "Favorite", "Tag whitespace normalized")
        let sid = UUID(), otherServer = UUID()
        var original = item("Film", server: sid, native: "42", addon: "jellyfin:42")
        original.isFavorite = true; original.isHidden = true; original.lastPlayedPosition = 127
        original.lastPlayedDate = Date(timeIntervalSince1970: 1_800_000_000)
        original.duration = 3_600; original.subtitleOffset = 1.25; original.tags = ["Private"]
        original.legalAccessConfirmed = true
        original.posterURL = URL(string: "https://fixture.invalid/poster")
        original.skipSegments = [SkipSegment(kind: .intro, start: 2, end: 20)]
        let alternate = item("Alternate", server: otherServer, native: "88", tmdb: 7)
        original.alternateSources = [LibraryMutationPolicy.location(alternate)]
        let fresh = item("Film", server: sid, native: "42", addon: "jellyfin:\(sid):42")
        let result = LibraryMutationPolicy.reconcile([fresh], existing: [original], connectionID: sid)
        let saved = result.items[0]
        check(result.items.count == 1 && saved.id == original.id, "Native source migration keeps record identity")
        check(saved.contentKey == fresh.contentKey, "Native source migration adopts scoped identity")
        check(saved.lastPlayedPosition == 127 && saved.lastPlayedDate == original.lastPlayedDate, "Resume and date survive refresh")
        check(saved.isFavorite && saved.isHidden && saved.tags == ["Private"], "Personal organization survives refresh")
        check(saved.legalAccessConfirmed && saved.subtitleOffset == 1.25, "Consent and subtitle offset survive refresh")
        check(saved.posterURL == original.posterURL && saved.skipSegments == original.skipSegments, "Sparse refresh retains enrichment")
        check(saved.duration == 3_600 && saved.addedDate == original.addedDate, "Runtime and added date survive refresh")
        check(saved.playbackURL == fresh.playbackURL, "Primary endpoint refreshes")
        check(result.renamedKeys[original.contentKey] == fresh.contentKey, "Changed keys captured for collection migration")
        let collection = MediaCollection(name: "Saved", contentKeys: [original.contentKey, fresh.contentKey])
        check(LibraryMutationPolicy.remapping([collection], keys: result.renamedKeys)[0].contentKeys == [fresh.contentKey], "Remapping deduplicates memberships")
        let missing = LibraryMutationPolicy.reconcile([], existing: [original], connectionID: sid)
        check(missing.items.count == 1 && missing.items[0].playbackURL == alternate.playbackURL, "Removing primary promotes other server")
        check(missing.items[0].metadata.mediaServerID == otherServer, "Fallback changes ownership")
        var noFallback = original; noFallback.alternateSources = []
        check(LibraryMutationPolicy.reconcile([], existing: [noFallback], connectionID: sid).items.isEmpty, "Last removed source leaves index")
        check(LibraryMutationPolicy.reconcile([], existing: [alternate], connectionID: sid).items == [alternate], "Other server untouched")
        var refreshedAlternate = alternate
        refreshedAlternate.playbackURL = URL(string: "https://fixture.invalid/new")!
        var freshWithAlternate = fresh; freshWithAlternate.alternateSources = [LibraryMutationPolicy.location(refreshedAlternate)]
        check(LibraryMutationPolicy.merged(freshWithAlternate, preserving: original).alternateSources.first?.playbackURL == refreshedAlternate.playbackURL, "Refreshed alternate wins over expired URL")
        var edited = original
        edited.title = "My title"
        edited.posterURL = nil
        edited.subtitles = []
        edited.editedFields = [.title, .poster, .subtitles]
        var refreshed = fresh
        refreshed.posterURL = URL(string: "https://fixture.invalid/poster")
        refreshed.subtitles = [SubtitleTrack(language: "en", languageDisplay: "English", source: "Fixture")]
        let preservedEdits = LibraryMutationPolicy.merged(refreshed, preserving: edited, refreshingSource: true)
        check(preservedEdits.title == edited.title && preservedEdits.posterURL == nil && preservedEdits.subtitles.isEmpty,
              "Source refresh retains explicit edits and removals")
        let reopenedEditedItem = try! JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(preservedEdits))
        check(reopenedEditedItem.editedFields == edited.editedFields, "Explicit edits survive library encoding")
        let a = item("A", tmdb: 1), b = item("B", tmdb: 2)
        check(LibraryMutationPolicy.adding([a,b,a], to: []).map(\.id) == [b.id,a.id], "Bulk import preserves single-add order and deduplicates")
        check(LibraryMutationPolicy.orderedValues(keys: [b.id,a.id,b.id,UUID()], values: [a,b], key: \.id).map(\.id) == [b.id,a.id], "Ordered projection skips missing and repeated IDs")
        var show = a; show.contentID?.type = .series
        check(LibraryMutationPolicy.duplicateKey(a) != LibraryMutationPolicy.duplicateKey(show), "Movie and TV numeric IDs never collide")
        check(LibraryMutationPolicy.duplicateKey(item("")) != LibraryMutationPolicy.duplicateKey(item("")), "Blank titles are not duplicate evidence")
        let guessedA = MediaItem(title: "Same Name", sourceType: .directURL, playbackURL: URL(string: "https://fixture.invalid/a")!, episode: EpisodeRef(season: 1, number: 1), seriesTitle: "Same Name")
        let guessedB = MediaItem(title: "Same Name", sourceType: .directURL, playbackURL: URL(string: "https://fixture.invalid/b")!, episode: EpisodeRef(season: 1, number: 1), seriesTitle: "Same Name")
        check(LibraryMutationPolicy.safeMergeKey(guessedA) != LibraryMutationPolicy.safeMergeKey(guessedB), "Series-title fallback never authorizes a new merge")
        let authorityStore = LibraryStore(directory: root.appendingPathComponent("authority"),
                                          defaults: UserDefaults(suiteName: suite + ".authority")!)
        var preferred = item("My corrected title", tmdb: 721)
        preferred.isFavorite = true
        preferred.tags = ["Personal"]
        preferred.lastPlayedPosition = 84
        preferred.subtitleOffset = 2
        preferred.metadata.filename = "my-file.mkv"
        let savedURL = preferred.playbackURL
        authorityStore.add(preferred)
        var imported = item("Catalog title", tmdb: 721)
        imported.metadata.filename = "external-file.mkv"
        authorityStore.add(imported)
        let preserved = authorityStore.item(id: preferred.id)!
        check(preserved.title == preferred.title && preserved.playbackURL == savedURL &&
              preserved.metadata.filename == "my-file.mkv", "Actual import preserves selected title, source and metadata")
        check(preserved.isFavorite && preserved.tags == ["Personal"] &&
              preserved.lastPlayedPosition == 84 && preserved.subtitleOffset == 2,
              "Actual import preserves organization, progress and subtitle setting")
        check(preserved.alternateSources.contains { $0.playbackURL == imported.playbackURL },
              "Actual import retains newly discovered playable copy")
        let seriesOne = MediaItem(title: "Same title", sourceType: .directURL,
                                  playbackURL: URL(string: "https://fixture.invalid/series1")!,
                                  contentID: ContentID(tmdb: 111, type: .series),
                                  episode: EpisodeRef(season: 1, number: 1), seriesTitle: "Same title")
        let seriesTwo = MediaItem(title: "Same title", sourceType: .directURL,
                                  playbackURL: URL(string: "https://fixture.invalid/series2")!,
                                  contentID: ContentID(tmdb: 222, type: .series),
                                  episode: EpisodeRef(season: 1, number: 1), seriesTitle: "Same title")
        let unknownOne = guessedA
        let unknownTwo = guessedB
        check(authorityStore.collapseToShow([seriesOne, seriesTwo, unknownOne, unknownTwo]).count == 4,
              "Visible series grouping keeps different stable IDs and unknown same-title series separate")
        var secondEpisode = seriesOne
        secondEpisode.id = UUID()
        secondEpisode.episode = EpisodeRef(season: 1, number: 2)
        check(authorityStore.collapseToShow([seriesOne, secondEpisode]).count == 1,
              "Visible series grouping combines episodes with the same typed stable ID")
        authorityStore.add(contentsOf: [seriesOne, seriesTwo])
        let profile = ViewingProfile(name: "Fixture", preferredTags: [])
        let homeRails = PersonalizedHomeEngine.rails(library: authorityStore, profile: profile)
        let topPicks = homeRails.first { $0.kind == .topPicks }?.items ?? []
        check(topPicks.contains { $0.id == seriesOne.id } && topPicks.contains { $0.id == seriesTwo.id },
              "Actual Home rail retains different same-name series IDs")
        let distinctHome = PersonalizedHomeEngine.distinctRails(library: authorityStore, profile: profile)
        check(distinctHome.flatMap(\.items).contains { $0.id == seriesOne.id } &&
              distinctHome.flatMap(\.items).contains { $0.id == seriesTwo.id },
              "Actual cross-rail Home dedup retains both different series")
        check(seriesOne.tvLibraryDisplayID != seriesTwo.tvLibraryDisplayID &&
              seriesOne.tvLibraryDisplayID == secondEpisode.tvLibraryDisplayID,
              "Actual tvOS Library ForEach identity distinguishes different series and groups one show's episodes")
        let profileA = AppleTVExperiencePreferences()
        let profileB = AppleTVExperiencePreferences(autoAdvanceHero: true, reduceArtworkMotion: true)
        check(HomeArtworkMotionPolicy.rotates(system: false, preferences: profileA) &&
              !HomeArtworkMotionPolicy.reduced(system: false, preferences: profileA),
              "Profile A enables hero rotation and artwork animation")
        check(!HomeArtworkMotionPolicy.rotates(system: false, preferences: profileB) &&
              HomeArtworkMotionPolicy.reduced(system: false, preferences: profileB),
              "Profile B reduce-artwork-motion disables both rotation and hero animation")
        check(!HomeArtworkMotionPolicy.rotates(system: true, preferences: profileA) &&
              HomeArtworkMotionPolicy.reduced(system: true, preferences: profileA),
              "System Reduce Motion overrides a profile that allows motion")
        check(!HomeArtworkMotionPolicy.rotates(system: false,
                                               preferences: .init(autoAdvanceHero: false)),
              "Existing auto-advance preference independently stops rotation")
        let placeholder = MediaItem(title: "Cloud only", sourceType: .addon,
                                    playbackURL: URL(string: "nova://catalog/item")!,
                                    contentID: ContentID(tmdb: 721, type: .movie))
        check(TrackerSourceAvailability.labels(for: placeholder.asCatalogItem(), items: [placeholder],
                                               smbShareIDs: [], serverIDs: []).isEmpty,
              "Cloud addon placeholder is not known available")
        check(TrackerSourceAvailability.labels(for: preferred.asCatalogItem(), items: [preferred],
                                               smbShareIDs: [], serverIDs: []) == ["Direct URL"],
              "Saved direct source is known without probing connectivity")
        let configuredServer = UUID()
        let serverReference = item("Server", server: configuredServer, native: "55", tmdb: 55)
        check(TrackerSourceAvailability.labels(for: serverReference.asCatalogItem(), items: [serverReference],
                                               smbShareIDs: [], serverIDs: []).isEmpty,
              "Unconfigured server is not known available")
        check(TrackerSourceAvailability.labels(for: serverReference.asCatalogItem(), items: [serverReference],
                                               smbShareIDs: [], serverIDs: [configuredServer]) == ["Jellyfin"],
              "Saved configured server reference counts with connectivity unverified")

        CloudSync.shared.values = [:]
        let directory = root.appendingPathComponent("store")
        let store = LibraryStore(directory: directory, defaults: defaults)
        store.add(contentsOf: [a,b])
        let disk = directory.appendingPathComponent("library.json")
        check(store.items.count == 2 && store.lastPersistenceError == nil && tryData(disk) != nil, "Production store persists bulk import")
        var publications = 0
        let subscription = store.$items.dropFirst().sink { _ in publications += 1 }
        store.setFavorite(true, for: [a.id,b.id])
        check(publications == 1 && store.items.allSatisfy(\.isFavorite), "Bulk favorite publishes one array")
        store.setFavorite(true, for: [a.id,b.id])
        check(publications == 1, "Repeated bulk favorite avoids publication")
        store.setHidden(true, for: [a.id,b.id]); check(publications == 2, "Bulk hide publishes once")
        store.addTag(" \nWatch\n", to: [a.id,b.id]); check(publications == 3, "Bulk tagging publishes once")
        store.addTag("watch", to: [a.id,b.id]); check(publications == 3, "Tag case duplicate does not publish")
        store.setSubtitleOffset(.nan, for: a)
        check(store.item(id: a.id)?.subtitleOffset == 0 && store.lastPersistenceError == nil, "Nonfinite offset cannot poison whole-library encoding")
        subscription.cancel()
        let ownedCollection = store.createCollection(name: "Fixture")!
        store.addToCollection(ownedCollection.id, items: [a,b,a])
        check(store.collections[0].contentKeys.count == 2, "Collection batch has unique memberships")
        store.addToQueue(a); store.addToQueue(b)
        store.moveInQueue(from: IndexSet([99]), to: 0)
        check(store.queueIDs == [a.id,b.id], "Invalid production queue move leaves order intact")
        store.removeFromQueue(a); store.removeFromQueue(b)
        CloudSync.shared.setData(try Coders.encoder.encode([a.id]), forKey: PrefKey.libraryQueue)
        store.loadQueue()
        check(store.queueIDs.isEmpty, "Empty local queue is authoritative over old cloud queue")
        defaults.set(try Coders.encoder.encode([b.id,a.id,b.id]), forKey: PrefKey.libraryQueue)
        store.loadQueue(); check(store.queueIDs == [b.id,a.id], "Restored queue de-duplicates in order")

        CloudSync.shared.values = [:]
        let serverStore = LibraryStore(directory: root.appendingPathComponent("server-store"), defaults: UserDefaults(suiteName: suite + ".server")!)
        serverStore.add(original)
        let c = serverStore.createCollection(name: "Server")!
        serverStore.addToCollection(c.id, item: original)
        serverStore.addToQueue(original)
        check(serverStore.reconcileMediaServer([fresh], connectionID: sid), "Reconciliation reports durable success")
        check(serverStore.collections.first(where: { $0.id == c.id })?.contentKeys == [fresh.contentKey], "Production reconciliation migrates collection keys")
        check(serverStore.queueIDs == [original.id], "Reconciliation retains queue references")
        let before = serverStore.items
        check(!serverStore.reconcileMediaServer([alternate], connectionID: sid) && serverStore.items == before, "Wrong-server reconciliation rejected without deletion")
        check(serverStore.reconcileMediaServer([fresh], connectionID: sid) && serverStore.items == before, "Unchanged refresh succeeds without changing library")
        defaults.removePersistentDomain(forName: suite + ".server")

        // A duplicate sheet may remain open while the underlying titles change.
        CloudSync.shared.values = [:]
        let duplicateDefaults = UserDefaults(suiteName: suite + ".duplicates")!
        defer { duplicateDefaults.removePersistentDomain(forName: suite + ".duplicates") }
        let duplicateStore = LibraryStore(directory: root.appendingPathComponent("duplicates"), defaults: duplicateDefaults)
        var twin = item("A", tmdb: 3)
        twin.posterURL = URL(string: "https://fixture.invalid/art")
        duplicateStore.add(contentsOf: [a,twin])
        twin.contentID = a.contentID
        duplicateStore.update(twin)
        check(!duplicateStore.duplicateGroups().isEmpty, "Stable-ID duplicates are offered for review")
        let group = duplicateStore.duplicateGroups()[0]
        check(group.id == duplicateStore.duplicateGroups()[0].id, "Duplicate group identity stays stable across queries")
        duplicateStore.toggleFavorite(a)
        duplicateStore.addTag("Preserve", to: a)
        duplicateStore.addToQueue(a)
        duplicateStore.mergeDuplicates(group)
        check(duplicateStore.items.count == 1 && duplicateStore.items[0].isFavorite, "Duplicate merge reads current favorite state")
        check(duplicateStore.items[0].tags.contains("Preserve"), "Duplicate merge preserves current tags")
        check(duplicateStore.items[0].alternateSources.contains(where: { $0.playbackURL == a.playbackURL }), "Duplicate merge preserves alternate playback source")
        check(duplicateStore.queueIDs == [duplicateStore.items[0].id], "Duplicate merge remaps queue to survivor")
        let staleGroup = group
        duplicateStore.mergeDuplicates(staleGroup)
        check(duplicateStore.items.count == 1, "Stale duplicate action does not resurrect removed record")

        CloudSync.shared.values = [:]
        let failingDir = root.appendingPathComponent("duplicate-failure")
        let failingDefaults = UserDefaults(suiteName: suite + ".failure")!
        defer { failingDefaults.removePersistentDomain(forName: suite + ".failure") }
        let failing = LibraryStore(directory: failingDir, defaults: failingDefaults)
        let plain = item("Same", tmdb: 101)
        var enriched = item("Same", tmdb: 102)
        enriched.posterURL = URL(string: "https://fixture.invalid/enriched")
        failing.add(contentsOf: [plain,enriched])
        check(failing.duplicateGroups().isEmpty, "Matching titles alone do not authorize a source merge")
        enriched.contentID = plain.contentID
        failing.update(enriched)
        let failureCollection = failing.createCollection(name: "Keep")!
        failing.addToCollection(failureCollection.id, item: plain)
        failing.addToQueue(plain)
        check(!failing.duplicateGroups().isEmpty, "Stable-ID duplicate fixture exists")
        let failingGroup = failing.duplicateGroups()[0]
        let originalRows = failing.items, originalQueue = failing.queueIDs, originalCollections = failing.collections
        let failingCollectionsURL = failingDir.appendingPathComponent("collections.json")
        let originalCollectionData = try Data(contentsOf: failingCollectionsURL)
        // Stable-ID duplicates share a collection key, so merging does not
        // rewrite collections. Exercise the library write rollback below.
        let failingLibraryURL = failingDir.appendingPathComponent("library.json")
        try FileManager.default.removeItem(at: failingLibraryURL)
        try FileManager.default.createDirectory(at: failingLibraryURL, withIntermediateDirectories: false)
        failing.mergeDuplicates(failingGroup)
        check(failing.items == originalRows && failing.queueIDs == originalQueue, "Library failure rolls back duplicate records and queue bridge")
        check(failing.collections == originalCollections && tryData(failingCollectionsURL) == originalCollectionData, "Library failure restores original collection file")

        // Disk failure must not advertise the unsaved state to the cloud, including
        // a debounce that was scheduled by an earlier successful mutation.
        try await Task.sleep(for: .milliseconds(750))
        store.setFavorite(false, for: [a.id,b.id])
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        let writesBeforeFailure = CloudSync.shared.writes
        store.add(item("Unsaved", tmdb: 77))
        check(store.lastPersistenceError != nil, "Save failure is visible")
        check(!store.items.contains(where: { $0.title == "Unsaved" }), "Failed save rolls memory back to durable library")
        try await Task.sleep(for: .milliseconds(750))
        check(CloudSync.shared.writes == writesBeforeFailure, "Failed write retires pending cloud publication")
        let durableIDs = store.items.map(\.id)
        let acceptedRevision = defaults.double(forKey: PrefKey.cloudLibraryRevision)
        let cloudEncoder = JSONEncoder(); cloudEncoder.dateEncodingStrategy = .iso8601
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([fresh])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = acceptedRevision + 10
        let queueBeforePull = store.queueIDs
        CloudSync.shared.values[PrefKey.libraryQueue] = try Coders.encoder.encode([fresh.id])
        store.pullSettingsDataFromCloud()
        check(store.queueIDs == queueBeforePull, "Failed library restore does not install another snapshot's queue")
        check(store.items.map(\.id) == durableIDs, "Failed cloud write leaves current library published")
        check(defaults.double(forKey: PrefKey.cloudLibraryRevision) == acceptedRevision, "Failed cloud write does not advance accepted revision")
        try FileManager.default.removeItem(at: disk)

        CloudSync.shared.values = [:]
        let corruptDir = root.appendingPathComponent("corrupt")
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let corruptFile = corruptDir.appendingPathComponent("library.json")
        try sample.write(to: corruptFile)
        let corrupt = LibraryStore(directory: corruptDir, defaults: defaults)
        corrupt.add(a)
        check(tryData(corruptFile) == sample && corrupt.lastPersistenceError != nil, "Unreadable saved library is protected from ordinary writes")
        check(!corrupt.reconcileMediaServer([fresh], connectionID: sid), "Reindex cannot overwrite recovery data")
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        CloudSync.shared.values[PrefKey.cloudLibrary] = try enc.encode([b])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = Date().timeIntervalSince1970 + 1
        corrupt.pullSettingsDataFromCloud()
        check(corrupt.items.map(\.id) == [b.id] && corrupt.lastPersistenceError == nil, "Explicit valid cloud restore recovers protected file")

        let badCollectionsDir = root.appendingPathComponent("bad-collections")
        try FileManager.default.createDirectory(at: badCollectionsDir, withIntermediateDirectories: true)
        let badCollectionsFile = badCollectionsDir.appendingPathComponent("collections.json")
        try sample.write(to: badCollectionsFile)
        CloudSync.shared.values = [:]
        let badCollections = LibraryStore(directory: badCollectionsDir, defaults: defaults)
        _ = badCollections.createCollection(name: "Should not replace recovery data")
        check(badCollections.collections.isEmpty && tryData(badCollectionsFile) == sample, "Corrupt collections do not publish or overwrite")
        check(badCollections.lastPersistenceError != nil, "Collection recovery failure is surfaced")
        CloudSync.shared.values = [:]
        let liveDir = root.appendingPathComponent("live-cloud")
        let liveDefaults = UserDefaults(suiteName: suite + ".live")!
        let live = LibraryStore(directory: liveDir, defaults: liveDefaults)
        let remoteCollection = MediaCollection(name: "From another device", createdDate: Date(timeIntervalSince1970: 1_700_000_000))
        CloudSync.shared.values[PrefKey.cloudCollections] = String(
            decoding: try cloudEncoder.encode([remoteCollection]), as: UTF8.self)
        CloudSync.shared.values[PrefKey.libraryQueue] = try Coders.encoder.encode([fresh.id])
        let writesBeforeRemote = CloudSync.shared.writes
        CloudSync.shared.externalChange.send([PrefKey.cloudCollections, PrefKey.libraryQueue])
        try await Task.sleep(for: .milliseconds(50))
        check(live.collections == [remoteCollection], "Live cloud notification applies collections")
        check(live.queueIDs == [fresh.id], "Live cloud notification applies watchlist")
        check(CloudSync.shared.writes == writesBeforeRemote, "Remote changes do not echo to iCloud")
        CloudSync.shared.values = [:]
        let reopened = LibraryStore(directory: liveDir, defaults: liveDefaults)
        check(reopened.collections == [remoteCollection], "Remote collections persist locally")
        check(reopened.queueIDs == [fresh.id], "Remote watchlist persists locally")
        var persistedPlayback: [MediaItem] = []
        reopened.playbackDidPersist = { persistedPlayback.append($0) }
        reopened.add(fresh)
        let checkpointCount = persistedPlayback.count
        reopened.markWatched(fresh)
        let marked = reopened.item(id: fresh.id)!
        check(persistedPlayback.count == checkpointCount + 1, "Watched emits a durable playback change")
        check(marked.isWatched && !marked.hasResumePoint, "Manual completion marks watched and hides resume")
        check(!reopened.queueIDs.contains(marked.id), "Manual completion still removes the watchlist item")
        check(marked.lastPlayedDate == nil && marked.lastPlayedPosition == 0 && marked.duration == nil,
              "A manual mark never fabricates playback fields")
        let markedStats = WatchStats.compute(from: [marked])
        check(markedStats.watchedAllTime == 1 && markedStats.watchedThisMonth == 1,
              "Explicit marks count as library completions")
        check(markedStats.totalHoursWatched == 0 && markedStats.playedThisWeek == 0
                && markedStats.currentStreak == 0 && markedStats.mostRecentlyPlayed == nil,
              "A manual completion does not inflate measured statistics")
        let markedRoundTrip = try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(marked))
        check(markedRoundTrip.manualWatchedAt == marked.manualWatchedAt, "Manual completion survives serialization")

        var short = item("A real 100-second short")
        check(!short.recordPlayback(position: 98.5, duration: 100, at: Date()) && short.hasResumePoint,
              "Pausing late in a real 100-second title retains its resume point")
        check(short.recordPlayback(position: 100, duration: 100, at: Date()) && !short.hasResumePoint && short.isWatched,
              "Real 100-second terminal playback stays completed without a resume point")
        let shortData = try JSONEncoder().encode(short)
        let observed = try JSONDecoder().decode(MediaItem.self, from: shortData)
        let shortStats = WatchStats.compute(from: [observed])
        check(shortStats.longestTitle?.title == short.title && shortStats.totalHoursWatched == 100.0 / 3600
                && shortStats.playedThisWeek == 1, "A genuine, recorded 100-second title contributes normally")
        var oldJSON = try JSONSerialization.jsonObject(with: shortData) as! [String: Any]
        oldJSON.removeValue(forKey: "isLegacyAmbiguousPlayback")
        var ambiguous = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        let ambiguousStats = WatchStats.compute(from: [ambiguous])
        check(ambiguous.isWatched && ambiguousStats.totalHoursWatched == 0 && ambiguousStats.playedThisWeek == 0,
              "Ambiguous legacy 100/100 records keep completion but report no invented time")
        check(!ambiguous.recordPlayback(position: 110, duration: nil, at: Date()) &&
                ambiguous.duration == nil && ambiguous.hasResumePoint,
              "Real replay does not reuse an ambiguous old 100-second runtime")

        var partiallyPlayed = item("A partially played 100-second short")
        partiallyPlayed.duration = 100
        partiallyPlayed.lastPlayedPosition = 20
        partiallyPlayed.lastPlayedDate = Date()
        reopened.add(partiallyPlayed)
        let partiallyPlayedCheckpointCount = persistedPlayback.count
        reopened.setWatched(true, for: [partiallyPlayed.id])
        let manualWithHistory = reopened.item(id: partiallyPlayed.id)!
        let partialStats = WatchStats.compute(from: [manualWithHistory])
        check(manualWithHistory.lastPlayedDate == partiallyPlayed.lastPlayedDate && manualWithHistory.isWatched,
              "Bulk manual completion preserves the real playback date")
        check(partialStats.totalHoursWatched == 20.0 / 3600 && partialStats.playedThisWeek == 1,
              "Known length does not turn partial playback into full measured time")
        check(persistedPlayback.count == partiallyPlayedCheckpointCount + 1,
              "Bulk manual completion generates a syncable durable revision")
        let beforeUnmark = persistedPlayback.count
        reopened.markUnwatched(fresh)
        check(persistedPlayback.count == beforeUnmark + 1, "Unwatched emits a durable playback change")
        check(persistedPlayback.last?.lastPlayedDate == nil && persistedPlayback.last?.manualWatchedAt == nil,
              "Mark unwatched emits a playback and manual completion reset")
        var incoming = reopened.item(id: fresh.id)!
        incoming.lastPlayedDate = Date()
        incoming.lastPlayedPosition = 15
        reopened.updateProgress(incoming, immediate: true, publishToCloud: false)
        check(persistedPlayback.count == beforeUnmark + 1, "Incoming progress does not echo to playback sync")
        reopened.usesRecordPlayback = true
        var staleMirror = incoming
        staleMirror.lastPlayedPosition = 900
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([staleMirror])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = Date().timeIntervalSince1970 + 10
        reopened.pullSettingsDataFromCloud()
        check(reopened.item(id: fresh.id)?.lastPlayedPosition == 15, "Legacy pull preserves record-backed playback")
        reopened.pushSettingsDataToCloud()
        let legacyData = CloudSync.shared.data(forKey: PrefKey.cloudLibrary)!
        let legacyDecoder = JSONDecoder()
        legacyDecoder.dateDecodingStrategy = .iso8601
        let legacyItems = try legacyDecoder.decode([MediaItem].self, from: legacyData)
        check(legacyItems.first?.lastPlayedPosition == 900, "Legacy metadata writes preserve the legacy checkpoint")
        CloudSync.shared.values = [:]
        // Two snapshots: B is the newest overall writer, not the newest writer of A.
        let aResume = item("Resume A", tmdb: 601)
        let bResume = item("Resume B", tmdb: 602)
        func playback(_ item: MediaItem, _ position: Double, _ stamp: Double?) -> MediaItem {
            var result = item
            result.duration = 1200
            result.lastPlayedPosition = position
            result.lastPlayedDate = stamp.map { Date(timeIntervalSince1970: $0) }
            return result
        }
        let syncDir = root.appendingPathComponent("snapshot-playback")
        let syncDefaults = UserDefaults(suiteName: suite + ".snapshot-playback")!
        let clock = 1_750_000_000.0
        let aLatest = playback(aResume, 300, clock + 5)
        let aOld = playback(aResume, 30, clock + 1)
        let bOld = playback(bResume, 90, clock + 2)
        let bLatest = playback(bResume, 600, clock + 8)
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([aLatest, bOld])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = clock + 6
        let syncStore = LibraryStore(directory: syncDir, defaults: syncDefaults)
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([aOld, bLatest])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = clock + 9
        CloudSync.shared.externalChange.send([PrefKey.cloudLibrary])
        try await Task.sleep(for: .milliseconds(50))
        check(syncStore.item(id: aResume.id)?.lastPlayedPosition == 300, "An unrelated newer snapshot cannot roll A back from 300 to 30")
        check(syncStore.item(id: bResume.id)?.lastPlayedPosition == 600, "The newer checkpoint for B still arrives")
        CloudSync.shared.values = [:]
        let syncReopened = LibraryStore(directory: syncDir, defaults: syncDefaults)
        check(syncReopened.item(id: aResume.id)?.lastPlayedPosition == 300, "The merged checkpoint is durable")
        let backward = playback(bResume, 200, clock + 12)
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([aOld, backward])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = clock + 13
        CloudSync.shared.externalChange.send([PrefKey.cloudLibrary])
        try await Task.sleep(for: .milliseconds(50))
        check(syncReopened.item(id: bResume.id)?.lastPlayedPosition == 200, "A newer backward seek is not replaced by a higher position")
        syncReopened.clearProgress(for: bResume.id)
        let reset = syncReopened.item(id: bResume.id)!
        check(reset.lastPlayedDate == nil && reset.playbackFreshness > backward.playbackFreshness,
              "Explicit reset persists a revision without creating a history date")
        let snapshotAfterReset = Date().timeIntervalSince1970 + 1
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([aOld, bLatest])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = snapshotAfterReset
        CloudSync.shared.externalChange.send([PrefKey.cloudLibrary])
        try await Task.sleep(for: .milliseconds(50))
        check(syncReopened.item(id: bResume.id)?.lastPlayedPosition == 0, "An unrelated newer snapshot does not resurrect cleared progress")

        // Make a local checkpoint before the delayed remote notification arrives.
        let outboundDir = root.appendingPathComponent("snapshot-outbound")
        let outboundDefaults = UserDefaults(suiteName: suite + ".snapshot-outbound")!
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([aOld, bOld])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = clock + 4
        let outbound = LibraryStore(directory: outboundDir, defaults: outboundDefaults)
        CloudSync.shared.values[PrefKey.cloudLibrary] = try cloudEncoder.encode([aOld, bLatest])
        CloudSync.shared.values[PrefKey.cloudLibraryRevision] = clock + 9
        outbound.updateProgress(playback(aResume, 300, Date().timeIntervalSince1970), immediate: true)
        check(outbound.item(id: bResume.id)?.lastPlayedPosition == 600, "An outbound update also adopts a newer remote checkpoint")
        let outboundMirror = try legacyDecoder.decode([MediaItem].self,
                                                       from: CloudSync.shared.data(forKey: PrefKey.cloudLibrary)!)
        check(outboundMirror.first(where: { $0.id == aResume.id })?.lastPlayedPosition == 300
              && outboundMirror.first(where: { $0.id == bResume.id })?.lastPlayedPosition == 600,
              "The combined outbound snapshot preserves both devices’ title updates")
        CloudSync.shared.values = [:]
        let outboundReopened = LibraryStore(directory: outboundDir, defaults: outboundDefaults)
        check(outboundReopened.item(id: bResume.id)?.lastPlayedPosition == 600, "Outbound reconciliation survives reopen")

        let queueDir = root.appendingPathComponent("queue-edits")
        let queueDefaults = UserDefaults(suiteName: suite + ".queue-edits")!
        let queue = LibraryStore(directory: queueDir, defaults: queueDefaults)
        let series = ContentID(tmdb: 603, type: .series)
        var episodeOne = item("Episode one")
        episodeOne.contentID = series
        episodeOne.episode = EpisodeRef(season: 1, number: 1)
        var episodeTwo = item("Episode two")
        episodeTwo.contentID = series
        episodeTwo.episode = EpisodeRef(season: 1, number: 2)
        // Home resume presentation uses real viewing recency, not episode
        // numbering or the percentage of each individual checkpoint.
        var laterActivity = episodeOne
        laterActivity.contentID = ContentID(imdb: "tt0000603", type: .series)
        laterActivity.lastPlayedDate = Date(timeIntervalSince1970: 500)
        laterActivity.lastPlayedPosition = 100
        laterActivity.duration = 1000
        var olderActivity = episodeTwo
        olderActivity.lastPlayedDate = Date(timeIntervalSince1970: 300)
        olderActivity.lastPlayedPosition = 900
        olderActivity.duration = 1000
        var alias = episodeTwo
        alias.contentID?.imdb = "tt0000603"
        var trackerEcho = laterActivity
        trackerEcho.id = UUID()
        trackerEcho.contentID = ContentID(tmdb: 603, type: .series)
        trackerEcho.playbackURL = URL(string: "nova-tracker://progress")!
        trackerEcho.lastPlayedDate = Date(timeIntervalSince1970: 508)
        trackerEcho.lastPlayedPosition = 10
        trackerEcho.duration = 100
        var sameTitleMovie = laterActivity
        sameTitleMovie.id = UUID()
        sameTitleMovie.episode = nil
        sameTitleMovie.contentID = ContentID(imdb: "tt0000603", type: .movie)
        let resumeRows = ContinueWatchingPolicy.preferredResumeRows(
            [olderActivity, laterActivity, trackerEcho, sameTitleMovie], aliases: [alias]
        ) { _ in nil }
        check(resumeRows.map(\.id) == [laterActivity.id, sameTitleMovie.id],
              "One latest episode per exact cross-provider title; the local echo still wins and a movie stays separate")
        check(ContinueWatchingPolicy.preferredResumeRows([olderActivity, laterActivity, trackerEcho], aliases: [alias])
            { $0 == trackerEcho.contentKey ? "tracker" : nil }.map(\.id) == [trackerEcho.id],
              "A same-episode Tracker override does not promote an older episode")
        trackerEcho.lastPlayedPosition = 25
        check(ContinueWatchingPolicy.preferredResumeRows([olderActivity, laterActivity, trackerEcho], aliases: [alias])
            { _ in nil }.map(\.id) == [trackerEcho.id],
              "A meaningfully different newer Tracker checkpoint is not attributed to a local frame")
        check(ContinueWatchingPolicy.titleGroups(contentIDs: [nil, nil]) == [[0], [1]],
              "Unknown titles are not grouped by names or empty IDs")
        alias.sourceType = .addon
        alias.posterURL = URL(string: "https://image.example.test/reference-poster.jpg")
        alias.backdropURL = URL(string: "https://image.example.test/reference-backdrop.jpg")
        let withArt = ContinueWatchingPolicy.preferredResumeRows([olderActivity, laterActivity], aliases: [alias])
            { _ in nil }
        check(withArt.first?.posterURL == alias.posterURL && withArt.first?.backdropURL == alias.backdropURL
              && withArt.first?.lastPlayedPosition == laterActivity.lastPlayedPosition,
              "A missing latest episode poster borrows exact-identity catalog art without changing its checkpoint")
        var intentionallyCleared = laterActivity
        intentionallyCleared.editedFields = [.poster]
        check(ContinueWatchingPolicy.preferredResumeRows([intentionallyCleared], aliases: [alias])
              { _ in nil }.first?.posterURL == nil, "Explicitly cleared artwork stays cleared")
        let unresolvedID = UUID()
        queue.add(contentsOf: [episodeOne, episodeTwo, aLatest])
        queueDefaults.set(try Coders.encoder.encode([episodeOne.id, unresolvedID, episodeTwo.id, aLatest.id]), forKey: PrefKey.libraryQueue)
        queue.loadQueue()
        let rowIDs = queue.queuedEntries.map(\.id)
        check(queue.queuedItems.count == 2 && rowIDs.count == 3, "Management shows both episodes, Home can still collapse the show")
        queue.moveQueueRows(rowIDs, from: IndexSet(integer: 2), to: 0)
        check(queue.queueIDs == [aLatest.id, unresolvedID, episodeOne.id, episodeTwo.id],
              "Moving a displayed title uses its ID and preserves the unresolved slot")
        queue.moveQueueRows(rowIDs, from: IndexSet(integer: 0), to: 3)
        check(queue.queueIDs == [aLatest.id, unresolvedID, episodeOne.id, episodeTwo.id], "Stale gestures cannot move a different title")
        let editedRows = queue.queuedEntries.map(\.id)
        queue.removeFromQueue(ids: [editedRows[0], editedRows[2]])
        check(queue.queueIDs == [unresolvedID, episodeOne.id], "Multiple non-adjacent removals use the same rendered list")
        check(queue.item(id: aLatest.id)?.lastPlayedPosition == 300, "Queue editing does not erase playback")
        queue.addToQueue(aLatest)
        queue.dismissFromHomeUpNext(aLatest)
        let hiddenReopened = LibraryStore(directory: queueDir, defaults: queueDefaults)
        check(!hiddenReopened.isQueued(aLatest) && hiddenReopened.item(id: aLatest.id)?.lastPlayedPosition == 300,
              "Removing from Home keeps the durable resume point")
        check(!PersonalizedHomeEngine.upNext(library: hiddenReopened).contains { $0.id == aLatest.id },
              "Home dismissal suppresses the combined card across relaunch")
        hiddenReopened.addToQueue(aLatest)
        check(PersonalizedHomeEngine.upNext(library: hiddenReopened).contains { $0.id == aLatest.id },
              "Explicit requeue reveals the card without erasing its resume point")
        hiddenReopened.dismissFromHomeUpNext(aLatest)
        hiddenReopened.updateProgress(playback(aLatest, 310, Date().timeIntervalSince1970 + 1),
                                      immediate: true, publishToCloud: false)
        check(PersonalizedHomeEngine.upNext(library: hiddenReopened).contains { $0.id == aLatest.id },
              "A later checkpoint brings a dismissed card back")
        CloudSync.shared.values = [:]
        let catalogA = item("Cloud A", tmdb: 501)
        let catalogB = item("Cloud B", tmdb: 502)
        let privateItem = item("Device source")
        let replica = LibraryStore(directory: root.appendingPathComponent("record-replica"),
                                   defaults: UserDefaults(suiteName: suite + ".record-replica")!)
        replica.add(catalogA)
        replica.add(catalogB)
        replica.add(privateItem)
        let records = replica.cloudLibraryRecords()
        check(records.count == 4, "Portable library items and favorites sync independently")
        let remoteItems = records.compactMap { record -> MediaItem? in
            if case .item(_, let item) = record { return item }
            return nil
        }
        check(remoteItems.allSatisfy { $0.playbackURL.scheme == "nova" && $0.lastPlayedDate == nil },
              "Library records carry catalog references and exclude playback URLs and history")
        let sharedCollection = UUID()
        let header = CloudLibraryRecord.collection(sharedCollection, .init(
            name: "Concurrent edits", systemImage: "folder", createdDate: Date(timeIntervalSince1970: 1_700_000_000)))
        let memberA = CloudLibraryRecord.membership(sharedCollection, catalogA.contentKey, 0)
        let memberB = CloudLibraryRecord.membership(sharedCollection, catalogB.contentKey, 0)
        replica.applyCloudLibraryRecords([memberB, header, memberA, .favorite(catalogA.contentKey, true),
                                          .watchlist(catalogB.contentKey, 0)])
        check(replica.collections.first?.contentKeys == [catalogA.contentKey, catalogB.contentKey],
              "Independent collection additions survive an ordering tie")
        check(replica.isQueued(catalogB), "Watchlist records resolve to the local item ID")
        check(replica.item(id: catalogA.id)?.isFavorite == true, "Favorite records update independently")
        replica.applyCloudLibraryRecords([header, memberA.tombstone, memberB])
        check(replica.collections.first?.contentKeys == [catalogB.contentKey], "Membership tombstones remove only their own item")
        check(replica.item(id: privateItem.id) != nil, "Cloud merges retain device-local sources")
        do {
            let request = NovaCollectionBuildRequest(query: "Build me a collection of Marvel movies in order")
            check(request.name == "Marvel movies in order" && request.kind == .movie, "Builder extracts name and movie scope")
            check(request.providerPrompt.contains("release order") && request.providerPrompt.contains("story order"), "Builder provides watch-order policy")
            let older = CatalogItem(contentID: ContentID(tmdb: 801, type: .movie), title: "A: Film", year: 1990)
            let newer = CatalogItem(contentID: ContentID(tmdb: 802, type: .movie), title: "A: Film", year: 2020)
            let sameNameShow = CatalogItem(contentID: ContentID(tmdb: 803, type: .series), title: "A Film", year: 2020)
            check(request.match("A Film", in: [older, newer]) == nil, "Ambiguous remakes aren't saved")
            check(request.match("A Film (2020)", in: [older, newer, sameNameShow])?.id == newer.id, "Exact match respects year and media kind")
            check(request.match("The A Film", in: [older, newer]) == nil, "Builder never accepts fuzzy title search results")
            check(request.match("A Film", in: [sameNameShow, older, older])?.id == older.id, "Duplicate catalog responses do not create false ambiguity")

            CloudSync.shared.values = [:]
            let builderDirectory = root.appendingPathComponent("ai-builder")
            let builder = LibraryStore(directory: builderDirectory, defaults: defaults)
            builder.add(a)
            let saved = builder.saveBuiltCollection(name: "Ordered", items: [b, a, b])!
            check(saved.contentKeys == [b.contentKey, a.contentKey], "Builder saves provider order and removes duplicates")
            check(builder.items(in: saved).map(\.contentKey) == saved.contentKeys, "Collection view consumes the saved order")
            check(builder.saveBuiltCollection(name: "ordered", items: [b, a])?.id == saved.id, "Re-running a build reuses the same named collection")
            check(builder.saveBuiltCollection(name: "Ordered", items: [a, b])?.name == "Ordered (2)", "A new order never overwrites an existing collection")
            check(builder.saveBuiltCollection(name: "Empty", items: []) == nil && builder.collections.count == 2, "No empty AI collection can appear")
            let reopened = LibraryStore(directory: builderDirectory, defaults: defaults)
            check(reopened.collections.first?.contentKeys == [b.contentKey, a.contentKey], "Builder membership order survives reopening")
            check(reopened.item(id: a.id)?.playbackURL == a.playbackURL, "Builder preserves existing player's source")
        }
        // A newer portable Tracker marker has no real URL or duration. It can
        // win the Continue Watching display but should not erase local Resume.
        var marqueeLocal = item("Visible Marquee Fixture", tmdb: 903)
        marqueeLocal.playbackURL = URL(string: "https://media.example.invalid/movie.mp4")!
        marqueeLocal.lastPlayedDate = Date(timeIntervalSince1970: 500)
        marqueeLocal.duration = 100
        marqueeLocal.lastPlayedPosition = 42
        var trackerMarker = marqueeLocal
        trackerMarker.id = UUID()
        trackerMarker.playbackURL = URL(string: "nova-tracker://progress")!
        trackerMarker.lastPlayedDate = Date(timeIntervalSince1970: 600)
        trackerMarker.lastPlayedPosition = 72
        var hiddenMarquee = marqueeLocal
        hiddenMarquee.id = UUID()
        hiddenMarquee.isHidden = true
        hiddenMarquee.lastPlayedDate = Date(timeIntervalSince1970: 700)
        let candidates = [trackerMarker, hiddenMarquee, marqueeLocal]
        let chosen = PersonalizedHomeEngine.marqueeResume(items: candidates) { _ in false }
        check(chosen?.id == marqueeLocal.id && chosen?.lastPlayedPosition == 42,
              "Marquee retains a real local checkpoint despite newer hidden and Tracker rows")
        check(PersonalizedHomeEngine.marqueeResume(items: candidates) { $0.id == marqueeLocal.id } == nil,
              "Marquee never resurrects a dismissed resume candidate")
        var unstartedMarquee = marqueeLocal
        unstartedMarquee.id = UUID()
        unstartedMarquee.lastPlayedPosition = 0
        check(PersonalizedHomeEngine.marqueeFeatured(items: candidates + [unstartedMarquee])?.id == unstartedMarquee.id,
              "Marquee fallback excludes hidden, in-progress, and non-playable entries")
        print("PASS: \(count) library reliability checks")
    }
    static func tryData(_ file: URL) -> Data? { try? Data(contentsOf: file) }
}
