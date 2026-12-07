//
//  DiscoverView.swift
//  Nova
//
//  Search and discovery. The user searches by title (TMDB) and taps a result to
//  open its detail screen. When a TMDB key isn't set, it explains how to add one.
//  Nova Tracker and local library state remain independent of discovery providers.
//

import SwiftUI

struct DiscoverView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var nav: NavigationCoordinator

    @State private var query = ""
    @State private var results: [CatalogItem] = []
    /// Set when results came from an auto-corrected spelling, to show a note.
    @State private var correctedQuery: String?
    @State private var state: ViewState = .idle
    @State private var hasTMDBKey = false
    @State private var searchTask: Task<Void, Never>?
    @State private var searchRequestID = UUID()

    // Predictive search.
    @State private var suggestions: [CatalogItem] = []
    @State private var suggestTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    @AppStorage("discover.recentSearches") private var recentSearchesRaw = ""
    @StateObject private var shelfStore = HomeShelfStore.shared
    @State private var aiSearching = false
    @State private var aiError: String?
    @State private var confirmClearRecentSearches = false
    @State private var newAndHotPath = NavigationPath()
    /// Bumped each time Discover appears so its shelves reshuffle and refresh.
    @State private var discoverRefreshToken = 0

    @ViewBuilder
    private var discoverShelves: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.rowGap) {
            browseMenu

            if shelfStore.enabledShelves.isEmpty {
                hint
            } else {
                // Shelf rows manage their own horizontal insets, so offset them back
                // out of this view's edge padding.
                ForEach(shelfStore.enabledShelves) { shelf in
                    CatalogShelfRow(shelf: shelf, showSourceLabel: true, variant: .discover,
                                    artworkScope: .discover)
                        .id("\(shelf.id)-\(discoverRefreshToken)")
                        .padding(.horizontal, -Theme.Spacing.edge)
                }
            }
        }
    }

    enum DiscoverRoute: Hashable { case newAndHot, liveTV, sports, anime }

    private var browseMenu: some View {
        Menu {
            Button { nav.selection = .ai } label: {
                Label("Smart Search", systemImage: "sparkles")
            }
            Button { path.append(DiscoverRoute.newAndHot) } label: {
                Label("New & Hot", systemImage: "play.rectangle.on.rectangle.fill")
            }
            Button { path.append(DiscoverRoute.liveTV) } label: {
                Label("Live TV", systemImage: "dot.radiowaves.left.and.right")
            }
            Button { path.append(DiscoverRoute.sports) } label: {
                Label("Sports", systemImage: "sportscourt.fill")
            }
            Button { path.append(DiscoverRoute.anime) } label: {
                Label("Anime", systemImage: "film.stack")
            }
        } label: {
            Label("Browse categories", systemImage: "ellipsis.circle")
                .font(.appFont(17, weight: .semibold))
                .foregroundStyle(Theme.Colors.textPrimary)
        }
        .buttonStyle(NovaChipButtonStyle(providesSurface: true))
        .accessibilityHint("Open Smart Search, New and Hot, Live TV, Sports, or Anime")
    }

    private var recentSearches: [String] {
        recentSearchesRaw.split(separator: "\n").map(String.init)
    }

    private func rememberSearch(_ term: String) {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2 else { return }
        var list = recentSearches.filter { $0.lowercased() != t.lowercased() }
        list.insert(t, at: 0)
        recentSearchesRaw = list.prefix(8).joined(separator: "\n")
    }

    enum ViewState: Equatable { case idle, searching, results, empty, noKey }

    private let columns = [GridItem(.adaptive(minimum: Theme.CardSize.posterWidth * 0.95),
                                    spacing: Theme.Spacing.md)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    #if os(tvOS)
                    TVPageHeading(title: "Search", systemImage: "magnifyingglass")
                    #elseif os(macOS)
                    Text("Search movies, shows, live channels, and your connected catalogs")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Colors.textSecondary)
                    #else
                    CinematicPageHeader(title: "Search",
                                        subtitle: "Find movies, shows, live channels, and connected catalogs.",
                                        systemImage: "magnifyingglass")
                        .padding(.top, Theme.Spacing.sm)
                    #endif

                    searchField

                    suggestionsView

                    switch state {
                    case .idle:
                        discoverShelves
                    case .searching:
                        skeletonGrid
                    case .results:
                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                            if let corrected = correctedQuery {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkle.magnifyingglass")
                                        .foregroundStyle(Theme.Colors.accent)
                                    Text("Showing results for “\(corrected)”")
                                        .font(.appFont(17))
                                        .foregroundStyle(Theme.Colors.textSecondary)
                                }
                            }
                            resultsBody
                        }
                    case .empty:
                        EmptyStateView(systemImage: "magnifyingglass",
                                       title: "No results",
                                       message: "Nothing matched “\(query)”. Try a different title.")
                            .frame(height: 360)
                    case .noKey:
                        noKeyState
                    }
                }
                .padding(Theme.Spacing.edge)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.Colors.appBackground.ignoresSafeArea())
            #if os(tvOS)
            .tvRootMenu()
            #elseif os(macOS)
            .navigationTitle("Search")
            #endif
            .navigationDestination(for: CatalogItem.self) { item in
                ContentDetailView(item: item)
            }
            .navigationDestination(for: DiscoverRoute.self) { route in
                switch route {
                case .newAndHot: NewAndHotView(path: $newAndHotPath)
                case .liveTV: LiveTVView()
                case .sports: SportsProvidersView()
                case .anime: AnimeView()
                }
            }
            .alert("AI Search", isPresented: .constant(aiError != nil)) {
                Button("OK") { aiError = nil }
            } message: {
                Text(aiError ?? "")
            }
            .alert("Clear Recent Searches?", isPresented: $confirmClearRecentSearches) {
                Button("Clear", role: .destructive) { recentSearchesRaw = "" }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This removes the recent search suggestions stored on this device.")
            }
        }
        .task { await onAppear(); consumePendingSearch() }
        .onChange(of: nav.pendingSearchQuery) { _, _ in consumePendingSearch() }
        #if os(iOS)
        .refreshable {
            // Pull to refresh: drop the shelf cache so rows fetch fresh data, then
            // bump the token so every shelf re-runs its loader.
            await env.shelfLoader.clearCache()
            discoverRefreshToken += 1
        }
        #endif
        .dismissKeyboardOnTap()
    }

    // MARK: - Search field

    private var searchField: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.appFont(24))
                .foregroundStyle(Theme.Colors.textSecondary)
            TextField("Search movies and shows", text: typedQuery, prompt:
                PlatformCapabilities.platform == .mac ? Text("") : Text("Search movies and shows").foregroundStyle(Theme.Colors.textSecondary))
                .textFieldStyle(.plain)
                .font(.appFont(26))
                #if os(macOS)
                .overlay(alignment: .leading) {
                    if query.isEmpty {
                        Text("Search movies and shows")
                            .foregroundStyle(.primary.opacity(0.72))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                #endif
                .foregroundStyle(Theme.Colors.textPrimary)
                .focused($searchFocused)
                .submitLabel(.search)
                #if os(iOS)
                .autocorrectionDisabled(false)
                .textInputAutocapitalization(.words)
                #endif
                .onSubmit { triggerSearch() }
            if !query.isEmpty {
                Button {
                    query = ""
                    _ = beginSearchRequest()
                    results = []
                    state = .idle
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.appFont(22))
                        .foregroundStyle(Theme.Colors.textTertiary)
                }
                .novaIconStyle()
                // Accessibility: icon-only clear button needs a spoken name.
                .accessibilityLabel("Clear search")
            }
            // AI (natural-language) search via the user's Worker.
            Button {
                triggerAISearch()
            } label: {
                ZStack {
                    if aiSearching {
                        ProgressView()
                            .scaleEffect(0.75)
                            .tint(Theme.Colors.accent)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.appFont(22))
                            .foregroundStyle(Theme.Colors.accent)
                    }
                }
                .frame(width: Theme.minTouchTarget * 0.7, height: Theme.minTouchTarget * 0.7)
            }
            .novaIconStyle()
            // Accessibility: name the sparkles icon so its purpose is clear.
            .accessibilityLabel("AI search")
            .accessibilityHint("Search using a natural-language prompt")
            .disabled(aiSearching || query.trimmingCharacters(in: .whitespaces).count < 2)
        }
        .padding(Theme.Spacing.md)
        .background(Theme.Colors.cardGradient,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.largeCard, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.largeCard, style: .continuous)
                .strokeBorder(searchFocused ? Theme.Colors.accentSecondary : Color.white.opacity(0.14),
                              lineWidth: searchFocused ? 2.5 : 1)
        }
        .shadow(color: searchFocused ? Theme.Colors.accent.opacity(0.32) : .black.opacity(0.22),
                radius: searchFocused ? 22 : 12, y: 8)
        .animation(Theme.Motion.quick, value: searchFocused)
        .accessibilityElement(children: .contain)
    }

    /// Predictive suggestions: recent searches when empty/short, live title matches
    /// as the user types. Tapping one fills the field and runs the search.
    @ViewBuilder
    private var suggestionsView: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // On tvOS, focus leaves the text field the moment you swipe down toward these
        // rows, so gating visibility on searchFocused would make them vanish as you try
        // to reach them. Show them based on the query alone there; keep the focus-gated
        // behavior on iOS so they dismiss when the user taps away.
        #if os(tvOS)
        let showRecent = q.count < 2 && !recentSearches.isEmpty
        #else
        let showRecent = searchFocused && q.count < 2 && !recentSearches.isEmpty
        #endif
        if showRecent {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent")
                    .font(.appFont(15, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textTertiary)
                    .padding(.horizontal, Theme.Spacing.md)
                    .padding(.top, Theme.Spacing.sm)
                ForEach(recentSearches, id: \.self) { term in
                    Button {
                        query = term; searchFocused = false; triggerSearch()
                    } label: {
                        HStack {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(Theme.Colors.textTertiary)
                            Text(term).foregroundStyle(Theme.Colors.textPrimary)
                            Spacer()
                        }
                        .font(.appFont(19))
                        .padding(Theme.Spacing.md)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(NovaListRowStyle())
                    .accessibilityLabel("Search for \(term)")
                }
                if !recentSearches.isEmpty {
                    Button("Clear recent searches") { confirmClearRecentSearches = true }
                        .font(.appFont(16))
                        .foregroundStyle(Theme.Colors.accent)
                        .padding(Theme.Spacing.md)
                }
            }
            .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        } else if !suggestions.isEmpty && q.count >= 2 {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(suggestions.prefix(6)) { item in
                    Button {
                        query = item.title; searchFocused = false; triggerSearch()
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(Theme.Colors.textTertiary)
                            Text(item.title).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                            if let year = item.year {
                                Text(String(year)).foregroundStyle(Theme.Colors.textTertiary)
                            }
                            Spacer()
                        }
                        .font(.appFont(19))
                        .padding(Theme.Spacing.md)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(NovaListRowStyle())
                    .accessibilityLabel(suggestionAccessibilityLabel(for: item))
                }
            }
            .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    private var typedQuery: Binding<String> {
        Binding(get: { query }, set: { value in
            guard query != value else { return }
            query = value
            debounceSearch()
        })
    }

    private func debounceSuggest(_ q: String, requestID: UUID) {
        suggestTask = Task {
            // Shorter debounce than full search so suggestions feel instant.
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard isCurrent(requestID) else { return }
            let found = await env.catalog.search(q)
            guard isCurrent(requestID) else { return }
            suggestions = found
        }
    }

    private var hint: some View {
        Text("Search for a movie or show to find streams from your installed addons.")
            .font(.appFont(22))
            // Contrast: this is primary guidance, not a footnote — tertiary (42%) is too dim.
            .foregroundStyle(Theme.Colors.textSecondary)
            .padding(.top, Theme.Spacing.md)
    }

    private var noKeyState: some View {
        EmptyStateView(
            systemImage: "key",
            title: "Add a TMDB key to search",
            message: "Search needs a free TMDB API key. Add one in Settings ▸ Metadata & Accounts, or drop a NovaConfig.json next to the app."
        )
        .frame(height: 400)
    }

    // MARK: - Results layout

    /// Results honor the user's chosen layout: a poster grid, or Apple-TV-style
    /// horizontal rails grouped by kind (Movies / TV Shows). Both are fully usable
    /// and switch live from Settings ▸ Appearance.
    @ViewBuilder
    private var resultsBody: some View {
        switch settings.searchLayout {
        case .grid:
            grid(results)
        case .rails:
            resultRails
        }
    }

    /// Movies and TV Shows split into their own horizontally-scrolling rails, echoing
    /// the native tvOS search screen where each source gets its own row.
    @ViewBuilder
    private var resultRails: some View {
        let movies = results.filter { $0.contentID.type == .movie }
        let shows  = results.filter { $0.contentID.type == .series }
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if !movies.isEmpty {
                resultRail(title: "Movies", items: movies)
            }
            if !shows.isEmpty {
                resultRail(title: "TV Shows", items: shows)
            }
            let other = results.filter { $0.contentID.type != .movie && $0.contentID.type != .series }
            if !other.isEmpty {
                resultRail(title: "More Results", items: other)
            }
        }
        .onAppear { ImageLoader.shared.prefetch(results.prefix(24).compactMap(\.posterURL)) }
    }

    private func resultRail(title: String, items: [CatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(title)
                .font(Theme.Font.sectionTitle())
                .foregroundStyle(Theme.Colors.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Spacing.md) {
                    ForEach(items) { item in
                        NavigationLink(value: item) {
                            posterCard(item)
                        }
                        .buttonStyle(NovaArtworkButtonStyle())
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
            }
            .scrollClipDisabled()
        }
    }

    // MARK: - Grid

    private func grid(_ items: [CatalogItem]) -> some View {
        LazyVGrid(columns: columns, spacing: Theme.Spacing.lg) {
            ForEach(items) { item in
                NavigationLink(value: item) {
                    posterCard(item)
                }
                .buttonStyle(NovaArtworkButtonStyle())
            }
        }
        // Warm poster images ahead of scroll so the grid stays smooth.
        .onAppear {
            ImageLoader.shared.prefetch(items.prefix(24).compactMap(\.posterURL))
        }
    }

    /// Shimmering placeholder grid shown while a search is in flight.
    private var skeletonGrid: some View {
        let w = Theme.CardSize.posterWidth * 0.95
        return LazyVGrid(columns: columns, spacing: Theme.Spacing.lg) {
            ForEach(0..<8, id: \.self) { _ in
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .fill(Theme.Colors.card)
                        .frame(width: w, height: w * 1.5)
                        .shimmering()
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Theme.Colors.card)
                        .frame(width: w * 0.7, height: 14)
                        .shimmering()
                }
            }
        }
    }

    private func posterCard(_ item: CatalogItem) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            PosterImage(url: item.posterURL, width: Theme.CardSize.posterWidth * 0.95, height: Theme.CardSize.posterWidth * 0.95 * 1.5)
            Text(item.title)
                .font(.appFont(19, weight: .semibold))
                .foregroundStyle(Theme.Colors.textPrimary)
                .lineLimit(1)
            HStack(spacing: 6) {
                Image(systemName: item.contentID.type == .movie ? "film" : "tv")
                if let year = item.year { Text(String(year)) }
            }
            .font(.appFont(15))
            .foregroundStyle(Theme.Colors.textTertiary)
        }
        .frame(maxWidth: Theme.CardSize.posterWidth * 0.95)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(suggestionAccessibilityLabel(for: item))
        .accessibilityHint("Open details")
    }

    private func suggestionAccessibilityLabel(for item: CatalogItem) -> String {
        if let year = item.year {
            return "\(item.title), \(year)"
        }
        return item.title
    }

    // MARK: - Logic

    private func consumePendingSearch() {
        guard let pending = nav.pendingSearchQuery else { return }
        nav.pendingSearchQuery = nil
        query = pending
        searchFocused = false
        triggerSearch()
    }

    private func onAppear() async {
        hasTMDBKey = env.tmdb.hasKey
        if state == .noKey && hasTMDBKey { state = .idle }
    }

    /// Manual, typed, and AI searches all supersede the preceding request.
    /// Cancellation alone is insufficient because providers may still return results.
    private func beginSearchRequest() -> UUID {
        searchTask?.cancel()
        suggestTask?.cancel()
        searchTask = nil
        suggestTask = nil
        suggestions = []
        correctedQuery = nil
        aiSearching = false
        aiError = nil
        let id = UUID()
        searchRequestID = id
        return id
    }

    private func isCurrent(_ id: UUID) -> Bool {
        searchRequestID == id && !Task.isCancelled
    }

    private func debounceSearch() {
        let id = beginSearchRequest()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else {
            if q.isEmpty { results = [] }
            state = .idle
            return
        }
        debounceSuggest(q, requestID: id)
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard isCurrent(id) else { return }
            await runSearch(q, requestID: id)
        }
    }

    private func triggerSearch() {
        let id = beginSearchRequest()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        rememberSearch(q)
        searchTask = Task { await runSearch(q, requestID: id) }
    }

    private func runSearch(_ q: String, requestID: UUID) async {
        guard isCurrent(requestID) else { return }
        guard !q.isEmpty else { results = []; state = .idle; return }
        if !env.tmdb.hasKey { state = .noKey; return }
        state = .searching
        let found = await env.catalog.search(q)
        guard isCurrent(requestID) else { return }
        if !found.isEmpty {
            results = found
            state = .results
            return
        }
        // No results — try typo-tolerant corrections before giving up.
        for candidate in SearchCorrector.corrections(for: q) {
            let retry = await env.catalog.search(candidate)
            guard isCurrent(requestID) else { return }
            if !retry.isEmpty {
                results = retry
                correctedQuery = candidate
                state = .results
                return
            }
        }
        results = []
        state = .empty
    }

    private func triggerAISearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return }
        guard AISearchService.isConfigured else {
            aiError = "Choose and connect an AI provider in Settings → AI Search. Local library search is available without an account."
            return
        }
        let id = beginSearchRequest()
        searchFocused = false
        aiSearching = true
        state = .searching
        rememberSearch(q)
        searchTask = Task { await runAISearch(q, requestID: id) }
    }

    private func runAISearch(_ q: String, requestID: UUID) async {
        guard isCurrent(requestID) else { return }
        defer {
            if isCurrent(requestID) { aiSearching = false }
        }
        do {
            let found = try await env.aiSearch.search(q)
            guard isCurrent(requestID) else { return }
            results = found
            state = found.isEmpty ? .empty : .results
        } catch {
            guard isCurrent(requestID) else { return }
            aiError = (error as? LocalizedError)?.errorDescription ?? "AI search failed."
            state = results.isEmpty ? .idle : .results
        }
    }
}
