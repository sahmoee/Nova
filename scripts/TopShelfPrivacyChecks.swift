import Foundation

@main
struct TopShelfPrivacyChecks {
    static func main() {
        precondition(TopShelfPolicy.canPublish(optedIn: true, guest: false, profileCount: 1, kids: false))
        precondition(!TopShelfPolicy.canPublish(optedIn: false, guest: false, profileCount: 1, kids: false))
        precondition(!TopShelfPolicy.canPublish(optedIn: true, guest: true, profileCount: 1, kids: false))
        precondition(!TopShelfPolicy.canPublish(optedIn: true, guest: false, profileCount: 2, kids: false))
        precondition(!TopShelfPolicy.canPublish(optedIn: true, guest: false, profileCount: 0, kids: false))
        precondition(!TopShelfPolicy.canPublish(optedIn: true, guest: false, profileCount: 1, kids: true))
        let now = Date()
        let good = WidgetEntry(id: "local-id", title: "Example", subtitle: "S1 E2",
                               posterURLString: "https://image.tmdb.org/t/p/w500/poster.jpg",
                               progress: 0.5, deepLink: "nova://show/imdb:tt123")
        func bad(link: String = good.deepLink, poster: String? = good.posterURLString) -> WidgetEntry {
            var candidate = good
            candidate.deepLink = link
            candidate.posterURLString = poster
            return candidate
        }
        for invalid in [
            bad(link: "frametv://show/imdb:tt123"), bad(link: "nova://show/addon:series:private"),
            bad(link: "nova://show/imdb:tt123/extra"), bad(link: "nova://movie/tmdb:series:4"),
            bad(link: "nova://show/imdb:tt123?token=private"), bad(poster: "http://image.tmdb.org/t/p/w500/poster.jpg"),
            bad(poster: "https://image.tmdb.org.evil.invalid/t/p/w500/poster.jpg"),
            bad(poster: "https://user:pw@image.tmdb.org/t/p/w500/poster.jpg"),
            bad(poster: "https://image.tmdb.org/t/p/w500/poster.jpg?apikey=private"),
            bad(poster: "https://image.tmdb.org/redirect/thumbnail.jpg"),
            bad(poster: "https://images.metahub.space/poster/medium/tt321/img?user=private"),
        ] {
            precondition(TopShelfPolicy.publicEntry(invalid) == nil)
        }
        let movie = bad(link: "nova://movie/tmdb:movie:42",
                        poster: "https://images.metahub.space/poster/medium/tt321/img")
        let result = TopShelfPolicy.publicSnapshot(WidgetSnapshot(
            continueWatching: [good, good], recentlyAdded: [good, movie], updated: now))
        precondition(result.continueWatching.count == 1)
        precondition(result.recentlyAdded.map(\.id) == ["tmdb:movie:42"])
        precondition(result.continueWatching[0].id == "imdb:tt123")
        precondition(result.continueWatching[0].subtitle.isEmpty)
        precondition(result.continueWatching[0].progress == 0)
        print("Top Shelf privacy checks passed")
    }
}
