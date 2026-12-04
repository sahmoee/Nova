//
//  PersonalizedHomeEngine.swift
//  Nova
//
//  On-device personalization for the Apple TV-style Home experience. It creates
//  useful rails from the user's own library without sending viewing history away.
//

import Foundation

enum HomeArtworkMotionPolicy {
    static func reduced(system: Bool, preferences: AppleTVExperiencePreferences) -> Bool {
        system || preferences.reduceArtworkMotion
    }

    static func rotates(system: Bool, preferences: AppleTVExperiencePreferences) -> Bool {
        preferences.autoAdvanceHero && !reduced(system: system, preferences: preferences)
    }
}

enum SmartHomeRailKind: String, Hashable {
    case topPicks
    case finishTonight
    case becauseYouWatched
    case bingeNext
    case unwatchedFavorites
    case highQuality
    case personalMedia
    case recentlyWatched
    case rediscover
    case recentlyAdded
}

struct SmartHomeRail: Identifiable, Hashable {
    let kind: SmartHomeRailKind
    let title: String
    let subtitle: String?
    let systemImage: String
    let items: [MediaItem]

    var id: String { kind.rawValue }
}

enum PersonalizedHomeEngine {
    @MainActor
    static func rails(library: LibraryStore, profile: ViewingProfile) -> [SmartHomeRail] {
        let visible = library.items.filter { !$0.isHidden }
        guard !visible.isEmpty else { return [] }

        var rails: [SmartHomeRail] = []
        append(&rails, kind: .topPicks,
               title: "Top Picks for \(profile.name)",
               subtitle: "Based on favorites, queue, and recent viewing",
               systemImage: "sparkles.tv",
               items: topPicks(from: visible, library: library, profile: profile))

        append(&rails, kind: .finishTonight,
               title: "Finish Tonight",
               subtitle: "In-progress titles with a manageable amount left",
               systemImage: "moon.stars.fill",
               items: finishTonight(from: visible))

        if let anchor = library.recentlyWatched.first {
            append(&rails, kind: .becauseYouWatched,
                   title: "Because You Watched \(anchor.seriesTitle ?? anchor.title)",
                   subtitle: "Similar titles already available in your library",
                   systemImage: "wand.and.stars",
                   items: becauseYouWatched(anchor: anchor, candidates: visible))
        }

        append(&rails, kind: .bingeNext,
               title: "Binge Next",
               subtitle: "Series and episodes ready to continue",
               systemImage: "rectangle.stack.badge.play.fill",
               items: bingeNext(from: visible))

        append(&rails, kind: .unwatchedFavorites,
               title: "Favorites You Haven’t Finished",
               subtitle: nil,
               systemImage: "star.fill",
               items: visible.filter { $0.isFavorite && !$0.isWatched })

        append(&rails, kind: .highQuality,
               title: "4K & High Quality",
               subtitle: "The best-quality copies in your library",
               systemImage: "4k.tv.fill",
               items: highQuality(from: visible))

        append(&rails, kind: .personalMedia,
               title: "Personal & Network Media",
               subtitle: "SMB shares and direct links",
               systemImage: "externaldrive.connected.to.line.below",
               items: visible.filter { $0.sourceType == .smb || $0.sourceType == .directURL })

        append(&rails, kind: .recentlyWatched,
               title: "Watch History",
               subtitle: "Jump back into something you played recently",
               systemImage: "clock.arrow.circlepath",
               items: library.recentlyWatched)

        append(&rails, kind: .rediscover,
               title: "Rediscover Your Library",
               subtitle: "Older additions you have not watched yet",
               systemImage: "arrow.triangle.2.circlepath",
               items: rediscover(from: visible))

        append(&rails, kind: .recentlyAdded,
               title: "Recently Added",
               subtitle: nil,
               systemImage: "clock.badge.plus",
               items: library.recentlyAdded)

        return rails
    }

    @MainActor
    static func upNext(library: LibraryStore) -> [MediaItem] {
        deduplicated(library.continueWatching + library.queuedItems)
            .filter { !library.isDismissedFromHomeUpNext($0) }
    }

    /// A tracker-only row can win the display merge without owning a playable
    /// URL or a position in seconds. Pick Resume separately from the local
    /// library so that row cannot displace a real checkpoint.
    static func marqueeResume(items: [MediaItem],
                              isDismissed: (MediaItem) -> Bool) -> MediaItem? {
        items.reduce(nil as MediaItem?) { current, candidate in
            guard isMarqueePlayable(candidate), candidate.hasResumePoint, !isDismissed(candidate) else {
                return current
            }
            guard let current else { return candidate }
            let currentDate = current.lastPlayedDate ?? .distantPast
            let candidateDate = candidate.lastPlayedDate ?? .distantPast
            if currentDate != candidateDate { return candidateDate > currentDate ? candidate : current }
            return candidate.contentKey < current.contentKey ? candidate : current
        }
    }

    static func marqueeFeatured(items: [MediaItem]) -> MediaItem? {
        items.lazy.filter { isMarqueePlayable($0) && !$0.hasResumePoint }.max { a, b in
            if a.addedDate != b.addedDate { return a.addedDate < b.addedDate }
            return a.contentKey > b.contentKey
        }
    }

    private static func isMarqueePlayable(_ item: MediaItem) -> Bool {
        guard !item.isHidden, item.sourceType != .liveTV,
              let scheme = item.playbackURL.scheme?.lowercased() else { return false }
        return ["file", "http", "https", "smb", "rtsp", "rtmp"].contains(scheme)
    }

    /// Produces a Home feed where a title appears only once across all rails. A
    /// small library should become a short, useful feed instead of repeating the
    /// same artwork under several slightly different headings.
    @MainActor
    static func distinctRails(library: LibraryStore,
                              profile: ViewingProfile,
                              excluding excludedItems: [MediaItem] = []) -> [SmartHomeRail] {
        var seen = Set(excludedItems.map(displayIdentity))
        return rails(library: library, profile: profile).compactMap { rail in
            let uniqueItems = rail.items.filter { seen.insert(displayIdentity($0)).inserted }
            guard !uniqueItems.isEmpty else { return nil }
            return SmartHomeRail(kind: rail.kind,
                                 title: rail.title,
                                 subtitle: rail.subtitle,
                                 systemImage: rail.systemImage,
                                 items: uniqueItems)
        }
    }

    private static func append(_ rails: inout [SmartHomeRail],
                               kind: SmartHomeRailKind,
                               title: String,
                               subtitle: String?,
                               systemImage: String,
                               items: [MediaItem]) {
        let collapsed = deduplicated(items).prefix(20).map { $0 }
        guard !collapsed.isEmpty else { return }
        rails.append(SmartHomeRail(kind: kind,
                                   title: title,
                                   subtitle: subtitle,
                                   systemImage: systemImage,
                                   items: collapsed))
    }

    @MainActor
    private static func topPicks(from items: [MediaItem],
                                 library: LibraryStore,
                                 profile: ViewingProfile) -> [MediaItem] {
        let queue = Set(library.queueIDs)
        let preferred = Set(profile.preferredTags.map { $0.lowercased() })
        return items
            .filter { !$0.isWatched }
            .sorted { score($0, queue: queue, preferred: preferred) > score($1, queue: queue, preferred: preferred) }
    }

    private static func score(_ item: MediaItem, queue: Set<UUID>, preferred: Set<String>) -> Int {
        var value = 0
        if item.isFavorite { value += 40 }
        if queue.contains(item.id) { value += 35 }
        if item.hasResumePoint { value += 30 }
        if item.isSeries { value += 8 }
        if item.posterURL != nil { value += 4 }
        if item.addedDate > Date().addingTimeInterval(-60 * 60 * 24 * 30) { value += 12 }
        if item.tags.contains(where: { preferred.contains($0.lowercased()) }) { value += 28 }
        if let played = item.lastPlayedDate {
            value += max(0, 14 - Calendar.current.dateComponents([.day], from: played, to: Date()).day.orZero)
        }
        return value
    }

    private static func finishTonight(from items: [MediaItem]) -> [MediaItem] {
        items.filter { item in
            guard item.hasResumePoint, let duration = item.duration, duration > 0 else { return false }
            let remaining = duration - item.lastPlayedPosition
            return remaining > 0 && remaining <= 2.5 * 60 * 60
        }
        .sorted { remaining($0) < remaining($1) }
    }

    private static func remaining(_ item: MediaItem) -> TimeInterval {
        max((item.duration ?? .greatestFiniteMagnitude) - item.lastPlayedPosition, 0)
    }

    private static func becauseYouWatched(anchor: MediaItem, candidates: [MediaItem]) -> [MediaItem] {
        let anchorTags = Set(anchor.tags.map { $0.lowercased() })
        return candidates
            .filter { $0.contentKey != anchor.contentKey && !$0.isWatched }
            .sorted { similarity($0, anchor: anchor, anchorTags: anchorTags) > similarity($1, anchor: anchor, anchorTags: anchorTags) }
    }

    private static func similarity(_ item: MediaItem, anchor: MediaItem, anchorTags: Set<String>) -> Int {
        var value = 0
        if item.sourceType == anchor.sourceType { value += 5 }
        if item.isSeries == anchor.isSeries { value += 12 }
        if item.isFavorite { value += 7 }
        let overlap = item.tags.map { $0.lowercased() }.filter(anchorTags.contains).count
        value += overlap * 20
        if let a = anchor.metadata.year, let b = item.metadata.year, abs(a - b) <= 5 { value += 4 }
        if item.seriesTitle != nil, item.seriesTitle == anchor.seriesTitle { value += 30 }
        return value
    }

    private static func bingeNext(from items: [MediaItem]) -> [MediaItem] {
        let series = items.filter { $0.isSeries && !$0.isWatched }
            .sorted {
                if $0.hasResumePoint != $1.hasResumePoint { return $0.hasResumePoint }
                return ($0.lastPlayedDate ?? $0.addedDate) > ($1.lastPlayedDate ?? $1.addedDate)
            }
        return deduplicated(series)
    }

    private static func highQuality(from items: [MediaItem]) -> [MediaItem] {
        items.filter { item in
            let quality = (item.metadata.resolution ?? "").lowercased()
            return quality.contains("4k") || quality.contains("2160") || quality.contains("uhd") || quality.contains("1080")
        }
        .sorted { qualityScore($0) > qualityScore($1) }
    }

    private static func qualityScore(_ item: MediaItem) -> Int {
        let quality = (item.metadata.resolution ?? "").lowercased()
        if quality.contains("4k") || quality.contains("2160") || quality.contains("uhd") { return 3 }
        if quality.contains("1080") { return 2 }
        if quality.contains("720") { return 1 }
        return 0
    }

    private static func rediscover(from items: [MediaItem]) -> [MediaItem] {
        items.filter { !$0.isWatched && !$0.hasResumePoint }
            .sorted { $0.addedDate < $1.addedDate }
    }

    private static func deduplicated(_ items: [MediaItem]) -> [MediaItem] {
        var seen = Set<String>()
        return items.filter { seen.insert(displayIdentity($0)).inserted }
    }

    private static func displayIdentity(_ item: MediaItem) -> String {
        LibraryMutationPolicy.visibleIdentity(item)
    }
}

/// Continue Watching presents one title, not one row per checkpoint. An
/// IMDb-only record can join a TMDB-only record through a record carrying both
/// exact identifiers. A shared title string alone is never a match.
enum ContinueWatchingPolicy {
    static func titleGroups(contentIDs: [ContentID?], fallbackKeys: [String] = []) -> [[Int]] {
        var parents = Array(contentIDs.indices)
        var owners: [String: Int] = [:]

        func root(_ index: Int) -> Int {
            var i = index
            while parents[i] != i {
                parents[i] = parents[parents[i]]
                i = parents[i]
            }
            return i
        }

        for (index, id) in contentIDs.enumerated() {
            var keys: [String] = []
            if let id {
                let prefix = id.type.rawValue + ":"
                if let imdb = id.imdb?.lowercased(), imdb.hasPrefix("tt"),
                   imdb.count > 2, imdb.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) {
                    keys.append(prefix + "imdb:" + imdb)
                }
                if let tmdb = id.tmdb, tmdb > 0 { keys.append(prefix + "tmdb:" + String(tmdb)) }
                if let trakt = id.trakt, trakt > 0 { keys.append(prefix + "trakt:" + String(trakt)) }
                if keys.isEmpty, let addonID = id.addonItemID, !addonID.isEmpty {
                    keys.append(prefix + "addon:" + addonID)
                }
            }
            if keys.isEmpty, fallbackKeys.indices.contains(index), !fallbackKeys[index].isEmpty {
                keys.append("local:" + fallbackKeys[index])
            }
            for key in keys {
                if let owner = owners[key] {
                    let first = root(owner)
                    let second = root(index)
                    if first != second { parents[max(first, second)] = min(first, second) }
                } else { owners[key] = index }
            }
        }

        var groups: [Int: [Int]] = [:]
        for index in contentIDs.indices { groups[root(index), default: []].append(index) }
        return groups.keys.sorted().compactMap { groups[$0] }
    }

    /// A Tracker echo of this device's exact checkpoint must not replace the
    /// playable local row or its genuine frame with a synthetic percent-only row.
    static func equivalentCheckpoint(_ local: MediaItem, _ tracker: MediaItem) -> Bool {
        guard local.hasResumePoint, let duration = local.duration, duration > 0,
              let a = local.lastPlayedDate, let b = tracker.lastPlayedDate,
              abs(a.timeIntervalSince(b)) <= 30 else { return false }
        // Tracker uses percentage, often rounded to one decimal place.
        return abs(local.lastPlayedPosition - tracker.lastPlayedPosition * duration / 100)
            <= max(0.75, duration * 0.0005)
    }

    /// Determine episode priority using the latest activity before allowing the
    /// viewer's saved Library/Tracker position choice to resolve that same episode.
    static func preferredResumeRows(_ items: [MediaItem], aliases: [MediaItem] = [],
                                    authority: (String) -> String?) -> [MediaItem] {
        let all = items + aliases
        let groups = titleGroups(contentIDs: all.map { item in
            item.contentID.map { value in
                var id = value
                if item.isSeries { id.type = .series }
                return id
            }
        }, fallbackKeys: all.map(LibraryMutationPolicy.visibleIdentity))
        func newer(_ a: MediaItem, _ b: MediaItem) -> Bool {
            let ad = a.lastPlayedDate ?? .distantPast
            let bd = b.lastPlayedDate ?? .distantPast
            if ad != bd { return ad > bd }
            let ar = a.playbackURL.scheme == "nova-tracker"
            let br = b.playbackURL.scheme == "nova-tracker"
            if ar != br { return !ar }
            if a.contentKey != b.contentKey { return a.contentKey < b.contentKey }
            return a.id.uuidString < b.id.uuidString
        }

        var ranked: [(item: MediaItem, newest: MediaItem)] = []
        for group in groups {
            let resumeIndices = group.filter { $0 < items.count }
            let candidates = resumeIndices.map { items[$0] }
            let sorted = candidates.sorted(by: newer)
            guard let newest = sorted.first else { continue }
            var selected = newest
            if let local = sorted.first(where: { $0.playbackURL.scheme != "nova-tracker"
                                  && $0.hasResumePoint && $0.episode == newest.episode }),
               let tracker = sorted.first(where: { $0.playbackURL.scheme == "nova-tracker"
                                     && $0.episode == newest.episode }) {
                let positionChoice = authority(tracker.contentKey) ?? authority(local.contentKey)
                if positionChoice == "tracker" { selected = tracker }
                else if positionChoice == "library" || equivalentCheckpoint(local, tracker) { selected = local }
            }

            if selected.posterURL == nil || selected.backdropURL == nil {
                // Borrow normal catalog art, not another episode's screenshot.
                // Captured resume stills remain keyed to the selected checkpoint.
                let mayFillPoster = selected.posterURL == nil && selected.editedFields?.contains(.poster) != true
                let mayFillBackdrop = selected.backdropURL == nil && selected.editedFields?.contains(.backdrop) != true
                for index in group {
                    let donor = all[index]
                    guard donor.episode == nil || donor.sourceType == .addon || donor.sourceType == .trakt else { continue }
                    if mayFillPoster && selected.posterURL == nil { selected.posterURL = donor.posterURL }
                    if mayFillBackdrop && selected.backdropURL == nil { selected.backdropURL = donor.backdropURL }
                }
            }
            ranked.append((item: selected, newest: newest))
        }
        ranked.sort { newer($0.newest, $1.newest) }
        return ranked.map { $0.item }
    }
}

private extension Optional where Wrapped == Int {
    var orZero: Int { self ?? 0 }
}
