//
//  HomeView.swift
//  Nova
//
//  Apple TV-style Watch Now experience shared by iPhone, iPad, and Apple TV.
//  The same information architecture is used everywhere while navigation, focus,
//  sheets, haptics, and device-only actions remain platform appropriate.
//

import SwiftUI

struct HomeView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore

    @StateObject private var shelfStore = HomeShelfStore.shared
    @StateObject private var profiles = ViewingProfileStore.shared
    @StateObject private var smbShares = SMBSharesModel()

    @State private var selectedItem: MediaItem?
    // These are referenced only by the iOS Home composition; keeping the simple
    // state declarations shared avoids duplicating otherwise shared menu helpers.
    @State private var showCustomize = false
    @State private var showQueue = false
    @State private var showProfiles = false
    @State private var heroIndex = 0
    @State private var shelfRefreshToken = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Namespace private var heroFocusNS

    enum HomeRoute: Hashable {
        case liveTV
        case sources
        case collections
        case history
        case smartCollections
        case watchStats
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.Colors.appBackground.ignoresSafeArea()

                if library.items.isEmpty && shelfStore.enabledShelves.isEmpty {
                    welcomeState
                } else {
                    watchNowContent
                }
            }
            #if os(tvOS)
            .tvRootMenu()
            #endif
            .fullScreenCover(item: $selectedItem) { item in
                // Present the player as a full-screen cover so no tab bar, sidebar,
                // or mini-bar remains visible during playback on any platform.
                NavigationStack { PlayerView(item: item) }
            }
            .navigationDestination(for: CatalogItem.self) { item in
                ContentDetailView(item: item)
            }
            .navigationDestination(for: HomeRoute.self) { route in
                destination(for: route)
            }
            #if os(iOS)
            .sheet(isPresented: $showCustomize) {
                HomeCustomizeView()
            }
            .sheet(isPresented: $showQueue) {
                QueueManageView()
            }
            .sheet(isPresented: $showProfiles) {
                ViewingProfileSwitcherView(store: profiles)
            }
            #endif
        }
    }

    // MARK: - Watch Now

    private var watchNowContent: some View {
        #if os(tvOS)
        tvWatchNowContent
        #else
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.isCompact ? Theme.Spacing.lg : Theme.Spacing.rowGap) {
                if !env.tmdb.hasKey {
                    setupBanner
                }

                heroCarousel

                AppleTVUpNextRail(
                    items: PersonalizedHomeEngine.upNext(library: library),
                    onPlay: play,
                    onRestart: restart,
                    onRemove: removeFromUpNext,
                    onManage: { showQueue = true }
                )

                additionalHomeSections
            }
            .padding(.bottom, Theme.Spacing.xl)
        }
        // The artwork is the page header, so it reaches behind the status area.
        // ImmersiveFeaturedHero keeps the complete foreground artwork aspect-fit.
        .ignoresSafeArea(edges: .top)
        .refreshable { await refreshShelves() }
        #endif
    }

    #if os(tvOS)
    private var tvWatchNowContent: some View {
        GeometryReader { geometry in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    TVHomeHeroCarousel(
                        items: heroItems,
                        height: max(620, geometry.size.height * 0.74),
                        autoAdvance: profiles.preferences.autoAdvanceHero,
                        isActive: nav.selection == .home && path.isEmpty && selectedItem == nil
                            && scenePhase == .active,
                        reduceArtworkMotion: profiles.preferences.reduceArtworkMotion,
                        playFocusNamespace: heroFocusNS,
                        onPlay: play,
                        onOpen: openDetail
                    )
                    .overlay(alignment: .topLeading) {
                        TVPageHeading(title: "Home", systemImage: "house")
                            .accessibilityIdentifier("home.menu")
                            .padding(.leading, TVReferenceStyle.edge)
                            .padding(.top, TVReferenceStyle.top)
                    }

                    TVContinueWatchingRail(
                        items: PersonalizedHomeEngine.upNext(library: library),
                        availableWidth: geometry.size.width,
                        onPlay: play,
                        onRestart: restart,
                        onRemove: removeFromUpNext
                    )

                    additionalHomeSections
                }
                .padding(.bottom, 64)
            }
            .scrollClipDisabled()
            .focusScope(heroFocusNS)
        }
        .ignoresSafeArea()
    }

    #endif

    @ViewBuilder
    private var additionalHomeSections: some View {
        #if os(tvOS)
        // Home is a viewing surface on television, not a setup dashboard. Source
        // health, profile editing, and shelf configuration live in Settings.
        if profiles.preferences.showBecauseYouWatched,
           let anchor = library.recentlyWatched.first {
            BecauseYouWatchedCatalogRail(anchor: anchor) { catalog in
                path.append(catalog)
            }
        }

        ForEach(Array(primarySmartRails.prefix(4))) { rail in
            AppleTVSmartRailView(rail: rail, onSelect: openDetail)
        }

        Group {
            ForEach(Array(shelfStore.enabledShelves.prefix(6))) { shelf in
                CatalogShelfRow(shelf: shelf, showSourceLabel: false)
            }
        }
        .id(shelfRefreshToken)
        #else
        if profiles.preferences.showQuickAccess {
            StreamingDiscoverGrid(items: Array(quickAccessItems.prefix(4)))
        }

        if profiles.preferences.showBecauseYouWatched,
           let anchor = library.recentlyWatched.first {
            BecauseYouWatchedCatalogRail(anchor: anchor) { catalog in
                path.append(catalog)
            }
        }

        ForEach(primarySmartRails) { rail in
            AppleTVSmartRailView(rail: rail, onSelect: openDetail)
        }

        // Editorial catalog rows remain network-backed and user-customizable,
        // but now sit inside the same Watch Now feed as personal rails.
        Group {
            ForEach(shelfStore.enabledShelves) { shelf in
                CatalogShelfRow(shelf: shelf, showSourceLabel: false)
            }
        }
        .id(shelfRefreshToken)

        if profiles.preferences.showSourceHub {
            AppleTVSourceHub(items: sourceHealthItems) {
                path.append(HomeRoute.sources)
            }
        }

        if profiles.preferences.showSmartCollections {
            smartCollectionsFooter
        }
        #endif
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.sm) {
            Text("Nova")
                .font(.appFont(PlatformCapabilities.platform == .appleTV ? 38 : 34, weight: .semibold, design: .serif))
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityLabel("Nova Home")
            if !Theme.isCompact {
                Text("WATCH NOW")
                    .font(.appFont(13, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            Spacer()
            homeMenu
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.top, PlatformCapabilities.platform == .appleTV ? Theme.Spacing.xl : Theme.Spacing.md)
    }

    // MARK: - Hero

    private var heroItems: [MediaItem] {
        library.viewingHistoryHeroItems
    }

    #if os(iOS)
    @ViewBuilder
    private var heroCarousel: some View {
        let items = heroItems
        let heroHeight = PlatformCapabilities.homeHeroHeight(
            for: PlatformCapabilities.platform,
            accessibilityText: dynamicTypeSize.isAccessibilitySize
        )
        let allowsHeroMotion = HeroMotionPolicy.allowsMotion(
            reduceArtworkMotion: profiles.preferences.reduceArtworkMotion,
            accessibilityReduceMotion: accessibilityReduceMotion
        )
        if items.isEmpty {
            fallbackHeader
        } else {
            VStack(spacing: Theme.Spacing.sm) {
                ZStack {
                    let safeIndex = min(heroIndex, items.count - 1)
                    let item = items[safeIndex]
                    ImmersiveFeaturedHero(item: item,
                                          height: heroHeight,
                                          onOpen: openDetail,
                                          onPlay: play)
                        .overlay(alignment: .top) { topBar }
                        .id(item.id)
                        .transition(.opacity)
                }
                .animation(allowsHeroMotion ? .easeInOut(duration: 0.55) : nil,
                           value: heroIndex)
                .frame(height: heroHeight)
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 25)
                        .onEnded { value in
                            guard items.count > 1 else { return }
                            if value.translation.width < -40 {
                                heroIndex = (heroIndex + 1) % items.count
                            } else if value.translation.width > 40 {
                                heroIndex = (heroIndex - 1 + items.count) % items.count
                            }
                        }
                )

                if items.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(items.indices, id: \.self) { index in
                            // The current page stretches into a pill, like system page controls.
                            Capsule()
                                .fill(index == heroIndex ? Color.white : Color.white.opacity(0.32))
                                .frame(width: index == heroIndex ? 18 : 7, height: 7)
                        }
                    }
                    .animation(allowsHeroMotion ? .easeOut(duration: 0.18) : nil, value: heroIndex)
                    // Accessibility: the dots are decorative; VoiceOver reads the hero itself.
                    .accessibilityHidden(true)
                }
            }
            .task(id: heroIndex) {
                // Warm the neighbouring heroes' artwork so a swipe or auto-advance
                // fades straight to a decoded image instead of a loading shimmer.
                if items.count > 1 {
                    let neighbours = [(heroIndex + 1) % items.count, (heroIndex - 1 + items.count) % items.count]
                    let urls = neighbours.compactMap { items[$0].backdropURL ?? items[$0].posterURL }
                    ImageLoader.shared.prefetch(urls, maxPixel: 1600)
                }
                guard profiles.preferences.autoAdvanceHero,
                      allowsHeroMotion,
                      items.count > 1 else { return }
                try? await Task.sleep(for: .seconds(9))
                guard !Task.isCancelled, scenePhase == .active else { return }
                withAnimation(allowsHeroMotion ? .easeInOut(duration: 0.5) : nil) {
                    heroIndex = (heroIndex + 1) % items.count
                }
            }
        }
    }

    #endif

    private var homeMenu: some View {
        Menu {
            Button { nav.selection = .discover } label: {
                Label("Search and Browse", systemImage: "magnifyingglass")
            }
            Button { showCustomize = true } label: {
                Label("Customize Home", systemImage: "slider.horizontal.3")
            }
            Button { showProfiles = true } label: {
                Label("Switch Profile", systemImage: "person.crop.circle")
            }
            Divider()
            Button { nav.selection = .settings } label: {
                Label("Settings", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.appFont(20, weight: .bold))
                .foregroundStyle(Theme.Colors.textPrimary)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .background(.thinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        }
        .novaIconStyle()
        .accessibilityLabel("Home menu")
    }

    // MARK: - Personal rails

    private var primarySmartRails: [SmartHomeRail] {
        let excluded: Set<SmartHomeRailKind> = [.becauseYouWatched, .recentlyAdded]
        return PersonalizedHomeEngine.distinctRails(
            library: library,
            profile: profiles.activeProfile,
            excluding: PersonalizedHomeEngine.upNext(library: library)
        )
            .filter { !excluded.contains($0.kind) }
            .filter { rail in
                if rail.kind == .recentlyWatched { return profiles.preferences.showWatchHistory }
                return true
            }
            .prefix(7)
            .map { $0 }
    }

    private var smartCollectionsFooter: some View {
        Button { path.append(HomeRoute.smartCollections) } label: {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: "rectangle.3.group.fill")
                    .font(.appFont(34, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Browse All Smart Collections")
                        .font(.appFont(21, weight: .bold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text("Finish Tonight, 4K, Binge Next, personal media, history, and more")
                        .font(.appFont(15))
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .padding(Theme.Spacing.lg)
            .background(.thinMaterial,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.largeCard, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.largeCard, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
            )
            .padding(.horizontal, Theme.Spacing.edge)
        }
        .buttonStyle(NovaListRowStyle())
    }

    // MARK: - Quick access / source hub

    private var quickAccessItems: [AppleTVQuickAccessItem] {
        [
            AppleTVQuickAccessItem(id: "library", title: "Library", subtitle: "Everything you saved", systemImage: "rectangle.stack.fill",
                                   artworkURLs: artworkURLs(from: library.items.sorted { $0.addedDate > $1.addedDate })) {
                nav.selection = .library
            },
            AppleTVQuickAccessItem(id: "live", title: "Live TV", subtitle: "Channels and guide", systemImage: "dot.radiowaves.left.and.right",
                                   artworkURLs: Array(env.liveTVSources.allChannels.compactMap(\.logoURL).prefix(3))) {
                path.append(HomeRoute.liveTV)
            },
            AppleTVQuickAccessItem(id: "collections", title: "Collections", subtitle: "Your custom lists", systemImage: "rectangle.stack.badge.plus",
                                   artworkURLs: collectionArtworkURLs) {
                path.append(HomeRoute.collections)
            },
            AppleTVQuickAccessItem(id: "history", title: "Watch History", subtitle: "Recently played titles", systemImage: "clock.arrow.circlepath",
                                   artworkURLs: artworkURLs(from: library.recentlyWatched)) {
                path.append(HomeRoute.history)
            },
            AppleTVQuickAccessItem(id: "smart", title: "Smart Collections", subtitle: "Automatic viewing lanes", systemImage: "sparkles.rectangle.stack",
                                   artworkURLs: artworkURLs(from: library.favorites)) {
                path.append(HomeRoute.smartCollections)
            },
            AppleTVQuickAccessItem(id: "sources", title: "Sources", subtitle: "Accounts, addons, and shares", systemImage: "point.3.connected.trianglepath.dotted",
                                   artworkURLs: artworkURLs(from: library.items)) {
                path.append(HomeRoute.sources)
            }
        ]
    }

    private var collectionArtworkURLs: [URL] {
        let items = library.collections.flatMap { library.items(in: $0) }
        return artworkURLs(from: items)
    }

    private func artworkURLs(from items: [MediaItem]) -> [URL] {
        var seen = Set<URL>()
        return Array(items.compactMap { $0.backdropURL ?? $0.posterURL }
            .filter { seen.insert($0).inserted }
            .prefix(3))
    }

    private var sourceHealthItems: [SourceHealthItem] {
        SourceHealth.all(addonStore: env.addonStore, smbShareCount: smbShares.shares.count)
    }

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
        }
    }

    // MARK: - Actions

    private func play(_ item: MediaItem) {
        Haptics.impact(.medium)
        selectedItem = item
    }

    private func openDetail(_ item: MediaItem) {
        path.append(item.asCatalogItem())
    }

    private func restart(_ item: MediaItem) {
        library.clearProgress(for: item.id)
        var fresh = item
        fresh.lastPlayedPosition = 0
        selectedItem = fresh
    }

    private func removeFromUpNext(_ item: MediaItem) {
        withAnimation {
            library.clearProgress(for: item.id)
            library.removeFromQueue(item)
        }
    }

    private func refreshShelves() async {
        await env.shelfLoader.clearCache()
        shelfRefreshToken = UUID()
    }

    // MARK: - Setup / empty states

    private var welcomeState: some View {
        #if os(tvOS)
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                Theme.Colors.background
                RadialGradient(
                    colors: [.white.opacity(0.08), .clear],
                    center: .topTrailing,
                    startRadius: 20,
                    endRadius: geometry.size.width * 0.72
                )

                VStack(alignment: .leading, spacing: 18) {
                    Text("All your entertainment.\nOne place.")
                        .font(.appFont(64, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text("Connect a media source, then Nova will place your library, progress, and recommendations here.")
                        .font(.appFont(25))
                        .foregroundStyle(.white.opacity(0.70))
                        .frame(maxWidth: 760, alignment: .leading)
                    Button {
                        nav.selection = .settings
                    } label: {
                        Label("Open Settings", systemImage: "gearshape")
                            .font(.appFont(25, weight: .semibold))
                            .padding(.horizontal, 26)
                            .frame(height: 58)
                    }
                    .buttonStyle(TVReferenceButtonStyle(selected: true))
                    .padding(.top, 10)
                }
                .padding(.leading, TVReferenceStyle.edge)
                .padding(.bottom, 130)

                TVPageHeading(title: "Home", systemImage: "house")
                    .padding(.leading, TVReferenceStyle.edge)
                    .padding(.top, TVReferenceStyle.top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
        #else
        VStack(spacing: Theme.Spacing.lg) {
            EmptyStateView(
                systemImage: "play.tv.fill",
                title: "Welcome to Nova",
                message: "Connect your sources and Nova will build a personalized Watch Now experience across iPhone, iPad, and Apple TV.",
                actionTitle: "Set Up Sources",
                action: { nav.selection = .settings }
            )
            AppleTVProfileButton(store: profiles) { showProfiles = true }
        }
        #endif
    }

    private var setupBanner: some View {
        Button { nav.selection = .settings } label: {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: "checklist")
                    .font(.appFont(28, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Finish setting up Nova")
                        .font(.appFont(20, weight: .bold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text("Add your TMDB key for artwork, details, editorial shelves, and recommendations.")
                        .font(.appFont(15))
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(Theme.Colors.textTertiary)
            }
            .padding(Theme.Spacing.lg)
            .background(.thinMaterial,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.largeCard, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.largeCard, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
            )
            .padding(.horizontal, Theme.Spacing.edge)
        }
        .buttonStyle(NovaListRowStyle())
    }

    private var fallbackHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("Your personal media hub")
                    .font(Theme.Font.screenTitle())
                    .screenTitleStyle()
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text("Start watching a movie or show to build your rotating hero.")
                    .font(.appFont(17))
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            Spacer()
            homeMenu
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.vertical, Theme.Spacing.lg)
    }
}

// MARK: - Queue management

struct QueueManageView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if library.queuedItems.isEmpty {
                    EmptyStateView(systemImage: "text.badge.plus",
                                   title: "Your queue is empty",
                                   message: "Add titles from any detail page or poster menu.")
                } else {
                    List {
                        ForEach(library.queuedItems) { item in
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
                        .onMove { library.moveInQueue(from: $0, to: $1) }
                        .onDelete { indexes in
                            for index in indexes { library.removeFromQueue(library.queuedItems[index]) }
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
