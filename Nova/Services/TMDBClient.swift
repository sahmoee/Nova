//
//  TMDBClient.swift
//  Nova
//
//  The Movie Database client. Provides search, detailed metadata, artwork, and
//  IMDB id resolution (which Stremio addons need). Uses a v3 API key from
//  AppConfig (Settings or config file). Degrades gracefully when no key is set.
//

import Foundation

enum TMDBError: LocalizedError {
    case missingKey
    case network(Error)
    case http(Int)
    case decoding(Error)

    var errorDescription: String? {
        switch self {
        case .missingKey:    return "No TMDB API key set. Add one in Settings to enable metadata."
        case .network(let e):return "Network error contacting TMDB: \(e.localizedDescription)"
        case .http(let c):   return "TMDB request failed (HTTP \(c))."
        case .decoding:      return "Couldn't read the TMDB response."
        }
    }
}

actor TMDBClient {

    private static let base = URL(string: "https://api.themoviedb.org/3")!
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let keyProvider: @Sendable () -> String?
    private let titleLogoCache = TTLCache<String, TitleLogoResult>(ttl: 24 * 60 * 60, maxEntries: 100)

    private struct TitleLogoResult: Sendable {
        let url: URL?
    }

    init(session: URLSession = AppNetworking.shared,
         keyProvider: @escaping @Sendable () -> String? = { AppConfig.shared.tmdbKey }) {
        self.session = session
        self.keyProvider = keyProvider
    }

    nonisolated var hasKey: Bool { (keyProvider()?.isEmpty == false) }

    // MARK: - Search

    func searchMovies(_ query: String) async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBMovie> = try await get(
            "search/movie", query: ["query": query]
        )
        return resp.results.map { movie in
            CatalogItem(
                contentID: ContentID(tmdb: movie.id, type: .movie),
                title: movie.title ?? "Untitled",
                overview: movie.overview,
                posterURL: TMDBImage.poster(movie.posterPath),
                backdropURL: TMDBImage.backdrop(movie.backdropPath),
                year: movie.year,
                rating: movie.voteAverage
            )
        }
    }

    func searchShows(_ query: String) async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBShow> = try await get(
            "search/tv", query: ["query": query]
        )
        return resp.results.map { show in
            CatalogItem(
                contentID: ContentID(tmdb: show.id, type: .series),
                title: show.name ?? "Untitled",
                overview: show.overview,
                posterURL: TMDBImage.poster(show.posterPath),
                backdropURL: TMDBImage.backdrop(show.backdropPath),
                year: show.year,
                rating: show.voteAverage
            )
        }
    }

    /// Multi-search returning both movies and shows.
    func search(_ query: String) async throws -> [CatalogItem] {
        async let movies = try? searchMovies(query)
        async let shows = try? searchShows(query)
        let m = (await movies) ?? []
        let s = (await shows) ?? []
        // Interleave movies and shows, preserving each list's relevance order.
        // Appending shows after a full page of movies buried the best show match.
        var merged: [CatalogItem] = []
        merged.reserveCapacity(m.count + s.count)
        for index in 0..<max(m.count, s.count) {
            if index < m.count { merged.append(m[index]) }
            if index < s.count { merged.append(s[index]) }
        }
        return merged
    }

    // MARK: - Discovery catalogs (home shelves)

    private func mapMovies(_ results: [TMDBMovie]) -> [CatalogItem] {
        results.map {
            CatalogItem(contentID: ContentID(tmdb: $0.id, type: .movie),
                        title: $0.title ?? "Untitled", overview: $0.overview,
                        posterURL: TMDBImage.poster($0.posterPath),
                        backdropURL: TMDBImage.backdrop($0.backdropPath),
                        year: $0.year, rating: $0.voteAverage)
        }
    }
    private func mapShows(_ results: [TMDBShow]) -> [CatalogItem] {
        results.map {
            CatalogItem(contentID: ContentID(tmdb: $0.id, type: .series),
                        title: $0.name ?? "Untitled", overview: $0.overview,
                        posterURL: TMDBImage.poster($0.posterPath),
                        backdropURL: TMDBImage.backdrop($0.backdropPath),
                        year: $0.year, rating: $0.voteAverage)
        }
    }

    func trendingMovies() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBMovie> = try await get("trending/movie/week")
        return mapMovies(resp.results)
    }
    func trendingShows() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBShow> = try await get("trending/tv/week")
        return mapShows(resp.results)
    }
    func popularMovies() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBMovie> = try await get("movie/popular")
        return mapMovies(resp.results)
    }
    func nowPlayingMovies() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBMovie> = try await get("movie/now_playing")
        return mapMovies(resp.results)
    }
    func upcomingMovies() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBMovie> = try await get("movie/upcoming")
        return mapMovies(resp.results)
    }
    func topRatedMovies() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBMovie> = try await get("movie/top_rated")
        return mapMovies(resp.results)
    }
    func popularShows() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBShow> = try await get("tv/popular")
        return mapShows(resp.results)
    }
    func airingTodayShows() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBShow> = try await get("tv/airing_today")
        return mapShows(resp.results)
    }
    func onTheAirShows() async throws -> [CatalogItem] {
        let resp: TMDBSearchResponse<TMDBShow> = try await get("tv/on_the_air")
        return mapShows(resp.results)
    }

    // MARK: - Details + IMDB resolution

    /// Fetches a movie's external ids (to get its IMDB id for addon stream lookups).
    func movieIMDBID(tmdbID: Int) async throws -> String? {
        let ext: TMDBExternalIDs = try await get("movie/\(tmdbID)/external_ids")
        return ext.imdbId
    }

    func showIMDBID(tmdbID: Int) async throws -> String? {
        let ext: TMDBExternalIDs = try await get("tv/\(tmdbID)/external_ids")
        return ext.imdbId
    }

    /// Resolves an IMDB id (e.g. "tt1234567") to a TMDB id using TMDB's /find endpoint.
    /// Returns the first matching tv (or movie) result, or nil if none.
    func tmdbID(forIMDB imdb: String, isMovie: Bool) async throws -> Int? {
        let found: TMDBFindResponse = try await get("find/\(imdb)",
                                                     query: ["external_source": "imdb_id"])
        return isMovie ? found.movieResults.first?.id : found.tvResults.first?.id
    }

    /// Fetches the poster and backdrop URLs for a TMDB id. Trakt only returns ids and
    /// titles, so we use this to fill in artwork for watchlist/Trakt rows.
    func artwork(tmdbID: Int, isMovie: Bool) async throws -> (poster: URL?, backdrop: URL?) {
        let path = isMovie ? "movie/\(tmdbID)" : "tv/\(tmdbID)"
        let detail: TMDBArtworkDetail = try await get(path)
        return (TMDBImage.poster(detail.posterPath), TMDBImage.backdrop(detail.backdropPath))
    }

    /// Real title artwork for the TV hero. A successful empty response is cached
    /// too, so titles without logos do not repeat the lookup on every rotation.
    /// This is presentation-only; library and catalog persistence stay unchanged.
    func titleLogoURL(for contentID: ContentID) async throws -> URL? {
        try Task.checkCancellation()
        guard !contentID.type.isLive else { return nil }
        let cacheKey = "\(contentID.type.rawValue):\(contentID.stableKey)"
        if let cached = await titleLogoCache.value(for: cacheKey) { return cached.url }
        guard hasKey else { return nil }

        let isMovie = contentID.type == .movie
        var resolvedID = contentID.tmdb
        if resolvedID == nil, let imdb = contentID.imdb {
            resolvedID = try await tmdbID(forIMDB: imdb, isMovie: isMovie)
        }
        try Task.checkCancellation()
        guard let resolvedID, resolvedID > 0 else { return nil }

        let kind = isMovie ? "movie" : "tv"
        let response: TMDBTitleImages = try await get(
            "\(kind)/\(resolvedID)/images", query: ["include_image_language": "en,null"]
        )
        try Task.checkCancellation()
        let result = TitleLogoResult(url: response.preferredLogoURL)
        await titleLogoCache.set(result, for: cacheKey)
        return result.url
    }

    /// Returns a YouTube URL for the best trailer for a TMDB id, or nil if none.
    /// Prefers an official "Trailer" of type YouTube; falls back to any YouTube
    /// teaser/clip. Used by the detail screen's Play Trailer button.
    func trailerURL(tmdbID: Int, isMovie: Bool) async throws -> URL? {
        let path = isMovie ? "movie/\(tmdbID)/videos" : "tv/\(tmdbID)/videos"
        let response: TMDBVideosResponse = try await get(path)
        let youtube = response.results.filter { $0.site.lowercased() == "youtube" }
        // Prefer an official trailer, then any trailer, then any teaser/clip.
        let best = youtube.first(where: { $0.type == "Trailer" && $0.official })
            ?? youtube.first(where: { $0.type == "Trailer" })
            ?? youtube.first(where: { $0.type == "Teaser" })
            ?? youtube.first
        guard let key = best?.key else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=\(key)")
    }

    /// Top-billed cast for the detail screen's Cast rail (up to 20).
    func cast(tmdbID: Int, isMovie: Bool) async throws -> [CastMember] {
        let path = isMovie ? "movie/\(tmdbID)/credits" : "tv/\(tmdbID)/credits"
        let response: TMDBCreditsResponse = try await get(path)
        return response.cast.prefix(20).map {
            CastMember(id: $0.id, name: $0.name, character: $0.character,
                       profileURL: TMDBImage.profile($0.profilePath))
        }
    }

    /// Related / recommended titles for the detail screen's Related rail.
    func related(tmdbID: Int, isMovie: Bool) async throws -> [CatalogItem] {
        let path = isMovie ? "movie/\(tmdbID)/recommendations" : "tv/\(tmdbID)/recommendations"
        let response: TMDBRelatedResponse = try await get(path)
        return response.results.compactMap { entry -> CatalogItem? in
            let title = entry.title ?? entry.name
            guard let title, !title.isEmpty else { return nil }
            let yearString = (entry.releaseDate ?? entry.firstAirDate)?.prefix(4)
            return CatalogItem(
                contentID: ContentID(tmdb: entry.id, type: isMovie ? .movie : .series),
                title: title,
                overview: nil,
                posterURL: TMDBImage.poster(entry.posterPath),
                backdropURL: TMDBImage.backdrop(entry.backdropPath),
                year: yearString.flatMap { Int($0) },
                rating: nil,
                genres: []
            )
        }
    }

    /// A person's filmography (movies + TV), most popular first, deduplicated.
    func personCredits(personID: Int) async throws -> [CatalogItem] {
        let resp: TMDBPersonCreditsResponse = try await get("person/\(personID)/combined_credits")
        var seen = Set<Int>()
        // Combined credits contains both appearances and behind-the-camera work.
        // Merge them before deduplication so a cast-member page also includes films
        // and shows they directed, wrote, produced, or were otherwise credited on.
        return (resp.cast + (resp.crew ?? []))
            .filter { $0.mediaType == "movie" || $0.mediaType == "tv" }
            .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }
            .compactMap { c -> CatalogItem? in
                let title = c.title ?? c.name
                guard let title, !title.isEmpty, !seen.contains(c.id) else { return nil }
                seen.insert(c.id)
                let isMovie = c.mediaType == "movie"
                let yearString = (c.releaseDate ?? c.firstAirDate)?.prefix(4)
                return CatalogItem(
                    contentID: ContentID(tmdb: c.id, type: isMovie ? .movie : .series),
                    title: title,
                    overview: nil,
                    posterURL: TMDBImage.poster(c.posterPath),
                    backdropURL: nil,
                    year: yearString.flatMap { Int($0) },
                    rating: nil,
                    genres: []
                )
            }
    }

    /// Enriches a list of CatalogItems (e.g. from Trakt) that have TMDB ids but no
    /// artwork. Runs lookups concurrently and leaves items without a TMDB id untouched.
    func enrichArtwork(_ items: [CatalogItem]) async -> [CatalogItem] {
        guard hasKey else { return items }
        return await withTaskGroup(of: (Int, URL?, URL?).self) { group -> [CatalogItem] in
            for (idx, item) in items.enumerated() {
                // Only look up items that need artwork and have a TMDB id.
                guard item.posterURL == nil, let tmdb = item.contentID.tmdb else { continue }
                let isMovie = item.contentID.type == .movie
                group.addTask {
                    let art = try? await self.artwork(tmdbID: tmdb, isMovie: isMovie)
                    return (idx, art?.poster, art?.backdrop)
                }
            }
            var result = items
            for await (idx, poster, backdrop) in group {
                if result.indices.contains(idx) {
                    if result[idx].posterURL == nil { result[idx].posterURL = poster }
                    if result[idx].backdropURL == nil { result[idx].backdropURL = backdrop }
                }
            }
            return result
        }
    }

    /// Fully hydrates a series CatalogItem with seasons and episodes plus its IMDB id.
    func hydrateSeries(_ item: CatalogItem,
                       onPartial: (@Sendable (CatalogItem) -> Void)? = nil) async throws -> CatalogItem {
        var result = item

        // Resolve a TMDB id if we only have an IMDB id (common for Trakt/addon sources).
        var tmdbID = item.contentID.tmdb
        if tmdbID == nil, let imdb = item.contentID.imdb {
            tmdbID = try? await self.tmdbID(forIMDB: imdb, isMovie: false)
            result.contentID.tmdb = tmdbID
        }
        guard let tmdb = tmdbID else { return result }

        // External ids (IMDB).
        if result.contentID.imdb == nil {
            result.contentID.imdb = try? await showIMDBID(tmdbID: tmdb)
        }

        // Show detail for season list.
        let show: TMDBShow = try await get("tv/\(tmdb)")

        // Fill in metadata the source may have omitted (Trakt/addon/AI items often
        // arrive with just a title + ids). Only fill when missing so richer data from
        // the original source is preserved.
        if result.overview?.isEmpty ?? true { result.overview = show.overview }
        if result.posterURL == nil { result.posterURL = TMDBImage.poster(show.posterPath) }
        if result.backdropURL == nil { result.backdropURL = TMDBImage.backdrop(show.backdropPath) }
        if result.year == nil { result.year = show.year }
        if result.rating == nil { result.rating = show.voteAverage }

        let seasonNumbers = (show.seasons ?? [])
            .compactMap { $0.seasonNumber }
            .filter { $0 >= 0 }
            .sorted()

        var seasons: [SeasonInfo] = []
        let prioritySeason = seasonNumbers.first(where: { $0 > 0 }) ?? seasonNumbers.first
        if let prioritySeason, let season = await loadSeason(tmdbID: tmdb, number: prioritySeason) {
            seasons.append(season)
            result.seasons = seasons
            onPartial?(result)
        }

        let remaining = seasonNumbers.filter { $0 != prioritySeason }
        await withTaskGroup(of: SeasonInfo?.self) { group in
            var iterator = remaining.makeIterator()
            for _ in 0..<min(3, remaining.count) {
                if let number = iterator.next() {
                    group.addTask { [self] in await loadSeason(tmdbID: tmdb, number: number) }
                }
            }
            while let next = await group.next() {
                if let season = next {
                    seasons.append(season)
                    result.seasons = seasons.sorted { $0.number < $1.number }
                    onPartial?(result)
                }
                if let number = iterator.next() {
                    group.addTask { [self] in await loadSeason(tmdbID: tmdb, number: number) }
                }
            }
        }

        result.seasons = seasons.sorted { $0.number < $1.number }
        return result
    }

    private func loadSeason(tmdbID: Int, number: Int) async -> SeasonInfo? {
        guard let detail: TMDBSeasonDetail = try? await get("tv/\(tmdbID)/season/\(number)") else {
            return nil
        }
        let episodes = (detail.episodes ?? []).map { ep in
            EpisodeInfo(
                season: ep.seasonNumber ?? number,
                number: ep.episodeNumber ?? 0,
                title: ep.name,
                overview: ep.overview,
                stillURL: TMDBImage.still(ep.stillPath),
                airDate: parseDate(ep.airDate),
                runtime: ep.runtime.map { TimeInterval($0 * 60) }
            )
        }
        return SeasonInfo(number: number, name: detail.name, episodes: episodes)
    }

    /// Hydrates a movie with its IMDB id (for addon lookups).
    func hydrateMovie(_ item: CatalogItem) async throws -> CatalogItem {
        var result = item
        // Resolve a TMDB id if we only have an IMDB id.
        if result.contentID.tmdb == nil, let imdb = result.contentID.imdb {
            result.contentID.tmdb = try? await tmdbID(forIMDB: imdb, isMovie: true)
        }
        // Fill in the IMDB id from TMDB if we have the TMDB id but not the IMDB one.
        if let tmdb = result.contentID.tmdb, result.contentID.imdb == nil {
            result.contentID.imdb = try? await movieIMDBID(tmdbID: tmdb)
        }

        // Fetch the full movie detail so the description and artwork are present even
        // when the item came from a lightweight source (Trakt list, addon catalog, AI
        // result, or a poster-only shelf). Only fill fields that are missing so we
        // never overwrite richer data the source already provided.
        if let tmdb = result.contentID.tmdb,
           (result.overview?.isEmpty ?? true) || result.posterURL == nil || result.year == nil {
            if let detail: TMDBMovie = try? await get("movie/\(tmdb)") {
                if result.overview?.isEmpty ?? true { result.overview = detail.overview }
                if result.posterURL == nil { result.posterURL = TMDBImage.poster(detail.posterPath) }
                if result.backdropURL == nil { result.backdropURL = TMDBImage.backdrop(detail.backdropPath) }
                if result.year == nil { result.year = detail.year }
                if result.rating == nil { result.rating = detail.voteAverage }
            }
        }
        return result
    }

    // MARK: - Networking

    private func get<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        guard let key = keyProvider(), !key.isEmpty else { throw TMDBError.missingKey }

        var comps = URLComponents(url: Self.base.appendingPathComponent(path),
                                  resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "api_key", value: key),
                     URLQueryItem(name: "language", value: "en-US")]
        for (k, v) in query { items.append(URLQueryItem(name: k, value: v)) }
        comps.queryItems = items

        // Build the request immutably so it can be safely captured by the retry
        // closure (a mutable var capture is an error in the Swift 6 language mode).
        let req: URLRequest = {
            var r = URLRequest(url: comps.url!)
            r.timeoutInterval = 25
            return r
        }()

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await withRetry {
                try await self.session.data(for: req)
            }
        } catch {
            NovaLog.network.error("TMDB request failed: \(error.localizedDescription, privacy: .public)")
            throw TMDBError.network(error)
        }
        guard let http = response as? HTTPURLResponse else { throw TMDBError.http(-1) }
        guard (200...299).contains(http.statusCode) else { throw TMDBError.http(http.statusCode) }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw TMDBError.decoding(error)
        }
    }

    // FIX: cache the air-date formatter. It was being re-created for every episode
    // of every season during series hydration (a hot path); DateFormatter creation
    // is expensive, and DateFormatter is documented thread-safe on modern OSes.
    // DateFormatter isn't `Sendable`; this one is fully configured in its initializer
    // and only ever read, so opt out of the concurrency check explicitly.
    private static let airDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private nonisolated func parseDate(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        return Self.airDateFormatter.date(from: s)
    }
}


// MARK: - Anime catalog (boxd feature #3)
extension TMDBClient {
    /// Anime = TMDB Animation genre (16), restricted to Japanese-origin titles so the
    /// shelf reads as anime rather than all animation.
    private func discoverAnime(isMovie: Bool, genres: [Int], sort: String,
                               extra: [String: String] = [:]) async throws -> [CatalogItem] {
        var query: [String: String] = [
            "with_genres": genres.map(String.init).joined(separator: ","),
            "with_original_language": "ja",
            "sort_by": sort,
            "include_adult": "false"
        ]
        for (k, v) in extra { query[k] = v }
        if isMovie {
            let resp: TMDBSearchResponse<TMDBMovie> = try await get("discover/movie", query: query)
            return mapMovies(resp.results)
        } else {
            let resp: TMDBSearchResponse<TMDBShow> = try await get("discover/tv", query: query)
            return mapShows(resp.results)
        }
    }

    func popularAnimeShows() async throws -> [CatalogItem] {
        try await discoverAnime(isMovie: false, genres: [16], sort: "popularity.desc")
    }
    func topRatedAnimeShows() async throws -> [CatalogItem] {
        try await discoverAnime(isMovie: false, genres: [16], sort: "vote_average.desc",
                                extra: ["vote_count.gte": "250"])
    }
    func popularAnimeMovies() async throws -> [CatalogItem] {
        try await discoverAnime(isMovie: true, genres: [16], sort: "popularity.desc")
    }
    /// A genre-filtered anime shelf (TV genre id combined with Animation).
    func animeShows(genre: Int) async throws -> [CatalogItem] {
        try await discoverAnime(isMovie: false, genres: [16, genre], sort: "popularity.desc")
    }
}


// MARK: - Airing calendar (next episode to air)
struct TMDBNextEpisode: Codable, Sendable {
    let air_date: String?
    let season_number: Int?
    let episode_number: Int?
    let name: String?
}
struct TMDBTVScheduleDetail: Decodable, Sendable {
    let next_episode_to_air: TMDBNextEpisode?
    let last_episode_to_air: TMDBNextEpisode?
    let poster_path: String?
    let backdrop_path: String?
}
struct TMDBMovieScheduleDetail: Decodable, Sendable {
    let release_date: String?
    let poster_path: String?
    let backdrop_path: String?
}

extension TMDBClient {
    /// Calendar dates and title artwork arrive together from one TV detail request.
    func seriesSchedule(tmdbID: Int) async throws -> TMDBTVScheduleDetail {
        try await get("tv/\(tmdbID)")
    }

    func movieSchedule(tmdbID: Int) async throws -> TMDBMovieScheduleDetail {
        try await get("movie/\(tmdbID)")
    }

    /// The next scheduled episode for a series, or nil if none is announced.
    func nextEpisodeToAir(tmdbID: Int) async throws -> TMDBNextEpisode? {
        try await seriesSchedule(tmdbID: tmdbID).next_episode_to_air
    }

    /// The most recently aired episode for a series (used for "new episode available").
    func lastEpisodeToAir(tmdbID: Int) async throws -> TMDBNextEpisode? {
        try await seriesSchedule(tmdbID: tmdbID).last_episode_to_air
    }
}

// Only the logo subset of /images is decoded. PNG keeps the provider's transparent
// lettering; unsupported formats and other languages fall back to the live title.
struct TMDBTitleImages: Decodable, Sendable {
    let logos: [Logo]

    struct Logo: Decodable, Sendable {
        let filePath: String
        let language: String?
        let width: Int
        let height: Int
        let voteAverage: Double?
        let voteCount: Int?

        enum CodingKeys: String, CodingKey {
            case width, height
            case filePath = "file_path"
            case language = "iso_639_1"
            case voteAverage = "vote_average"
            case voteCount = "vote_count"
        }
    }

    var preferredLogoURL: URL? {
        let candidates = logos.filter {
            $0.filePath.lowercased().hasSuffix(".png") && $0.filePath.hasPrefix("/")
                && ($0.language == "en" || $0.language == nil)
                && $0.width > 0 && $0.height > 0
        }
        let best = candidates.sorted { left, right in
            if (left.language == "en") != (right.language == "en") { return left.language == "en" }
            let leftRating = left.voteAverage ?? 0
            let rightRating = right.voteAverage ?? 0
            if leftRating != rightRating { return leftRating > rightRating }
            let leftVotes = left.voteCount ?? 0
            let rightVotes = right.voteCount ?? 0
            if leftVotes != rightVotes { return leftVotes > rightVotes }
            if left.width != right.width { return left.width > right.width }
            return left.filePath < right.filePath
        }.first
        guard let path = best?.filePath else { return nil }
        return URL(string: TMDBImage.base + "original" + path)
    }
}
