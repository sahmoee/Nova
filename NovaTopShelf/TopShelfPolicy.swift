import Foundation
#if os(tvOS)
import TVServices
#endif

enum TopShelfPolicy {
    static let optInKey = "nova.tvos.topShelf.profileOptIn"

    static func canPublish(optedIn: Bool, guest: Bool, profileCount: Int, kids: Bool) -> Bool {
        optedIn && !guest && profileCount == 1 && !kids
    }

    static func publicSnapshot(_ snapshot: WidgetSnapshot) -> WidgetSnapshot {
        var seen = Set<String>()
        func publicRows(_ items: [WidgetEntry]) -> [WidgetEntry] {
            Array(items.compactMap(publicEntry).filter { seen.insert($0.id).inserted }.prefix(8))
        }
        return WidgetSnapshot(continueWatching: publicRows(snapshot.continueWatching),
                              recentlyAdded: publicRows(snapshot.recentlyAdded), updated: snapshot.updated)
    }

    static func publicEntry(_ entry: WidgetEntry) -> WidgetEntry? {
        guard let link = URLComponents(string: entry.deepLink),
              link.scheme == "nova", let host = link.host, host == "movie" || host == "show",
              link.user == nil, link.password == nil, link.port == nil,
              link.percentEncodedQuery == nil, link.fragment == nil,
              link.path.first == "/" else { return nil }
        let key = String(link.path.dropFirst())
        let type = host == "movie" ? "movie" : "series"
        let pattern = "^(imdb:tt[0-9]{1,12}|tmdb:" + type + ":[0-9]{1,12})$"
        guard key.range(of: pattern, options: .regularExpression) != nil,
              link.percentEncodedPath == "/" + key,
              let poster = entry.posterURLString, poster.count <= 512,
              let art = URLComponents(string: poster), art.scheme == "https",
              let artHost = art.host?.lowercased(),
              art.user == nil, art.password == nil, art.port == nil,
              art.percentEncodedQuery == nil, art.fragment == nil else { return nil }
        let artPathPattern: String
        switch artHost {
        case "image.tmdb.org": artPathPattern = #"^/t/p/(?:w[0-9]{2,4}|original)/[a-zA-Z0-9_-]+\.(?:jpg|png|webp)$"#
        case "images.metahub.space": artPathPattern = #"^/poster/(?:small|medium|large)/tt[0-9]{1,12}/img$"#
        default: return nil
        }
        guard art.percentEncodedPath.range(of: artPathPattern, options: .regularExpression) != nil else { return nil }
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return WidgetEntry(id: key, title: String(title.prefix(160)), subtitle: "",
                           posterURLString: poster, progress: 0, deepLink: entry.deepLink)
    }
}

#if os(tvOS)
enum TopShelfStorage {
    private static let snapshotFile = "nova_tv_top_shelf.json"

    private static var snapshotURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetShared.appGroup)?
            .appendingPathComponent(snapshotFile)
    }

    static func disable() {
        if UserDefaults.standard.object(forKey: TopShelfPolicy.optInKey) != nil {
            UserDefaults.standard.removeObject(forKey: TopShelfPolicy.optInKey)
        }
        publish(nil)
    }

    static func publish(_ snapshot: WidgetSnapshot?) {
        guard let url = snapshotURL else { return }
        // No existing widget data is consumed here. Ask Apple TV to discard
        // cached cards after replacement, revocation, or a failed write.
        if let snapshot {
            let published = TopShelfPolicy.publicSnapshot(snapshot)
            if let previous = read(), previous.continueWatching == published.continueWatching,
               previous.recentlyAdded == published.recentlyAdded { return }
            defer { TVTopShelfContentProvider.topShelfContentDidChange() }
            do {
                let data = try JSONEncoder().encode(published)
                try data.write(to: url, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: url)
            }
        } else if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
            TVTopShelfContentProvider.topShelfContentDidChange()
        }
    }

    static func read() -> WidgetSnapshot? {
        guard let url = snapshotURL,
              let data = try? Data(contentsOf: url), data.count < 64_000,
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else { return nil }
        return TopShelfPolicy.publicSnapshot(snapshot)
    }
}
#endif
