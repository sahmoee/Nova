import Foundation
import TVServices

final class TopShelfProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent(completionHandler: @escaping ((any TVTopShelfContent)?) -> Void) {
        guard let snapshot = TopShelfStorage.read() else {
            completionHandler(nil)
            return
        }
        let sections = [
            section("Continue Watching", entries: snapshot.continueWatching),
            section("Recently Added", entries: snapshot.recentlyAdded),
        ].compactMap { $0 }
        completionHandler(sections.isEmpty ? nil : TVTopShelfSectionedContent(sections: sections))
    }

    private func section(_ title: String, entries: [WidgetEntry]) -> TVTopShelfItemCollection<TVTopShelfSectionedItem>? {
        let items = entries.compactMap { entry -> TVTopShelfSectionedItem? in
            guard let poster = entry.posterURL, let link = URL(string: entry.deepLink) else { return nil }
            let item = TVTopShelfSectionedItem(identifier: entry.id)
            item.title = entry.title
            item.imageShape = .poster
            item.setImageURL(poster, for: .screenScale1x)
            item.setImageURL(poster, for: .screenScale2x)
            // The same validated route as Nova widgets; no implicit playback.
            item.displayAction = TVTopShelfAction(url: link)
            return item
        }
        guard !items.isEmpty else { return nil }
        let collection = TVTopShelfItemCollection(items: items)
        collection.title = title
        return collection
    }
}
