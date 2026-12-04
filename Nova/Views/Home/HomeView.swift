//
//  HomeView.swift
//  Nova
//
//  Omni-style Home shared by Apple TV, iPad, Mac and iPhone: a logo-first featured
//  hero fed by the Top Row catalogs, Continue Watching, the Top Row itself, then the
//  remaining catalog rows in the user's order. On tvOS the hero collapses when focus
//  moves into the rows and previews the focused title. See OMNI_STYLE_REDESIGN.md.
//

import SwiftUI
import CryptoKit

struct HomeView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore

    @StateObject private var shelfStore = HomeShelfStore.shared
    @StateObject private var profiles = ViewingProfileStore.shared

    @State private var selectedItem: MediaItem?
    @State private var autoResumeSelection = false
    @State private var showProfiles = false
    @State private var heroItems: [CatalogItem] = []
    @State private var previewItem: CatalogItem?
    @State private var heroCollapsed = false
    @State private var backdropURL: URL?
    @State private var shelfRefreshToken = UUID()
    @State private var trackerPlayback: [NovaTrackerPlaybackItem] = []
    @State private var trackerArtwork: [ContentID: CatalogItem] = [:]
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var homeScope

    enum HomeRoute: Hashable {
        case liveTV
        case sources
        case collections
        case history
        case smartCollections
        case watchStats
        case streams(CatalogItem)
        case localDetails(MediaItem)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.Colors.background.ignoresSafeArea()
                if library.items.isEmpty && shelfStore.enabledShelves.isEmpty {
                    welcomeState
                } else {
                    homeContent
                }
            }
            #if os(tvOS)
            .tvRootMenu()
            #elseif os(macOS)
            .navigationTitle("Home")
            #else
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .novaFullScreenCover(item: $selectedItem) { item in
                NavigationStack { PlayerView(item: item, autoResume: autoResumeSelection) }
            }
            .navigationDestination(for: CatalogItem.self) { item in
                ContentDetailView(item: item)
            }
            .navigationDestination(for: HomeRoute.self) { route in
                destination(for: route)
            }
            #if os(iOS)
            .sheet(isPresented: $showProfiles) {
                ViewingProfileSwitcherView(store: profiles)
            }
            #endif
        }
    }

    // MARK: - Content

    private var homeContent: some View {
        GeometryReader { geometry in
            let topSafeInset = geometry.safeAreaInsets.top
            #if os(tvOS)
            // tvOS reserves symmetric overscan margins. Extend the art, not
            // the controls, into those margins.
            let heroSideInset = min(geometry.safeAreaInsets.leading, geometry.safeAreaInsets.trailing)
            #else
            let heroSideInset: CGFloat = 0
            #endif
            let upNext = mergedContinueWatching
            let resumeItem = PersonalizedHomeEngine.marqueeResume(
                items: library.items, isDismissed: library.isDismissedFromHomeUpNext
            )
            let hasCatalogFeature = !shelfStore.topRowShelves.isEmpty && !heroItems.isEmpty
            let libraryFeature = resumeItem == nil && !hasCatalogFeature
                ? PersonalizedHomeEngine.marqueeFeatured(items: library.items) : nil
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: OmniStyle.rowSpacing) {
                        OmniHeroView(
                            items: heroItems,
                            previewItem: previewItem,
                            collapsed: heroCollapsed,
                            height: heroHeight(in: geometry.size.height) + topSafeInset,
                            localItem: resumeItem ?? libraryFeature,
                            safeHorizontalInset: heroSideInset,
                            isResuming: resumeItem != nil,
                            onLocalPlay: { item in
                                if resumeItem != nil { resume(item) } else { play(item) }
                            },
                            onLocalOpen: { path.append(HomeRoute.localDetails($0)) },
                            isActive: nav.selection == .home && path.isEmpty && selectedItem == nil
                                && scenePhase == .active,
                            onPlay: playFeatured,
                            onOpen: { path.append($0) },
                            onFocusChange: { focused in
                                if focused { setCollapsed(false, proxy: proxy) }
                            },
                            onArtworkChange: { backdropURL = $0 }
                        )
                        .frame(width: geometry.size.width + 2 * heroSideInset)
                        .padding(.horizontal, -heroSideInset)
                        .id("hero")
                        .overlay(alignment: .top) { topBar(safeInset: topSafeInset) }

                        continueWatchingRow(upNext, proxy: proxy)

                        Button { nav.openAI(.buildCollection) } label: {
                            HStack(spacing: 12) {
                                Label("Build a Collection", systemImage: "square.stack")
                                Spacer(minLength: 12)
                                Image(systemName: "chevron.right")
                                    .accessibilityHidden(true)
                            }
                            .font(.headline)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OmniHeroButtonStyle(prominent: false))
                        .padding(.horizontal, OmniStyle.edge)

                        #if os(iOS)
                        if !env.tmdb.hasKey { setupBanner }
                        #endif

                        if profiles.preferences.showQuickAccess {
                            #if os(iOS)
                            if Theme.isCompact { groupCards } else { quickAccessRow }
                            #else
                            quickAccessRow
                            #endif
                        }
                        if profiles.preferences.showSourceHub {
                            Button { path.append(HomeRoute.sources) } label: {
                                Label("Sources and connection status", systemImage: "network")
                            }
                            .buttonStyle(NovaChipButtonStyle())
                            .padding(.horizontal, OmniStyle.edge)
                        }
                        if profiles.preferences.showSmartCollections {
                            Button { path.append(HomeRoute.smartCollections) } label: {
                                Label("Smart Collections", systemImage: "rectangle.stack")
                            }
                            .buttonStyle(NovaChipButtonStyle())
                            .padding(.horizontal, OmniStyle.edge)
                        }

                        if profiles.preferences.showWatchHistory,
                           let rail = homeRail(.recentlyWatched) {
                            AppleTVSmartRailView(rail: rail) { path.append($0.asCatalogItem()) }
                        }
                        if profiles.preferences.showBecauseYouWatched,
                           let rail = homeRail(.becauseYouWatched) {
                            AppleTVSmartRailView(rail: rail) { path.append($0.asCatalogItem()) }
                        }

                        Group {
                            ForEach(Array(shelfStore.topRowShelves.enumerated()), id: \.element.id) { offset, shelf in
                                OmniShelfRow(shelf: shelf,
                                             onFocusItem: { focusRow($0, proxy: proxy) },
                                             onLoaded: { items in
                                                 if offset == 0 { feedHero(items) }
                                             })
                            }
                            ForEach(shelfStore.remainingShelves) { shelf in
                                OmniShelfRow(shelf: shelf, onFocusItem: { focusRow($0, proxy: proxy) })
                            }
                        }
                        .id(shelfRefreshToken)
                    }
                    .padding(.bottom, 80)
                }
                .scrollClipDisabled()
                #if os(iOS) || os(tvOS)
                .ignoresSafeArea(.container, edges: .top)
                #endif
                #if os(iOS)
                .refreshable { await refreshShelves() }
                #endif
            }
        }
        #if !os(tvOS)
        .background { blurredBackdrop }
        #endif
        .onAppear {
            if heroItems.isEmpty { heroItems = historyHeroFallback }
        }
        .task { await loadTrackerRail() }
    }

    private func loadTrackerRail() async {
        let records = await env.novaTracker.continueWatching()
        guard !Task.isCancelled else { return }
        trackerPlayback = records
        guard env.tmdb.hasKey else { return }
        // These records carry a percentage and title identity, not a video
        // frame. Request only a small, deduplicated batch of normal title art.
        let knownArtwork = Set(library.items.filter { $0.posterURL != nil || $0.backdropURL != nil }
            .compactMap(\.contentID))
        var requested = Set<ContentID>()
        var missing: [CatalogItem] = []
        for remote in records.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            guard missing.count < 8, let tmdb = remote.tmdb, tmdb > 0 else {
                if missing.count >= 8 { break }
                continue
            }
            let type: ContentType = remote.mediaType == "show" ? .series : .movie
            let id = ContentID(imdb: remote.imdb, tmdb: tmdb, type: type)
            guard trackerArtwork[id] == nil, !knownArtwork.contains(id),
                  requested.insert(id).inserted else { continue }
            missing.append(CatalogItem(contentID: id, title: remote.title ?? "Tracked title"))
        }
        guard !missing.isEmpty else { return }
        let results = await env.tmdb.enrichArtwork(missing)
        guard !Task.isCancelled else { return }
        let currentIDs = Set(records.map {
            ContentID(imdb: $0.imdb, tmdb: $0.tmdb, type: $0.mediaType == "show" ? .series : .movie)
        })
        trackerArtwork = trackerArtwork.filter { currentIDs.contains($0.key) }
        for art in results { trackerArtwork[art.contentID] = art }
    }

    private var mergedContinueWatching: [MediaItem] {
        // Use uncollapsed library checkpoints so an exact alias can connect
        // the correct episode to Tracker regardless of the library's display key.
        var localIDs = Set<UUID>()
        let local = (library.items.filter(\.hasResumePoint) + library.queuedEntries)
            .filter { !$0.isHidden && localIDs.insert($0.id).inserted }
        let titleArt = library.items.filter { !$0.isHidden && ($0.posterURL != nil || $0.backdropURL != nil) }
        var remoteItems: [MediaItem] = []
        for remote in trackerPlayback {
            guard remote.updatedAt.isFinite, remote.updatedAt > 0,
                  remote.position.isFinite, remote.position > 0, remote.position < 100 else { continue }
            let isShow = remote.mediaType == "show" || (remote.mediaType == nil && remote.season >= 0 && remote.episode > 0)
            let type: ContentType = isShow ? .series : .movie
            let imdb = remote.imdb.flatMap { value in
                let id = value.lowercased()
                return id.hasPrefix("tt") && id.count > 2 && id.dropFirst(2).utf8.allSatisfy { (48...57).contains($0) } ? id : nil
            }
            let tmdb = remote.tmdb.flatMap { $0 > 0 ? $0 : nil }
            guard imdb != nil || tmdb != nil else { continue }
            if isShow && (remote.season < 0 || remote.episode < 1) { continue }
            let cid = ContentID(imdb: imdb, tmdb: tmdb, type: type)
            let episode = isShow ? EpisodeRef(season: remote.season, number: remote.episode) : nil
            let key = cid.stableKey + (episode.map { "|s\($0.season)e\($0.number)" } ?? "")
            let date = Date(timeIntervalSince1970: remote.updatedAt / 1000)
            let localArtwork = titleArt.first {
                guard let id = $0.contentID, id.type == type else { return false }
                return (imdb != nil && id.imdb?.lowercased() == imdb) || (tmdb != nil && id.tmdb == tmdb)
            }
            let fallbackArt = trackerArtwork[cid]
            let synced = MediaItem(id: trackerCardID(key), title: remote.title ?? localArtwork?.title ?? "Tracked title",
                                   sourceType: .addon, playbackURL: URL(string: "nova-tracker://progress")!,
                                   posterURL: localArtwork?.posterURL ?? fallbackArt?.posterURL,
                                   backdropURL: localArtwork?.backdropURL ?? fallbackArt?.backdropURL,
                                   duration: 100, lastPlayedPosition: remote.position,
                                   lastPlayedDate: date, contentID: cid, episode: episode,
                                   seriesTitle: isShow ? (remote.title ?? localArtwork?.seriesTitle) : nil)
            remoteItems.append(synced)
        }
        return ContinueWatchingPolicy.preferredResumeRows(
            local + remoteItems, aliases: library.items.filter { !$0.isHidden }
        ) { key in
            UserDefaults.standard.string(forKey: "nova.continueAuthority.\(key)")
        }
        .filter { !library.isDismissedFromHomeUpNext($0) }
    }


    private func homeRail(_ kind: SmartHomeRailKind) -> SmartHomeRail? {
        PersonalizedHomeEngine.rails(library: library, profile: profiles.activeProfile)
            .first { $0.kind == kind }
    }

    private var quickAccessRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                Button { path.append(HomeRoute.history) } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                Button { path.append(HomeRoute.collections) } label: {
                    Label("Collections", systemImage: "rectangle.stack")
                }
                Button { path.append(HomeRoute.watchStats) } label: {
                    Label("Watch Stats", systemImage: "chart.bar")
                }
            }
            .buttonStyle(NovaChipButtonStyle())
            .padding(.horizontal, OmniStyle.edge)
        }
    }

    private func trackerCardID(_ key: String) -> UUID {
        let hex = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let first = String(hex.prefix(32))
        let value = "\(first.prefix(8))-\(first.dropFirst(8).prefix(4))-\(first.dropFirst(12).prefix(4))-\(first.dropFirst(16).prefix(4))-\(first.dropFirst(20).prefix(12))"
        return UUID(uuidString: value) ?? UUID()
    }

    private func continueWatchingRow(_ items: [MediaItem], proxy: ScrollViewProxy) -> some View {
        OmniContinueWatchingRow(
            items: items,
            onPlay: { item in
                if item.playbackURL.scheme != "nova-tracker" && item.hasResumePoint {
                    resume(item)
                } else {
                    play(item)
                }
            },
            onRestart: restart,
            onRemove: removeFromUpNext,
            onFocusCard: { previewItem = nil; setCollapsed(true, proxy: proxy) }
        )
    }

    private func heroHeight(in pageHeight: CGFloat) -> CGFloat {
        #if os(tvOS)
        pageHeight * (heroCollapsed ? OmniStyle.heroCollapsedFraction : OmniStyle.heroHeightFraction)
        #elseif os(macOS)
        max(285, pageHeight * 0.68)
        #else
        Theme.isPad ? max(460, pageHeight * 0.62) : max(420, pageHeight * 0.6)
        #endif
    }

    /// The Top Row feeds the hero; history covers installs with no catalogs yet.
    private func feedHero(_ items: [CatalogItem]) {
        let featured = items.filter { $0.backdropURL != nil }.prefix(8)
        heroItems = featured.isEmpty ? historyHeroFallback : Array(featured)
    }

    private var historyHeroFallback: [CatalogItem] {
        Array(library.viewingHistoryHeroItems.prefix(8)).map { $0.asCatalogItem() }
    }

    private func focusRow(_ item: CatalogItem, proxy: ScrollViewProxy) {
        previewItem = item
        setCollapsed(true, proxy: proxy)
    }

    private func setCollapsed(_ collapsed: Bool, proxy: ScrollViewProxy) {
        #if os(tvOS)
        guard heroCollapsed != collapsed else { return }
        withAnimation((Theme.isReduceMotion || profiles.preferences.reduceArtworkMotion)
                      ? nil : .easeInOut(duration: 0.3)) {
            heroCollapsed = collapsed
            if !collapsed { proxy.scrollTo("hero", anchor: .top) }
        }
        #endif
    }

    // MARK: - Chrome

    @ViewBuilder
    private func topBar(safeInset: CGFloat) -> some View {
        #if os(iOS)
        HStack {
            Text("Nova")
                .font(.appFont(Theme.isPad ? 30 : 26, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityLabel("Nova Home")
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Spacer(minLength: 12)
            Button { showProfiles = true } label: {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch Profile")
        }
        .frame(minHeight: NovaNavigationChrome.launcherSize)
        .padding(.leading, NovaNavigationChrome.sideInset + NovaNavigationChrome.launcherSize + 12)
        .padding(.trailing, OmniStyle.edge)
        .padding(.top, safeInset + NovaNavigationChrome.topInset)
        #else
        EmptyView()
        #endif
    }

    #if !os(tvOS)
    /// Omni iOS keeps a soft, blurred copy of the featured art behind the whole
    /// page. Nova's is dimmer so rows stay the focus.
    private var blurredBackdrop: some View {
        ZStack {
            Theme.Colors.background
            if let backdropURL {
                CachedAsyncImage(url: backdropURL, maxPixel: 600) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Color.clear
                }
                .blur(radius: 60, opaque: true)
                .opacity(0.4)
                .id(backdropURL)
                .transition(.opacity)
                LinearGradient(colors: [.clear, Theme.Colors.background.opacity(0.85), Theme.Colors.background],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        .animation((Theme.isReduceMotion || profiles.preferences.reduceArtworkMotion)
                   ? nil : .easeInOut(duration: 0.6), value: backdropURL)
        .accessibilityHidden(true)
    }
    #endif

    #if os(iOS)
    /// iPhone has no sidebar, so catalog groups sit under the hero as cards.
    private var groupCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                OmniGroupCard(title: "Movies", systemImage: "film",
                              artwork: posters(series: false)) { nav.selection = .movies }
                OmniGroupCard(title: "Series", systemImage: "tv",
                              artwork: posters(series: true)) { nav.selection = .series }
                if !env.liveTVSources.allChannels.isEmpty {
                    OmniGroupCard(title: "Live TV", systemImage: "dot.radiowaves.left.and.right",
                                  artwork: Array(env.liveTVSources.allChannels.compactMap(\.logoURL).prefix(2))) {
                        path.append(HomeRoute.liveTV)
                    }
                }
                OmniGroupCard(title: "Collections", systemImage: "rectangle.stack",
                              artwork: Array(library.favorites.compactMap(\.posterURL).prefix(2))) {
                    path.append(HomeRoute.collections)
                }
            }
            .padding(.horizontal, OmniStyle.edge)
            .padding(.vertical, 6)
        }
        .scrollClipDisabled()
    }

    private func posters(series: Bool) -> [URL] {
        Array(library.items.filter { $0.isSeries == series }.compactMap(\.posterURL).prefix(2))
    }
    #endif

    // MARK: - Destinations

    @ViewBuilder
    private func destination(for route: HomeRoute) -> some View {
        switch route {
        case .liveTV:
            LiveTVView()
        case .sources:
            SourcesView()
        case .collections:
            CollectionsView()
        case .history:
            WatchHistoryTimelineView()
        case .smartCollections:
            SmartCollectionsView()
        case .watchStats:
            WatchStatsView()
        case .streams(let item):
            StreamPickerView(catalog: item, episode: nil)
        case .localDetails(let item):
            MediaDetailView(item: item, onPlay: { play(item) })
        }
    }

    // MARK: - Actions

    /// Movies go straight to streams like Omni's hero; series open their page so
    /// the viewer can pick an episode.
    private func playFeatured(_ item: CatalogItem) {
        if item.isSeries { path.append(item) } else { path.append(HomeRoute.streams(item)) }
    }

    private func play(_ item: MediaItem) {
        autoResumeSelection = false
        Haptics.impact(.medium)
        if item.playbackURL.scheme == "nova-tracker" {
            path.append(item.asCatalogItem())
            return
        }
        selectedItem = item
    }

    private func resume(_ item: MediaItem) {
        Haptics.impact(.medium)
        autoResumeSelection = true
        selectedItem = item
    }

    private func restart(_ item: MediaItem) {
        autoResumeSelection = false
        if item.playbackURL.scheme == "nova-tracker" { path.append(item.asCatalogItem()); return }
        library.clearProgress(for: item.id)
        var fresh = item
        fresh.lastPlayedPosition = 0
        selectedItem = fresh
    }

    private func removeFromUpNext(_ item: MediaItem) {
        if item.playbackURL.scheme == "nova-tracker" { return }
        withAnimation { library.dismissFromHomeUpNext(item) }
    }

    private func refreshShelves() async {
        await env.shelfLoader.clearCache()
        shelfRefreshToken = UUID()
    }

    // MARK: - Setup / empty states

    private var welcomeState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Nova")
                .font(.appFont(welcomeTitle * 0.55, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
            Text("All your entertainment.\nOne place.")
                .font(.appFont(welcomeTitle, weight: .bold))
                .foregroundStyle(.white)
            Text("Connect a media source or install an addon, and Nova will build your Home from its catalogs.")
                .font(.appFont(welcomeTitle * 0.38))
                .foregroundStyle(.white.opacity(0.7))
                .frame(maxWidth: 760, alignment: .leading)
            Button { nav.selection = .settings } label: {
                Label("Set Up Sources", systemImage: "gearshape")
                    .font(.appFont(welcomeTitle * 0.36, weight: .semibold))
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: true))
            .padding(.top, 10)
        }
        .padding(OmniStyle.edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .padding(.bottom, 60)
    }

    private var welcomeTitle: CGFloat {
        #if os(tvOS)
        64
        #else
        Theme.isPad ? 46 : 34
        #endif
    }

    private var setupBanner: some View {
        Button { nav.selection = .settings } label: {
            HStack(spacing: 14) {
                Image(systemName: "checklist")
                    .font(.system(size: 22, weight: .semibold))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Finish setting up Nova").font(.appFont(16, weight: .bold))
                    Text("Add a TMDB key for artwork, logos and catalog rows.")
                        .font(.appFont(13))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.5))
            }
            .foregroundStyle(.white)
            .padding(16)
            .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: OmniStyle.cardRadius, style: .continuous))
            .padding(.horizontal, OmniStyle.edge)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Queue management

struct QueueManageView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let entries = library.queuedEntries
        let rowIDs = entries.map(\.id)
        return NavigationStack {
            Group {
                if entries.isEmpty {
                    EmptyStateView(systemImage: "text.badge.plus",
                                   title: "Your queue is empty",
                                   message: "Add titles from any detail page or poster menu.")
                } else {
                    List {
                        ForEach(entries) { item in
                            HStack(spacing: Theme.Spacing.md) {
                                PosterImage(url: item.posterURL, width: 44, height: 66)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayTitle)
                                        .font(.appFont(18, weight: .semibold))
                                        .foregroundStyle(Theme.Colors.textPrimary)
                                        .lineLimit(1)
                                    Text(item.hasResumePoint ? "In progress" : "Ready to watch")
                                        .font(.appFont(14))
                                        .foregroundStyle(item.hasResumePoint ? Theme.Colors.accent : Theme.Colors.textSecondary)
                                }
                                Spacer()
                            }
                            // Accessibility: read poster, title, and status as one element.
                            .accessibilityElement(children: .combine)
                            .listRowBackground(Theme.Colors.card)
                        }
                        .onMove { library.moveQueueRows(rowIDs, from: $0, to: $1) }
                        .onDelete { indexes in
                            library.removeFromQueue(ids: Set(indexes.compactMap { rowIDs.indices.contains($0) ? rowIDs[$0] : nil }))
                        }
                    }
                    #if os(iOS)
                    .scrollContentBackground(.hidden)
                    #endif
                }
            }
            .background(Theme.Colors.appBackground.ignoresSafeArea())
            .navigationTitle("Up Next")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
                #endif
            }
        }
    }
}
