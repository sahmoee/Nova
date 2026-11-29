//
//  RootView.swift
//  Nova
//
//  Omni-style adaptive shell. tvOS keeps a persistent sidebar (icon rail that
//  expands on focus), iPad and Mac use a split-view sidebar with the same sections,
//  and iPhone uses the system tab bar. Every section owns an independent
//  NavigationStack through NavigationCoordinator.
//

import SwiftUI

struct RootView: View {
    @StateObject private var nav = NavigationCoordinator()
    @StateObject private var nowPlaying = NowPlayingStore.shared
    @StateObject private var accentManager = AccentManager.shared
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore

    #if os(tvOS)
    @State private var showRemoteHelp = false
    @State private var mountedTVTabs: Set<AppTab> = [.home]
    @FocusState private var sidebarFocus: AppTab?
    @AppStorage(OmniLayoutKey.sidebarStyle) private var sidebarStyleRaw = OmniSidebarStyle.rail.rawValue
    #endif
    private struct IncomingSetup: Identifiable {
        let id = UUID()
        let code: String
    }
    @State private var incomingSetup: IncomingSetup?
    @State private var showWhatsNew = false
    @AppStorage("hasSeenPersonalMediaDisclosure") private var hasSeenDisclosure = false
    @State private var reopenItem: MediaItem?
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        rootContent
            #if os(tvOS)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            #endif
            .preferredColorScheme(.dark)
            .environmentObject(nav)
            .environment(\.dynamicAccent, accentManager.accent)
            .tint(accentManager.accent)
            .onOpenURL { url in
                if let code = DeepLink.setupCode(from: url) {
                    incomingSetup = IncomingSetup(code: code)
                } else {
                    nav.handle(url: url)
                }
            }
            .sheet(item: $incomingSetup) { setup in
                NavigationStack {
                    BackupView(initialShareCode: setup.code)
                        .toolbar { Button("Close") { incomingSetup = nil } }
                }
                .environmentObject(env)
            }
            .novaFullScreenCover(item: $reopenItem) { item in
                // NavigationStack so the player's internal next-episode navigation
                // works, and the cover guarantees nothing else is visible behind it.
                NavigationStack {
                    PlayerView(item: item, autoResume: true)
                }
                .environmentObject(env)
                .environmentObject(nav)
            }
            .toastHost()
            .novaFullScreenCover(isPresented: Binding(
                get: { !hasSeenDisclosure },
                set: { newValue in if !newValue { hasSeenDisclosure = true } }
            )) {
                PersonalMediaDisclosureView { hasSeenDisclosure = true }
            }
            .onAppear(perform: maybeShowWhatsNew)
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await autoSyncFromCloud()
                await env.libraryFolders.scanNewFolders(using: env)
            }
            .onReceive(CloudSync.shared.externalChange) { keys in
                if keys.contains(BackupCompatibility.currentCloudKey) {
                    Task { await autoSyncFromCloud() }
                }
                if keys.contains("cloud.smbShares") || keys.contains(where: { $0.hasPrefix(LibraryFolderMirror.prefix) }) {
                    Task {
                        // Give both independently delivered stores a chance to apply
                        // their values before searching for a matching definition.
                        try? await Task.sleep(for: .seconds(1))
                        guard scenePhase == .active else { return }
                        await env.libraryFolders.scanNewFolders(using: env)
                    }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    BackupManager.shared.createBackup()
                }
            }
            .sheet(isPresented: $showWhatsNew, onDismiss: {
                WhatsNewTracker.shared.markSeen()
            }) {
                WhatsNewView(note: WhatsNewTracker.shared.currentNote) {
                    showWhatsNew = false
                }
                #if os(iOS)
                .presentationDragIndicator(.visible)
                #endif
            }
            .alert("Install this addon?", isPresented: Binding(
                get: { nav.pendingAddonInstall != nil },
                set: { if !$0 { nav.pendingAddonInstall = nil } }
            )) {
                Button("Install") {
                    guard let url = nav.pendingAddonInstall else { return }
                    nav.pendingAddonInstall = nil
                    Task {
                        do {
                            let addon = try await env.addonStore.install(manifestURL: url)
                            ToastCenter.shared.show("Installed \(addon.name)", systemImage: "puzzlepiece.extension.fill")
                        } catch {
                            ToastCenter.shared.show("Couldn't install that addon", systemImage: "exclamationmark.triangle")
                        }
                    }
                }
                Button("Cancel", role: .cancel) { nav.pendingAddonInstall = nil }
            } message: {
                Text("A link asked Nova to add the addon at \(nav.pendingAddonInstall?.host ?? "an unknown site"). Only install addons you trust.")
            }

    }

    // MARK: - Adaptive shell

    @ViewBuilder
    private var rootContent: some View {
        #if os(tvOS)
        televisionTabRoot
        #elseif os(macOS)
        // NavigationSplitView owns native column collapse when a Mac window narrows.
        iPadSidebarRoot
        #else
        if horizontalSizeClass == .regular {
            iPadSidebarRoot
        } else {
            iPhoneTabRoot
        }
        #endif
    }

    #if os(iOS)
    /// iPhone uses the system tab bar; each tab keeps its own stack and the
    /// mini-player rides above the bar.
    private var iPhoneTabRoot: some View {
        TabView(selection: phoneSelection) {
            ForEach(AppTab.phoneTabs, id: \.self) { tab in
                screen(for: tab)
                    .safeAreaInset(edge: .bottom, spacing: 0) { nowPlayingBar }
                    .tabItem { Label(tab.title, systemImage: tab.systemImage) }
                    .tag(tab)
            }
        }
        .tint(.white)
    }

    /// Movies, Series and AI are not phone tabs; they route into Home and Search.
    private var phoneSelection: Binding<AppTab> {
        Binding(
            get: {
                switch nav.selection {
                case .movies, .series: return .home
                case .ai: return .discover
                default: return nav.selection
                }
            },
            set: { nav.selectionBinding.wrappedValue = $0 }
        )
    }
    #endif

    #if os(tvOS)
    private var sidebarStyle: OmniSidebarStyle { OmniSidebarStyle(rawValue: sidebarStyleRaw) ?? .rail }

    /// Sections stay mounted after their first visit, retaining focus, filters and
    /// navigation history. Content sits right of the icon rail; the expanded
    /// sidebar overlays it.
    private var televisionTabRoot: some View {
        ZStack(alignment: .leading) {
            Theme.Colors.background.ignoresSafeArea()
            ZStack(alignment: .bottom) {
                ForEach(AppTab.allCases.filter { mountedTVTabs.contains($0) }, id: \.self) { tab in
                    screen(for: tab)
                        .opacity(nav.selection == tab ? 1 : 0)
                        .disabled(nav.selection != tab)
                        .allowsHitTesting(nav.selection == tab)
                        .accessibilityHidden(nav.selection != tab)
                }
                if nav.isAtRoot(nav.selection) {
                    nowPlayingBar
                        .padding(.horizontal, OmniStyle.edge)
                        .padding(.bottom, 24)
                }
            }
            .padding(.leading, sidebarStyle == .rail ? OmniStyle.sidebarRailWidth : 0)
            .focusSection()

            NovaSidebar(selection: nav.selectionBinding, focusedTab: $sidebarFocus) {
                showRemoteHelp = true
            }
            .zIndex(10)
        }
        .ignoresSafeArea(edges: .leading)
        .environment(\.openTVMenu, {
            guard !nowPlaying.playerPresented else { return }
            sidebarFocus = nav.selection == .ai ? .discover : nav.selection
        })
        .onChange(of: nav.selection) { _, tab in mountedTVTabs.insert(tab) }
        .sheet(isPresented: $showRemoteHelp) { TVRemoteHelpView() }
    }
    #endif

    #if os(iOS) || os(macOS)
    /// iPad and Mac use the Apple TV / Music-style persistent sidebar with the active
    /// section filling the detail column. The mini-player remains pinned above the
    /// bottom safe area and never replaces the sidebar.
    private var iPadSidebarRoot: some View {
        NavigationSplitView {
            List(AppTab.primaryTabs, id: \.self, selection: sidebarSelection) { tab in
                Label(tab.title, systemImage: tab.systemImage)
                    .font(.appFont(18, weight: .medium))
                    .tag(tab)
                    .padding(.vertical, 4)
            }
            .navigationTitle("Nova")
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(.ultraThinMaterial)
            .safeAreaInset(edge: .bottom) {
                AppleTVProfileButton(store: ViewingProfileStore.shared) {
                    nav.selection = .settings
                }
                .padding(Theme.Spacing.md)
            }
        } detail: {
            ZStack(alignment: .bottom) {
                Theme.Colors.appBackground.ignoresSafeArea()
                activeScreen
                    .safeAreaInset(edge: .bottom, spacing: 0) { nowPlayingBar }
            }
        }
        .tint(accentManager.accent)
    }

    private var sidebarSelection: Binding<AppTab?> {
        Binding(
            get: { nav.selection },
            set: { newValue in
                guard let tab = newValue else { return }
                if tab == nav.selection { nav.popToRoot(tab) }
                nav.selection = tab
            }
        )
    }
    #endif

    @ViewBuilder
    private var activeScreen: some View { screen(for: nav.selection) }

    @ViewBuilder
    private func screen(for tab: AppTab) -> some View {
        Group {
            switch tab {
            case .home:     HomeView(path: $nav.homePath)
            case .discover: DiscoverView(path: $nav.discoverPath)
            case .movies:   CatalogBrowseView(contentType: .movie, path: $nav.moviesPath, addonStore: env.addonStore)
            case .series:   CatalogBrowseView(contentType: .series, path: $nav.seriesPath, addonStore: env.addonStore)
            case .library:  LibraryView(path: $nav.libraryPath)
            case .ai:       AIView(path: $nav.aiPath)
            case .settings: SettingsView(path: $nav.settingsPath)
            }
        }
        .environmentObject(env)
        .environmentObject(env.library)
        .environmentObject(env.progress)
        .environmentObject(settings)
    }

    // MARK: - Now Playing mini-player

    /// Whether the mini bar is currently on screen, driving its show/hide animation.
    private var miniBarVisible: Bool {
        nowPlaying.current != nil && reopenItem == nil && !nowPlaying.playerPresented
    }

    private var nowPlayingBar: some View {
        // ZStack container so the bar's insertion/removal transition is animated
        // (springs in/out) instead of snapping when playback state flips.
        ZStack {
            nowPlayingBarContent
        }
        .animation(Theme.Motion.spring, value: miniBarVisible)
    }

    @ViewBuilder
    private var nowPlayingBarContent: some View {
        if let item = nowPlaying.current, reopenItem == nil, !nowPlaying.playerPresented {
            let isTV = PlatformCapabilities.platform == .appleTV
            VStack(spacing: 0) {
                HStack(spacing: isTV ? Theme.Spacing.md : Theme.Spacing.sm) {
                    Button { reopenItem = item } label: {
                        HStack(spacing: isTV ? Theme.Spacing.md : Theme.Spacing.sm) {
                            PosterImage(url: item.posterURL,
                                        width: isTV ? 78 : 50,
                                        height: isTV ? 78 : 50)
                                .clipShape(RoundedRectangle(cornerRadius: isTV ? 10 : 7,
                                                            style: .continuous))

                            VStack(alignment: .leading, spacing: isTV ? 5 : 2) {
                                Text(item.displayTitle)
                                    .font(.appFont(isTV ? 20 : 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(nowPlayingSubtitle(item))
                                    .font(.appFont(isTV ? 16 : 13))
                                    .foregroundStyle(.white.opacity(0.7))
                                    .lineLimit(1)
                                    // Roll the percent digits instead of hard-swapping.
                                    .contentTransition(.numericText())
                                    .animation(.easeInOut(duration: 0.3), value: nowPlaying.progress)
                            }
                            Spacer(minLength: Theme.Spacing.sm)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Now Playing, \(item.displayTitle)")
                    .accessibilityValue(nowPlayingSubtitle(item))
                    .accessibilityHint("Open the player")

                    Button {
                        // Light tap confirms resuming playback (no-op on tvOS).
                        Haptics.impact(.light)
                        reopenItem = item
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.appFont(isTV ? 24 : 18, weight: .semibold))
                            .foregroundStyle(Theme.Colors.onAccent)
                            .frame(width: isTV ? 58 : 42, height: isTV ? 58 : 42)
                            .background(Theme.Colors.focusedControl, in: Circle())
                    }
                    .buttonStyle(NovaIconButtonStyle())
                    .accessibilityLabel("Resume playback")
                    .accessibilityHint("Open the player and continue \(item.displayTitle)")

                    Menu {
                        Button { reopenItem = item } label: {
                            Label("Open Player", systemImage: "rectangle.inset.filled.and.person.filled")
                        }
                        Button(role: .destructive) { withAnimation { nowPlaying.clear() } } label: {
                            Label("Dismiss Now Playing", systemImage: "xmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.appFont(isTV ? 21 : 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.76))
                            .frame(width: isTV ? 50 : 38, height: isTV ? 50 : 38)
                    }
                    .buttonStyle(NovaIconButtonStyle())
                    .accessibilityLabel("Now Playing menu")
                }
                .padding(.horizontal, isTV ? Theme.Spacing.md : 12)
                .padding(.vertical, isTV ? Theme.Spacing.sm : 8)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.14))
                        Capsule().fill(Theme.Colors.accent)
                            .frame(width: geo.size.width * nowPlaying.progress)
                    }
                }
                // Glide the progress capsule to new widths instead of jumping.
                .animation(.linear(duration: 0.3), value: nowPlaying.progress)
                .frame(height: isTV ? 5 : 3)
                .padding(.horizontal, isTV ? Theme.Spacing.md : 12)
                .padding(.bottom, isTV ? 12 : 8)
                .accessibilityHidden(true)
            }
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: isTV ? 20 : 16,
                                             style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: isTV ? 20 : 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.36), radius: 22, y: 10)
            .padding(.horizontal, isTV ? 0 : 10)
            .padding(.bottom, isTV ? 0 : 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func nowPlayingSubtitle(_ item: MediaItem) -> String {
        let percent = Int(nowPlaying.progress * 100)
        let episode = item.subtitleLine.isEmpty ? nil : item.subtitleLine
        if let episode {
            return "\(episode) · \(percent)% complete"
        }
        return percent > 0 ? "Paused · \(percent)% complete" : "Paused · Resume"
    }

    // MARK: - Lifecycle

    private func maybeShowWhatsNew() {
        let defaults = UserDefaults.standard
        let launchedKey = "app.hasLaunchedBefore"
        if !defaults.bool(forKey: launchedKey) {
            defaults.set(true, forKey: launchedKey)
            WhatsNewTracker.shared.markSeen()
        }
        if WhatsNewTracker.shared.shouldShow() { showWhatsNew = true }
    }

    private func autoSyncFromCloud() async {
        let backup = BackupManager.shared
        CloudSync.shared.pull()
        await backup.refreshCloudStatus()
        guard !Task.isCancelled else { return }
        if backup.autoSyncOnLaunch() {
            ToastCenter.shared.show("Synced from iCloud", systemImage: "checkmark.icloud.fill")
        }
    }

}

// MARK: - Anime tab (boxd feature #3)
// A dedicated anime catalog: Japanese-origin Animation titles across several shelves,
// each poster routing into the shared ContentDetailView. Uses the app's boxd-themed
// tokens so it matches the rest of Nova.
struct AnimeView: View {
    @EnvironmentObject private var env: AppEnvironment

    private struct AnimeShelf: Identifiable {
        let id = UUID(); let title: String; let items: [CatalogItem]
    }
    @State private var shelves: [AnimeShelf] = []
    @State private var loaded = false

    var body: some View {
        ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.rowGap) {
                    if !loaded && shelves.isEmpty {
                        ProgressView().tint(Theme.Colors.accent)
                            .frame(maxWidth: .infinity).padding(.top, 80)
                    }
                    ForEach(shelves) { shelf in
                        if !shelf.items.isEmpty { row(shelf) }
                    }
                }
                .padding(.vertical, Theme.Spacing.md)
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        .navigationTitle("Anime")
        .navigationDestination(for: CatalogItem.self) { ContentDetailView(item: $0) }
        .task { await load() }
    }

    private func row(_ shelf: AnimeShelf) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(shelf.title)
                .font(Theme.Font.sectionTitle())
                .foregroundStyle(Theme.Colors.textPrimary)
                .padding(.leading, Theme.Spacing.edge)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Theme.Spacing.md) {
                    ForEach(shelf.items) { item in
                        NavigationLink(value: item) { poster(item) }
                            .buttonStyle(NovaListRowStyle())
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
                .padding(.vertical, Theme.Spacing.sm)
            }
        }
    }

    private func poster(_ item: CatalogItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: item.posterURL,
                        width: Theme.CardSize.posterWidth,
                        height: Theme.CardSize.posterHeight,
                        title: item.title, year: item.year)
            Text(item.title)
                .font(.appFont(16, weight: .medium))
                .foregroundStyle(Theme.Colors.textPrimary)
                .lineLimit(1)
                .frame(width: Theme.CardSize.posterWidth, alignment: .leading)
        }
        .frame(width: Theme.CardSize.posterWidth)
    }

    private func load() async {
        guard !loaded else { return }
        async let popular = env.tmdb.popularAnimeShows()
        async let top = env.tmdb.topRatedAnimeShows()
        async let movies = env.tmdb.popularAnimeMovies()
        async let action = env.tmdb.animeShows(genre: 10759)
        async let comedy = env.tmdb.animeShows(genre: 35)
        async let fantasy = env.tmdb.animeShows(genre: 10765)
        shelves = [
            AnimeShelf(title: "Popular", items: (try? await popular) ?? []),
            AnimeShelf(title: "Top Rated", items: (try? await top) ?? []),
            AnimeShelf(title: "Anime Movies", items: (try? await movies) ?? []),
            AnimeShelf(title: "Action & Adventure", items: (try? await action) ?? []),
            AnimeShelf(title: "Comedy", items: (try? await comedy) ?? []),
            AnimeShelf(title: "Fantasy & Sci-Fi", items: (try? await fantasy) ?? [])
        ]
        loaded = true
    }
}

// MARK: - Airing calendar (tracked shows)
// An auto-updating calendar with exactly one entry per tracked series. It shows the
// latest released episode, or the next announced episode when a series has not aired
// yet. Older and individual library episodes never become separate calendar rows.
struct AiringCalendarView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var library: LibraryStore

    private struct Entry: Identifiable {
        let id = UUID(); let title: String; let poster: URL?
        let date: Date; let label: String; let catalog: CatalogItem
    }
    @State private var entries: [Entry] = []
    @State private var loading = false
    @State private var loaded = false

    private static let ymd: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()
    private static let dayHeader: DateFormatter = {
        // A template (not a fixed format) gives each locale its own order and wording.
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEEMMMd"); return f
    }()

    private var grouped: [(Date, [Entry])] {
        let g = Dictionary(grouping: entries) { Calendar.current.startOfDay(for: $0.date) }
        return g.keys.sorted().map { ($0, g[$0]!.sorted { $0.title < $1.title }) }
    }

    var body: some View {
        Group {
                if loading && entries.isEmpty {
                    ProgressView().tint(Theme.Colors.accent).frame(maxWidth: .infinity).padding(.top, 80)
                } else if entries.isEmpty {
                    VStack(spacing: Theme.Spacing.sm) {
                        Image(systemName: "calendar").font(.appFont(44)).foregroundStyle(Theme.Colors.textTertiary)
                        Text("No tracked episodes")
                            .font(.appFont(20, weight: .semibold)).foregroundStyle(Theme.Colors.textPrimary)
                        Text("Watch a series or add it to your library to track its latest release here.")
                            .font(.appFont(15)).foregroundStyle(Theme.Colors.textSecondary)
                            .multilineTextAlignment(.center).padding(.horizontal, Theme.Spacing.xl)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 80)
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                            ForEach(grouped, id: \.0) { day, items in
                                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                                    Text(Self.dayHeader.string(from: day))
                                        .font(Theme.Font.sectionTitle())
                                        .foregroundStyle(Theme.Colors.textPrimary)
                                        .padding(.leading, Theme.Spacing.edge)
                                    ForEach(items) { e in
                                        NavigationLink(value: e.catalog) { row(e) }
                                            .buttonStyle(NovaListRowStyle())
                                    }
                                }
                            }
                        }
                        .padding(.vertical, Theme.Spacing.md)
                    }
                }
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        .navigationTitle("Calendar")
        .navigationDestination(for: CatalogItem.self) { ContentDetailView(item: $0) }
        .task { await load() }
        #if os(iOS)
        // Pull-to-refresh needs a drag gesture the Siri Remote doesn't have.
        .refreshable { loaded = false; await load() }
        #endif
    }

    private func row(_ e: Entry) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            PosterImage(url: e.poster, width: 58, height: 87, title: e.title)
            VStack(alignment: .leading, spacing: 4) {
                Text(e.title).font(.appFont(17, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                Text(e.label).font(.appFont(14))
                    .foregroundStyle(Theme.Colors.textSecondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .contentShape(Rectangle())
    }

    private func trackedSeries() -> [MediaItem] {
        var seen = Set<Int>(); var out: [MediaItem] = []
        for m in (library.continueWatching + library.favorites + library.items) where m.isSeries {
            if let t = m.contentID?.tmdb, seen.insert(t).inserted { out.append(m) }
        }
        return out
    }

    private func load() async {
        guard !loaded else { return }
        loading = true
        let series = trackedSeries()
        var built: [Entry] = []
        for m in series {
            guard let tmdb = m.contentID?.tmdb else { continue }
            let upcoming = try? await env.tmdb.nextEpisodeToAir(tmdbID: tmdb)
            let latest = try? await env.tmdb.lastEpisodeToAir(tmdbID: tmdb)
            let today = Calendar.current.startOfDay(for: Date())
            let latestDate = latest.flatMap { $0.air_date }.flatMap(Self.ymd.date)
            let newlyReleased = latestDate.map { Calendar.current.startOfDay(for: $0) == today } == true ? latest : nil
            guard let episode = upcoming ?? newlyReleased,
                  let ds = episode.air_date, let d = Self.ymd.date(from: ds), d >= today else { continue }
            var label = String(format: "S%02dE%02d", episode.season_number ?? 0, episode.episode_number ?? 0)
            let number = episode.episode_number ?? 0
            let season = episode.season_number ?? 0
            let showCatalog = m.asCatalogItem()
            let episodeInfo = EpisodeInfo(season: season, number: number, title: episode.name)
            if let name = episode.name, !name.isEmpty {
                label += " · \(EpisodeSpoilerPolicy.displayTitle(episodeInfo, in: showCatalog, library: env.library))"
            }
            label += upcoming != nil ? " · Upcoming" : " · Released today"
            let cid = m.contentID ?? ContentID(imdb: nil, tmdb: tmdb, trakt: nil, type: .series)
            let catalog = CatalogItem(contentID: cid, title: m.displayTitle, posterURL: m.posterURL)
            built.append(Entry(title: m.displayTitle, poster: m.posterURL, date: d, label: label, catalog: catalog))
        }
        // Defensive de-duplication: trackedSeries already emits one item per TMDB show,
        // but preserve that invariant if another tracking source is added later.
        var seenShows = Set<String>()
        entries = built
            .sorted { $0.date < $1.date }
            .filter { seenShows.insert($0.catalog.contentID.stableKey).inserted }
        loaded = true; loading = false
    }
}
