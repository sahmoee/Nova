import Foundation

/// The collection builder accepts only exact, unambiguous catalog matches.
struct NovaCollectionBuildRequest: Sendable {
    static let titleLimit = 24
    let query: String

    var kind: ContentType? {
        let terms = Set(Self.titleKey(query).split(separator: " "))
        let movies = !terms.isDisjoint(with: ["movie", "movies", "film", "films"])
        let shows = !terms.isDisjoint(with: ["series", "show", "shows", "tv"])
        if movies == shows { return nil }
        return movies ? .movie : .series
    }

    var name: String {
        let subject = query.replacingOccurrences(
            of: #"(?i)^\s*(?:(?:please\s+)?(?:build|create|make)\s+(?:me\s+)?)?(?:(?:a|one)\s+)?collection\s+(?:of|for)\s+"#,
            with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let label = String(subject.prefix(96))
        if let first = label.first { return first.uppercased() + label.dropFirst() }
        return "AI Collection"
    }

    var providerPrompt: String {
        """
        Build one ordered collection of real released movies and TV shows for this request.
        Respect its scope and count, up to \(Self.titleLimit) titles. For unspecified watch order use release order; use story order if explicitly requested.
        Return exact catalog titles in order, without duplicates. For an ambiguous title, append the release year in parentheses if possible.
        Request: \(query.prefix(850))
        """
    }

    static func titleKey(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func titleAndYear(_ raw: String) -> (String, Int?) {
        guard let match = raw.range(of: #"\s+\(\d{4}\)$"#, options: .regularExpression) else { return (raw, nil) }
        return (String(raw[..<match.lowerBound]), Int(raw.suffix(5).dropLast()))
    }

    func match(_ raw: String, in candidates: [CatalogItem]) -> CatalogItem? {
        let (title, year) = Self.titleAndYear(raw)
        let expected = Self.titleKey(title)
        let desiredKind = kind
        var seen = Set<String>()
        let exact = candidates.filter {
            Self.titleKey($0.title) == expected && (year == nil || $0.year == year)
                && (desiredKind == nil || $0.contentID.type == desiredKind) && seen.insert($0.id).inserted
        }
        return exact.count == 1 ? exact.first : nil
    }
}

/// Pure library mutations shared by device code and local regression fixtures.
enum LibraryMutationPolicy {
    struct Reconciliation {
        var items: [MediaItem]
        var renamedKeys: [String: String]
    }

    static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }

    static func orderedValues<Key: Hashable, Value>(keys: [Key], values: [Value], key: (Value) -> Key) -> [Value] {
        var lookup: [Key: Value] = [:]
        for value in values where lookup[key(value)] == nil { lookup[key(value)] = value }
        return unique(keys).compactMap { lookup[$0] }
    }

    static func moving<T>(_ values: [T], from source: IndexSet, to destination: Int) -> [T]? {
        guard !source.isEmpty, destination >= 0, destination <= values.count,
              source.allSatisfy({ values.indices.contains($0) }) else { return nil }
        let moved = source.map { values[$0] }
        var remaining = values.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let adjusted = destination - source.filter { $0 < destination }.count
        remaining.insert(contentsOf: moved, at: adjusted)
        return remaining
    }

    static func location(_ item: MediaItem) -> MediaSourceLocation {
        MediaSourceLocation(sourceType: item.sourceType, playbackURL: item.playbackURL,
                            mediaServerID: item.metadata.mediaServerID,
                            mediaServerItemID: item.metadata.mediaServerItemID)
    }

    /// Display identity shared by Home, library grouping and tvOS poster IDs.
    /// A name alone cannot prove two series are the same work.
    static func visibleIdentity(_ item: MediaItem) -> String {
        let kind = item.isSeries ? "series" : "movie"
        if let contentID = item.contentID, !contentID.stableKey.hasPrefix("unknown:") {
            return "\(kind):\(contentID.type.rawValue):\(contentID.stableKey)"
        }
        if item.isSeries, item.episode == nil,
           let server = item.metadata.mediaServerID,
           let sourceID = item.metadata.mediaServerItemID, !sourceID.isEmpty {
            return "series:server:\(server):\(sourceID)"
        }
        let url = item.playbackURL.absoluteString
        if !item.isSeries, !url.isEmpty,
           item.playbackURL.scheme != "nova", item.playbackURL.scheme != "nova-tracker" {
            return "movie:source:\(item.sourceType.rawValue):\(url)"
        }
        return "item:\(item.id)"
    }

    static func safeMergeKey(_ item: MediaItem) -> String {
        // Never combine a real network file with an internet/catalog source,
        // or conflate different files or shares with the same catalog title.
        if item.sourceType == .smb, let share = item.metadata.smbShareID,
           let path = item.metadata.smbPath, !path.isEmpty {
            return "smb:\(share.uuidString):" + path.split(separator: "/").joined(separator: "/")
        }
        let key = item.contentKey
        // Keep legacy collection keys stable while refusing to merge by an
        // inferred title or series name during new imports/reconciliation.
        if key.hasPrefix("title:") || key.hasPrefix("series:") { return "item:\(item.id)" }
        if key.hasPrefix("imdb:"), let type = item.contentID?.type {
            return "\(type.rawValue):\(key)"
        }
        return key
    }

    static func merged(_ incoming: MediaItem, preserving existing: MediaItem,
                       refreshingSource: Bool = false) -> MediaItem {
        // An import can discover a copy without taking authority over the
        // viewer's title, source, progress, subtitle choices, or local metadata.
        var updated = refreshingSource ? incoming : existing
        updated.id = existing.id
        updated.isFavorite = existing.isFavorite
        updated.addedDate = existing.addedDate
        updated.lastPlayedPosition = existing.lastPlayedPosition
        updated.lastPlayedDate = existing.lastPlayedDate
        updated.playbackRevision = existing.playbackRevision
        updated.duration = refreshingSource
            ? (MediaReliabilityPolicy.validDuration(incoming.duration) ?? existing.duration)
            : (MediaReliabilityPolicy.validDuration(existing.duration) ?? incoming.duration)
        updated.subtitleOffset = existing.subtitleOffset
        updated.tags = existing.tags
        updated.isHidden = existing.isHidden
        updated.legalAccessConfirmed = existing.legalAccessConfirmed
        updated.editedFields = existing.editedFields
        if existing.editedFields?.contains(.title) == true { updated.title = existing.title }
        if existing.editedFields?.contains(.poster) == true {
            updated.posterURL = existing.posterURL
        } else if updated.posterURL == nil { updated.posterURL = refreshingSource ? existing.posterURL : incoming.posterURL }
        if existing.editedFields?.contains(.backdrop) == true {
            updated.backdropURL = existing.backdropURL
        } else if updated.backdropURL == nil { updated.backdropURL = refreshingSource ? existing.backdropURL : incoming.backdropURL }
        if existing.editedFields?.contains(.subtitles) == true {
            updated.subtitles = existing.subtitles
        } else if updated.subtitles.isEmpty { updated.subtitles = refreshingSource ? existing.subtitles : incoming.subtitles }
        if updated.skipSegments.isEmpty { updated.skipSegments = refreshingSource ? existing.skipSegments : incoming.skipSegments }
        if !refreshingSource {
            if updated.title.isEmpty { updated.title = incoming.title }
            if updated.contentID == nil { updated.contentID = incoming.contentID }
            if updated.episode == nil { updated.episode = incoming.episode }
            if updated.seriesTitle == nil { updated.seriesTitle = incoming.seriesTitle }
            if updated.metadata.filename == nil { updated.metadata.filename = incoming.metadata.filename }
            if updated.metadata.fileSize == nil { updated.metadata.fileSize = incoming.metadata.fileSize }
            if updated.metadata.codec == nil { updated.metadata.codec = incoming.metadata.codec }
            if updated.metadata.resolution == nil { updated.metadata.resolution = incoming.metadata.resolution }
            if updated.metadata.year == nil { updated.metadata.year = incoming.metadata.year }
        }

        let primary = location(updated)
        // Prefer newly refreshed alternate URLs over stale copies with the same server identity.
        var seen: Set<String> = [primary.identity]
        updated.alternateSources = (refreshingSource
            ? incoming.alternateSources + [location(existing)] + existing.alternateSources
            : incoming.alternateSources + existing.alternateSources + [location(incoming)])
            .filter { seen.insert($0.identity).inserted }
        return updated
    }

    /// O(existing + incoming) lookup work, with one published array at the call site.
    static func adding(_ incoming: [MediaItem], to existing: [MediaItem]) -> [MediaItem] {
        var result = existing
        var positions: [String: Int] = [:]
        for (index, item) in result.enumerated() where positions[safeMergeKey(item)] == nil { positions[safeMergeKey(item)] = index }
        var appended = 0
        for item in incoming {
            if let index = positions[safeMergeKey(item)] { result[index] = merged(item, preserving: result[index]) }
            else { positions[safeMergeKey(item)] = result.count; result.append(item); appended += 1 }
        }
        // Match single-add insertion semantics: the final newly added title leads.
        return Array(result.suffix(appended).reversed()) + result.dropLast(appended)
    }

    static func reconcile(_ incoming: [MediaItem], existing: [MediaItem], connectionID: UUID) -> Reconciliation {
        // A caller error must not make another server's rows look like this one's live inventory.
        let incoming = incoming.filter { $0.metadata.mediaServerID == connectionID && $0.metadata.mediaServerItemID?.isEmpty == false }
        let liveIDs = Set(incoming.compactMap(\.metadata.mediaServerItemID))
        var result = existing.compactMap { original -> MediaItem? in
            var item = original
            item.alternateSources.removeAll {
                $0.mediaServerID == connectionID && !liveIDs.contains($0.mediaServerItemID ?? "")
            }
            guard item.metadata.mediaServerID == connectionID,
                  !liveIDs.contains(item.metadata.mediaServerItemID ?? "") else { return item }
            guard let fallback = item.alternateSources.first else { return nil }
            item.alternateSources.removeFirst()
            item.sourceType = fallback.sourceType
            item.playbackURL = fallback.playbackURL
            item.metadata.mediaServerID = fallback.mediaServerID
            item.metadata.mediaServerItemID = fallback.mediaServerItemID
            return item
        }
        var positions: [String: Int] = [:]
        var nativePositions: [String: Int] = [:]
        for (index, item) in result.enumerated() {
            if positions[safeMergeKey(item)] == nil { positions[safeMergeKey(item)] = index }
            for source in [location(item)] + item.alternateSources where source.mediaServerID == connectionID {
                nativePositions[source.identity] = index
            }
        }
        var renamed: [String: String] = [:]
        for item in incoming {
            if let index = nativePositions[location(item).identity] ?? positions[safeMergeKey(item)] {
                let oldKey = result[index].contentKey
                let oldMergeKey = safeMergeKey(result[index])
                result[index] = merged(item, preserving: result[index], refreshingSource: true)
                if oldKey != item.contentKey {
                    renamed[oldKey] = item.contentKey
                    if positions[oldMergeKey] == index { positions.removeValue(forKey: oldMergeKey) }
                }
                positions[safeMergeKey(item)] = index
                nativePositions[location(item).identity] = index
            } else {
                positions[safeMergeKey(item)] = result.count
                nativePositions[location(item).identity] = result.count
                result.append(item)
            }
        }
        result.sort {
            $0.addedDate != $1.addedDate ? $0.addedDate > $1.addedDate : $0.id.uuidString < $1.id.uuidString
        }
        return Reconciliation(items: result, renamedKeys: renamed)
    }

    static func remapping(_ collections: [MediaCollection], keys: [String: String]) -> [MediaCollection] {
        guard !keys.isEmpty else { return collections }
        return collections.map { collection in
            var result = collection
            result.contentKeys = unique(collection.contentKeys.map { key in
                var value = key
                var seen = Set<String>()
                while let next = keys[value], seen.insert(value).inserted { value = next }
                return value
            })
            return result
        }
    }

    static func normalizedTag(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func duplicateKey(_ item: MediaItem) -> String {
        let type = item.isSeries ? "series" : (item.sourceType == .liveTV ? "tv" : "movie")
        if let imdb = item.contentID?.imdb, !imdb.isEmpty { return "\(type):imdb:\(imdb)" }
        if let tmdb = item.contentID?.tmdb, tmdb > 0 { return "\(type):tmdb:\(tmdb)" }
        // A matching title/year is not stable identity. Leave unmatched copies
        // individually selectable instead of offering a false duplicate merge.
        return "item:\(item.id)"
    }
}

/// Saved source capability only. A catalog placeholder is never availability.
enum TrackerSourceAvailability {
    static func labels(for title: CatalogItem, items: [MediaItem],
                       smbShareIDs: Set<UUID>, serverIDs: Set<UUID>) -> [String] {
        let matches = items.filter {
            $0.contentID?.stableKey == title.contentID.stableKey &&
            $0.contentID?.type == title.contentID.type
        }
        return Array(Set(matches.flatMap { item -> [String] in
            let sources = [LibraryMutationPolicy.location(item)] + item.alternateSources
            return sources.compactMap { source in
                guard source.playbackURL.scheme != "nova",
                      source.playbackURL.scheme != "nova-tracker" else { return nil }
                switch source.sourceType {
                case .directURL:
                    return ["http", "https", "file"].contains(source.playbackURL.scheme ?? "")
                        ? source.sourceType.displayName : nil
                case .smb:
                    return item.metadata.smbShareID.map {
                        smbShareIDs.contains($0) ? source.sourceType.displayName : nil
                    } ?? nil
                case .jellyfin, .plex, .emby:
                    return source.mediaServerID.map {
                        serverIDs.contains($0) ? source.sourceType.displayName : nil
                    } ?? nil
                default:
                    return nil
                }
            }
        })).sorted()
    }
}

extension MediaItem {
    /// Used as the real tvOS Library ForEach identity and its stable sort tie.
    var tvLibraryDisplayID: String {
        isSeries ? LibraryMutationPolicy.visibleIdentity(self) : id.uuidString
    }
}
