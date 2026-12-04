//
//  LibraryView.swift
//  Nova
//
//  Streaming-first Library destination with filter segments (All, Favorites, Recently Added,
//  Continue Watching, By Source) and a focusable grid.
//

import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var nav: NavigationCoordinator
    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var profiles = ViewingProfileStore.shared
    @StateObject private var categoryStore = LibraryCategoryStore.shared
    @State private var filter: LibraryFilter = .recentlyAdded
    @State private var libraryPage: LibrarySourcePage = .library
    @State private var showSMBBrowser = false
    @State private var traktCatalog: [CatalogItem] = []
    @State private var traktLoading = false
    @State private var showCollectionPicker = false
    @State private var typeFilter: LibraryTypeFilter = .all
    @State private var hideWatched = false
    @State private var selectedItem: MediaItem?
    @State private var detailItem: MediaItem?
    // Batch B: sort, hidden view, tag filter, bulk edit.
    @State private var sortOrder: LibrarySortOrder = .recentlyAdded
    @State private var showingHidden = false
    @State private var activeTag: String?
    @State private var bulkEditing = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var showTagPrompt = false
    @State private var confirmClearContinueWatching = false
    @State private var confirmBulkRemove = false
    @State private var pendingRemovalItem: MediaItem?
    @State private var authenticatedSMBShareIDs: Set<UUID> = []
    @State private var checkingSMBAvailability = false
    @ObservedObject private var smbShares = SMBSharesModel.shared
    @State private var historyHeroIndex = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var trackedWatching: [CatalogItem] = []
    @State private var trackedTVWatchlist: [CatalogItem] = []
    @State private var trackedMovieWatchlist: [CatalogItem] = []
    @State private var trackedCollection: [CatalogItem] = []
    #if os(tvOS)
    @State private var selectedGenre: String?
    @State private var cachedGenres: [String: [String]] = [:]
    #endif

    private var columns: [GridItem] { Theme.posterGridColumns }

    @State private var showStats = false

    /// The poster card used in the main library grid, including the bulk-edit overlay
    /// and context menu. Shared by the iOS UICollectionView grid and the tvOS
    /// LazyVGrid so both paths render identically.
    @ViewBuilder
    private func libraryGridCard(_ item: MediaItem) -> some View {
        MediaCard(item: item,
                  seasonGrouped: true,
                  widthOverride: Theme.isCompact ? 148 : nil,
                  heightOverride: Theme.isCompact ? 178 : nil,
                  artworkScope: .library) {
            if bulkEditing {
                toggleSelection(item.id)
            } else if item.isDirectPlay {
                openDirect(item)
            } else {
                detailItem = item
            }
        }
        .overlay(alignment: .topTrailing) {
            if bulkEditing {
                Image(systemName: selectedIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .font(.appFont(24))
                    .foregroundStyle(selectedIDs.contains(item.id) ? Theme.Colors.accent : .white)
                    .padding(8)
                    .shadow(radius: 3)
                    .accessibilityHidden(true)
            }
        }
        .contextMenu {
            if item.hasResumePoint {
                Button(role: .destructive) {
                    withAnimation { library.clearProgress(for: item.id) }
                } label: {
                    Label("Remove from Continue Watching", systemImage: "xmark.circle")
                }
            }
            Button {
                library.toggleFavorite(item)
            } label: {
                Label(item.isFavorite ? "Unfavorite" : "Favorite",
                      systemImage: item.isFavorite ? "star.slash" : "star")
            }
            Button {
                if item.isWatched { library.markUnwatched(item) }
                else { library.markWatched(item) }
            } label: {
                Label(item.isWatched ? "Mark as Unwatched" : "Mark as Watched",
                      systemImage: item.isWatched ? "checkmark.circle.badge.xmark" : "checkmark.circle")
            }
            Button {
                if library.isQueued(item) { library.removeFromQueue(item) } else { library.addToQueue(item) }
            } label: {
                Label(library.isQueued(item) ? "Remove from Up Next" : "Add to Up Next",
                      systemImage: library.isQueued(item) ? "text.badge.minus" : "text.badge.plus")
            }
            Button {
                library.toggleHidden(item)
            } label: {
                Label(item.isHidden ? "Unhide" : "Hide", systemImage: item.isHidden ? "eye" : "eye.slash")
            }
            Button(role: .destructive) {
                pendingRemovalItem = item
            } label: {
                Label("Remove from Library", systemImage: "trash")
            }
        }
    }

    /// Opens a random title from the current view, preferring ones not yet watched.
    private func surpriseMe(from items: [MediaItem]) {
        let unwatched = items.filter { !$0.isWatched }
        guard let pick = (unwatched.isEmpty ? items : unwatched).randomElement() else {
            ToastCenter.shared.show("Nothing in this view to pick from.")
            return
        }
        ToastCenter.shared.show("Tonight: \(pick.seriesTitle ?? pick.title)")
        if pick.isDirectPlay { openDirect(pick) } else { detailItem = pick }
    }

    /// SMB playback URLs are localhost bridge URLs and do not survive an app or
    /// network restart. Reconnect to the saved share/path before every play.
    private func openDirect(_ item: MediaItem) {
        guard item.sourceType == .smb else {
            selectedItem = item
            return
        }
        Task {
            guard let shareID = item.metadata.smbShareID,
                  let path = item.metadata.smbPath,
                  let share = smbShares.shares.first(where: { $0.id == shareID }) else {
                openLibraryPage(.smb)
                showSMBBrowser = true
                ToastCenter.shared.show("Open the saved share to reconnect this network copy.")
                return
            }
            do {
                try await env.smb.connect(to: share)
                let remote = RemoteFileItem(name: URL(fileURLWithPath: path).lastPathComponent,
                                            path: path, isDirectory: false,
                                            size: item.metadata.fileSize, modifiedDate: nil)
                var refreshed = item
                refreshed.playbackURL = try await env.smb.streamURL(for: remote)
                // A projected alternate is for this playback only. Keep the
                // saved primary source unchanged.
                if library.item(id: item.id)?.sourceType == .smb {
                    library.update(refreshed)
                }
                selectedItem = refreshed
                #if !os(macOS)
                NovaQARuntime.shared.record("flow", "My Nova > SMB source refreshed > \(path)")
                #endif
            } catch {
                authenticatedSMBShareIDs.remove(share.id)
                ToastCenter.shared.show("Couldn't reconnect to \(share.displayName): \(error.localizedDescription)")
                #if !os(macOS)
                NovaQARuntime.shared.record("error", "My Nova > SMB reconnect failed > \(error.localizedDescription)")
                #endif
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                #if os(tvOS)
                TVReferenceStyle.canvas.ignoresSafeArea()
                #else
                Theme.Colors.appBackground.ignoresSafeArea()
                if Theme.isCompact {
                    RadialGradient(colors: [
                        Color(red: 0.035, green: 0.16, blue: 0.24).opacity(0.34),
                        Color(red: 0.01, green: 0.035, blue: 0.06).opacity(0.16),
                        .clear
                    ], center: .top, startRadius: 20, endRadius: 620)
                    .ignoresSafeArea()
                }
                #endif

                #if os(tvOS)
                tvLibraryLayout
                #elseif os(macOS)
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    HStack {
                        Spacer()
                        optionsMenu
                    }
                    .padding(.horizontal, Theme.Spacing.edge)
                    libraryPageSwitch.padding(.horizontal, Theme.Spacing.edge)
                    if libraryPage == .library { libraryQuickActions }
                    else { smbManagementControls.padding(.horizontal, Theme.Spacing.edge) }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                            if libraryPage == .library { trackerRails }
                            libraryResultsContent(useReusableGrid: false)
                        }
                        .padding(.bottom, Theme.Spacing.xl)
                    }
                }
                .navigationTitle("Library")
                #else
                GeometryReader { geometry in
                    let topInset = geometry.safeAreaInsets.top
                    Group {
                        if Theme.isCompact { compactMyNovaFeed(topInset: topInset) }
                        else { wideMyNovaLayout(topInset: topInset) }
                    }
                    .ignoresSafeArea(.container, edges: .top)
                }
                .toolbar(.hidden, for: .navigationBar)
                #endif
            }
            .sheet(isPresented: $showStats) {
                NavigationStack { WatchStatsView() }
            }
            .novaFullScreenCover(item: $selectedItem) { item in
                // Present the player as a full-screen cover so no tab bar, sidebar,
                // or mini-bar remains visible during playback on any platform.
                NavigationStack { PlayerView(item: item) }
            }
            // Present the library item detail as a full navigation push on every
            // platform, matching how Home and Discover open detail. On iPad a plain
            // sheet renders as a small centered form-sheet card, so a push is used
            // instead to fill the screen.
            .navigationDestination(item: $detailItem) { item in
                ContentDetailView(item: item.asCatalogItem())
            }
            .navigationDestination(for: CatalogItem.self) { item in
                ContentDetailView(item: item)
            }
            .navigationDestination(isPresented: $showSMBBrowser) { SMBListView() }
        }
        .onChange(of: nav.pendingContentKey) { _, key in
            openPendingContent(key)
        }
        .onAppear {
            openPendingContent(nav.pendingContentKey)
            loadLibraryPrefs()
            if isTraktTab { filter = .recentlyAdded }
            if let first = displayedItems.first {
                ArtworkHeaderCoordinator.shared.select(first, in: .library)
            }
        }
        .task { await loadTrackerRails() }
        .onReceive(NotificationCenter.default.publisher(for: NetworkConditionMonitor.networkRestored)) { _ in
            Task { await refreshSMBAvailability() }
        }
        .onReceive(CloudSync.shared.externalChange) { changedKeys in
            guard changedKeys.contains(where: { $0.hasPrefix(LibraryFolderMirror.prefix) }) else { return }
            Task { await refreshSMBAvailability() }
        }
        .onChange(of: smbShares.shares, initial: true) { _, _ in
            Task { await refreshSMBAvailability() }
        }
        .onChange(of: profiles.activeProfileID) { _, _ in loadLibraryPrefs() }
        .onChange(of: filter) { _, _ in saveLibraryPrefs() }
        .onChange(of: sortOrder) { _, _ in saveLibraryPrefs() }
        .onChange(of: typeFilter) { _, _ in saveLibraryPrefs() }
        .onChange(of: hideWatched) { _, _ in saveLibraryPrefs() }
        .onChange(of: displayedItems) { _, items in
            ImageLoader.shared.prefetch(items.prefix(24).compactMap(\.posterURL), maxPixel: 700)
            if let first = items.first {
                ArtworkHeaderCoordinator.shared.select(first, in: .library)
            }
        }
        .sheet(isPresented: $showCollectionPicker) { CollectionPickerSheet() }
        .alert("Clear Continue Watching?", isPresented: $confirmClearContinueWatching) {
            Button("Clear", role: .destructive) {
                withAnimation { library.clearContinueWatching() }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This removes saved resume points from every visible Continue Watching item.")
        }
        .alert("Remove Selected Items?", isPresented: $confirmBulkRemove) {
            Button("Remove \(selectedIDs.count)", role: .destructive) {
                library.remove(ids: selectedIDs)
                endBulk()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This removes the selected items from your library.")
        }
        .alert("Remove from Library?", isPresented: Binding(
            get: { pendingRemovalItem != nil },
            set: { if !$0 { pendingRemovalItem = nil } }
        )) {
            Button("Remove", role: .destructive) {
                if let item = pendingRemovalItem {
                    withAnimation { library.remove(item) }
                }
                pendingRemovalItem = nil
            }
            Button("Cancel", role: .cancel) {
                pendingRemovalItem = nil
            }
        } message: {
            Text("This item will be removed from your library.")
        }
    }

    #if os(tvOS)
    /// Extend the header artwork into TV overscan without moving the remote's
    /// focusable controls out of the safe area.
    private var tvLibraryLayout: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 42
            let width = max(1, (geometry.size.width - TVReferenceStyle.edge * 2 - spacing * 5) / 6)
            let topInset = geometry.safeAreaInsets.top
            let overscan = min(geometry.safeAreaInsets.leading, geometry.safeAreaInsets.trailing)
            VStack(alignment: .leading, spacing: 16) {
                libraryMarquee(topInset: topInset, height: hasLibraryHeroArt ? 188 : 144) {
                    HStack {
                        TVPageHeading(title: libraryPage.title, systemImage: libraryPage.symbol)
                        Spacer()
                        if libraryPage == .library { tvLibraryOptions }
                        else { smbManagementControls }
                    }
                    .padding(.horizontal, TVReferenceStyle.edge + overscan)
                    .padding(.bottom, 20)
                }
                .frame(width: geometry.size.width + 2 * overscan)
                .padding(.horizontal, -overscan)

                libraryPageSwitch.padding(.horizontal, TVReferenceStyle.edge)
                if libraryPage == .library {
                    tvLibraryFilters.padding(.horizontal, TVReferenceStyle.edge)
                }
                ScrollView(.vertical, showsIndicators: false) {
                    if tvDisplayedItems.isEmpty {
                        tvLibraryEmptyState
                            .frame(maxWidth: .infinity, minHeight: 420)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: spacing), count: 6),
                                  alignment: .leading, spacing: 40) {
                            ForEach(tvDisplayedItems, id: \.tvLibraryDisplayID) { item in
                                tvLibraryPoster(item, width: width)
                            }
                        }
                        .padding(.top, 16)
                        .padding(.bottom, 60)
                    }
                }
                .scrollClipDisabled()
                .padding(.horizontal, TVReferenceStyle.edge)
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .tvRootMenu()
        .toolbar(.hidden, for: .navigationBar)
        .task(id: library.items.map(\.contentKey)) { await loadTVGenres() }
        .onChange(of: detailItem) { _, item in
            if item == nil { Task { await loadTVGenres() } }
        }
        .onChange(of: selectedGenre) { _, genre in
            UserDefaults.standard.set(genre, forKey: libKey("tvGenre"))
        }
        .sheet(isPresented: $showTagPrompt) {
            TextPromptSheet(title: "Add Tag", message: "Tag \(selectedIDs.count) selected items.",
                            placeholder: "Tag name", confirmTitle: "Add") { entered in
                library.addTag(entered, to: selectedIDs)
                endBulk()
            }
        }
    }

    private var tvLibraryFilters: some View {
        HStack(spacing: 20) {
            Menu {
                Button("All Genres") { selectedGenre = nil }
                ForEach(tvAvailableGenres, id: \.self) { genre in
                    Button {
                        selectedGenre = genre
                    } label: {
                        if selectedGenre == genre { Label(genre, systemImage: "checkmark") }
                        else { Text(genre) }
                    }
                }
                if tvAvailableGenres.isEmpty {
                    Text("Open a title's details to make its genres available here.")
                }
            } label: {
                tvFilterLabel(selectedGenre ?? "All Genres")
            }
            .buttonStyle(TVReferenceButtonStyle(selected: selectedGenre != nil))
            .accessibilityLabel("Genre: \(selectedGenre ?? "All Genres")")

            Menu {
                Picker("Type", selection: $typeFilter) {
                    ForEach(LibraryTypeFilter.allCases) { type in
                        Text(type == .all ? "All Types" : type.title).tag(type)
                    }
                }
            } label: {
                tvFilterLabel(typeFilter == .all ? "All Types" : typeFilter.title)
            }
            .buttonStyle(TVReferenceButtonStyle(selected: typeFilter != .all))

            if !usesCollectionOrder {
                Menu {
                    Picker("Sort", selection: $sortOrder) {
                        ForEach(LibrarySortOrder.allCases) { order in
                            Text(order == .recentlyAdded ? "Default" : order.title).tag(order)
                        }
                    }
                } label: {
                    tvFilterLabel(sortOrder == .recentlyAdded ? "Default" : sortOrder.title)
                }
                .buttonStyle(TVReferenceButtonStyle(selected: sortOrder != .recentlyAdded))
            }

            Text("\(tvDisplayedItems.count) \(tvDisplayedItems.count == 1 ? "item" : "items")")
                .font(.appFont(28))
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize()
                .accessibilityLabel("\(tvDisplayedItems.count) library items")
            Spacer(minLength: 0)
            if bulkEditing {
                Text("\(selectedIDs.count) selected")
                    .font(.appFont(24))
                    .foregroundStyle(.white.opacity(0.8))
            } else if filter != .recentlyAdded || hideWatched || showingHidden || activeTag != nil {
                Text(tvViewDescription)
                    .font(.appFont(24))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
        }
    }

    private func tvFilterLabel(_ title: String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.appFont(28, weight: .medium))
            Image(systemName: "chevron.down").font(.appFont(18, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: TVReferenceStyle.controlHeight)
        .fixedSize()
    }

    private var tvViewDescription: String {
        var labels: [String] = []
        if filter != .recentlyAdded { labels.append(filterTitle(filter)) }
        if showingHidden { labels.append("Hidden") }
        if hideWatched { labels.append("Unwatched") }
        if let activeTag { labels.append(activeTag) }
        return labels.joined(separator: " · ")
    }

    private var tvLibraryOptions: some View {
        Menu {
            NavigationLink { watchNightDestination } label: { Label("Watch Night", systemImage: "moon.stars") }
            Button { surpriseMe(from: tvDisplayedItems) } label: { Label("Surprise Me", systemImage: "dice") }
                .disabled(tvDisplayedItems.isEmpty)
            Divider()
            Picker("Library View", selection: $filter) {
                ForEach(activeFilters) { value in
                    Text(value == .recentlyAdded ? "All Library Items" : filterTitle(value)).tag(value)
                }
            }
            Toggle("Hide Watched", isOn: $hideWatched)
            Toggle("Show Hidden Items", isOn: $showingHidden)
            if !library.allTags.isEmpty {
                Menu("Tags") {
                    Button("All Tags") { activeTag = nil }
                    ForEach(library.allTags, id: \.self) { tag in
                        Button(tag) { activeTag = tag }
                    }
                }
            }
            Button("Reset Filters") { resetTVFilters() }
            Divider()
            NavigationLink { CollectionsView() } label: {
                Label("Collections", systemImage: "rectangle.stack")
            }
            NavigationLink { AiringCalendarView() } label: {
                Label("Upcoming Episodes", systemImage: "calendar")
            }
            Button { showStats = true } label: {
                Label("Watch Stats", systemImage: "chart.bar.xaxis")
            }
            Menu("Nova Tracker") {
                NavigationLink("Currently Watching") {
                    tvTrackedTitles("Currently Watching", items: trackedWatching)
                }
                NavigationLink("TV Watchlist") {
                    tvTrackedTitles("TV Watchlist", items: trackedTVWatchlist)
                }
                NavigationLink("Movie Watchlist") {
                    tvTrackedTitles("Movie Watchlist", items: trackedMovieWatchlist)
                }
                NavigationLink("Collection") {
                    tvTrackedTitles("Collection", items: trackedCollection)
                }
            }
            Divider()
            NavigationLink { LibraryCategoryManagerView() } label: {
                Label("Edit Library Categories", systemImage: "rectangle.3.group")
            }
            NavigationLink { LibraryEnrichView() } label: {
                Label("Clean Up Library (AI)", systemImage: "wand.and.stars")
            }
            Divider()
            Button(bulkEditing ? "Done Selecting" : "Select Items") {
                if bulkEditing { endBulk() } else { bulkEditing = true }
            }
            if bulkEditing {
                Button(allVisibleSelected ? "Deselect All" : "Select All") { toggleVisibleSelection() }
                Button("Favorite Selected") { library.setFavorite(true, for: selectedIDs); endBulk() }
                    .disabled(selectedIDs.isEmpty)
                Button("Mark Selected Watched") { library.setWatched(true, for: selectedIDs); endBulk() }
                    .disabled(selectedIDs.isEmpty)
                Button("Mark Selected Unwatched") { library.setWatched(false, for: selectedIDs); endBulk() }
                    .disabled(selectedIDs.isEmpty)
                Button("Add Selected to Up Next") { queueSelection(); endBulk() }
                    .disabled(selectedIDs.isEmpty)
                Button("Tag Selected") { showTagPrompt = true }.disabled(selectedIDs.isEmpty)
                Button(showingHidden ? "Unhide Selected" : "Hide Selected") {
                    library.setHidden(!showingHidden, for: selectedIDs); endBulk()
                }
                .disabled(selectedIDs.isEmpty)
                Button("Remove Selected", role: .destructive) { confirmBulkRemove = true }
                    .disabled(selectedIDs.isEmpty)
            }
            if filter == .continueWatching && !tvDisplayedItems.isEmpty {
                Button("Clear Continue Watching", role: .destructive) { confirmClearContinueWatching = true }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.appFont(25, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: TVReferenceStyle.controlHeight, height: TVReferenceStyle.controlHeight)
        }
        .buttonStyle(TVReferenceButtonStyle(selected: bulkEditing))
        .accessibilityLabel("Library options")
    }

    private func tvLibraryPoster(_ item: MediaItem, width: CGFloat) -> some View {
        VStack(spacing: 16) {
            Button {
                if bulkEditing { toggleSelection(item.id) }
                else if item.isDirectPlay { openDirect(item) }
                else { detailItem = item }
            } label: {
                tvPosterArtwork(url: item.posterURL, width: width)
                    .overlay(alignment: .topTrailing) {
                        if bulkEditing {
                            Image(systemName: selectedIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                .font(.appFont(32, weight: .semibold))
                                .foregroundStyle(.white)
                                .shadow(color: .black, radius: 5)
                                .padding(14)
                        }
                    }
            }
            .buttonStyle(TVLibraryPosterButtonStyle(selected: bulkEditing && selectedIDs.contains(item.id)))
            .accessibilityLabel(item.seriesTitle ?? item.title)
            .accessibilityHint(bulkEditing ? "Select this title" : (item.isDirectPlay ? "Play this title" : "Open title details"))
            .contextMenu {
                Button(item.isFavorite ? "Unfavorite" : "Favorite") { library.toggleFavorite(item) }
                Button(item.isWatched ? "Mark as Unwatched" : "Mark as Watched") {
                    if item.isWatched { library.markUnwatched(item) } else { library.markWatched(item) }
                }
                Button(library.isQueued(item) ? "Remove from Up Next" : "Add to Up Next") {
                    if library.isQueued(item) { library.removeFromQueue(item) } else { library.addToQueue(item) }
                }
                Button(item.isHidden ? "Unhide" : "Hide") { library.toggleHidden(item) }
                if item.hasResumePoint {
                    Button("Remove from Continue Watching", role: .destructive) { library.clearProgress(for: item.id) }
                }
                Button("Remove from Library", role: .destructive) { pendingRemovalItem = item }
            }
            Text(item.seriesTitle ?? item.title)
                .font(.appFont(24, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: width, height: 32)
                .accessibilityHidden(true)
        }
        .frame(width: width)
    }

    private func tvPosterArtwork(url: URL?, width: CGFloat) -> some View {
        CachedAsyncImage(url: url, maxPixel: 800) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            ZStack {
                Theme.Colors.card
                Image(systemName: "film")
                    .font(.appFont(44, weight: .light))
                    .foregroundStyle(.white.opacity(0.2))
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: TVReferenceStyle.cornerRadius, style: .continuous))
    }

    private func tvTrackedTitles(_ title: String, items: [CatalogItem]) -> some View {
        GeometryReader { geometry in
            let width = max(1, (geometry.size.width - TVReferenceStyle.edge * 2 - 42 * 5) / 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    Text(title).font(.appFont(36, weight: .semibold)).foregroundStyle(.white)
                    if items.isEmpty {
                        Text("No titles here yet.").font(.appFont(28)).foregroundStyle(.white.opacity(0.7))
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: 42), count: 6), spacing: 40) {
                        ForEach(items) { item in
                            VStack(spacing: 16) {
                                NavigationLink(value: item) { tvPosterArtwork(url: item.posterURL, width: width) }
                                    .buttonStyle(TVLibraryPosterButtonStyle())
                                    .accessibilityLabel(item.title)
                                Text(item.title).font(.appFont(24, weight: .medium)).foregroundStyle(.white)
                                    .lineLimit(1).frame(width: width, height: 32).accessibilityHidden(true)
                            }
                        }
                    }
                }
                .padding(.horizontal, TVReferenceStyle.edge)
                .padding(.vertical, TVReferenceStyle.top)
            }
            .scrollClipDisabled()
        }
        .background(TVReferenceStyle.canvas.ignoresSafeArea())
    }

    private var tvDisplayedItems: [MediaItem] {
        let items = displayedItems.filter { item in
            guard libraryPage == .library, let selectedGenre else { return true }
            return tvGenres(for: item).contains { $0.caseInsensitiveCompare(selectedGenre) == .orderedSame }
        }
        // Genre filtering preserves the saved sequence for a pinned collection.
        guard !usesCollectionOrder else { return items }
        // A deterministic tie break keeps equal-year/date rows from jumping while
        // artwork and remote metadata arrive.
        return items.sorted { left, right in
            switch sortOrder {
            case .recentlyAdded:
                if left.addedDate != right.addedDate { return left.addedDate > right.addedDate }
            case .title:
                let comparison = (left.seriesTitle ?? left.title).localizedCaseInsensitiveCompare(right.seriesTitle ?? right.title)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            case .year:
                let leftYear = left.metadata.year ?? 0
                let rightYear = right.metadata.year ?? 0
                if leftYear != rightYear { return leftYear > rightYear }
            case .recentlyPlayed:
                let leftDate = left.lastPlayedDate ?? .distantPast
                let rightDate = right.lastPlayedDate ?? .distantPast
                if leftDate != rightDate { return leftDate > rightDate }
            }
            return left.tvLibraryDisplayID < right.tvLibraryDisplayID
        }
    }

    private var tvAvailableGenres: [String] {
        var names: [String: String] = [:]
        for item in displayedItems {
            for genre in tvGenres(for: item) {
                let name = genre.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { names[name.lowercased()] = name }
            }
        }
        return names.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func tvGenres(for item: MediaItem) -> [String] {
        guard let key = item.contentID?.stableKey else { return [] }
        return (cachedGenres[key] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Reuse existing local metadata: genre filtering never fans out remote detail
    /// requests merely because the user opened a large library.
    private func loadTVGenres() async {
        let keys = Set(library.items.compactMap { $0.contentID?.stableKey }.filter { !$0.hasPrefix("unknown:") })
        var index: [String: [String]] = [:]
        for key in keys {
            guard !Task.isCancelled else { return }
            if let cached = await CatalogCaches.metadata.staleValue(for: key), !cached.genres.isEmpty {
                index[key] = cached.genres
            } else if let cached = await OfflineMetadataCache.shared.item(for: key) {
                index[key] = cached.genres
            }
        }
        guard !Task.isCancelled else { return }
        for item in trackedWatching + trackedTVWatchlist + trackedMovieWatchlist + trackedCollection where !item.genres.isEmpty {
            index[item.id] = item.genres
        }
        cachedGenres = index
    }

    private var tvLibraryEmptyState: some View {
        VStack(spacing: 20) {
            if libraryPage == .smb {
                Image(systemName: LibrarySourcePage.smb.symbol).font(.appFont(50, weight: .light))
                Text(emptyTitle).font(.appFont(32, weight: .semibold))
                Text(emptyMessage).font(.appFont(24)).foregroundStyle(.white.opacity(0.7))
                smbBrowseButton.padding(.top, 8)
            } else {
            Image(systemName: "books.vertical").font(.appFont(50, weight: .light))
            Text(tvHasFilters ? "No matching titles" : "Your library is empty")
                .font(.appFont(32, weight: .semibold))
            Text(tvHasFilters ? "Try another filter to see more of your library." : "Add a source or discover a title to get started.")
                .font(.appFont(24)).foregroundStyle(.white.opacity(0.7))
            Button {
                if tvHasFilters { resetTVFilters() } else { nav.selection = .settings }
            } label: {
                Text(tvHasFilters ? "Reset Filters" : "Set Up Sources")
                    .font(.appFont(26, weight: .medium))
                    .padding(.horizontal, 24)
                    .frame(height: TVReferenceStyle.controlHeight)
            }
            .padding(.top, 8)
            .buttonStyle(TVReferenceButtonStyle())
            }
        }
        .foregroundStyle(.white)
    }

    private var tvHasFilters: Bool {
        selectedGenre != nil || typeFilter != .all || filter != .recentlyAdded || showingHidden || hideWatched || activeTag != nil
    }

    private func resetTVFilters() {
        selectedGenre = nil
        typeFilter = .all
        filter = .recentlyAdded
        showingHidden = false
        hideWatched = false
        activeTag = nil
    }
    #endif

    #if os(iOS)
    /// One Netflix-style feed on iPhone. The hero, shortcuts, tracking rails, and
    /// Recently Added grid share this ScrollView, so the grid never behaves like a
    /// second independently scrolling page.
    private func compactMyNovaFeed(topInset: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.md) {
                cleanHeader(topInset: topInset)
                libraryPageSwitch.padding(.horizontal, Theme.Spacing.edge)
                if libraryPage == .library {
                    libraryQuickActions
                    trackerRails
                }
                libraryResultsContent(useReusableGrid: false)
                    .simultaneousGesture(libraryPageSwipe)
            }
            .padding(.bottom, Theme.Spacing.xl)
        }
    }

    private func wideMyNovaLayout(topInset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            cleanHeader(topInset: topInset)
            libraryPageSwitch.padding(.horizontal, Theme.Spacing.edge)
            if libraryPage == .library {
                libraryQuickActions
                trackerRails
            }
            libraryResultsContent(useReusableGrid: true)
                .simultaneousGesture(libraryPageSwipe)
        }
    }

    private var libraryPageSwipe: some Gesture {
        DragGesture(minimumDistance: 28).onEnded { value in
            let x = value.translation.width
            let y = value.translation.height
            guard abs(x) > 64, abs(x) > abs(y) * 1.6 else { return }
            openLibraryPage(x < 0 ? .smb : .library)
        }
    }
    #endif

    private func openLibraryPage(_ page: LibrarySourcePage) {
        guard page != libraryPage else { return }
        endBulk()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            libraryPage = page
        }
        if page == .smb { Task { await refreshSMBAvailability() } }
    }

    private var libraryPageSwitch: some View {
        HStack(spacing: 8) {
            librarySourceButton(.library)
            librarySourceButton(.smb)
            Spacer(minLength: 0)
        }
        #if os(tvOS)
        .focusSection()
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Library sources")
    }

    private func librarySourceButton(_ page: LibrarySourcePage) -> some View {
        let selected = libraryPage == page
        let title = Label(page.title, systemImage: page.symbol)
        return Button { openLibraryPage(page) } label: {
            #if os(tvOS)
            title
            #else
            title
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .padding(.horizontal, 14)
                .background {
                    if selected { Capsule().fill(Theme.Colors.controlGlass) }
                }
            #endif
        }
        #if os(tvOS)
        .buttonStyle(TVReferenceButtonStyle(selected: selected, horizontalPadding: 18))
        #else
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Theme.Colors.textPrimary : Theme.Colors.textSecondary)
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("nova.library.page." + page.rawValue)
    }

    private var smbManagementControls: some View {
        HStack(spacing: Theme.Spacing.sm) {
            smbBrowseButton
            NavigationLink { LibraryFoldersView() } label: {
                Label("Scan Folders", systemImage: "folder.badge.plus")
                    #if !os(tvOS)
                    .font(.appFont(15, weight: .semibold))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 12)
                    .background(Theme.Colors.controlGlass, in: Capsule())
                    #endif
            }
            #if os(tvOS)
            .buttonStyle(TVReferenceButtonStyle(horizontalPadding: 18))
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityIdentifier("nova.library.smb.folders")
        }
    }

    private var smbBrowseButton: some View {
        Button { showSMBBrowser = true } label: {
            Label("SMB Shares", systemImage: "folder")
                #if !os(tvOS)
                .font(.appFont(15, weight: .semibold))
                .frame(minHeight: 44)
                .padding(.horizontal, 12)
                .background(Theme.Colors.controlGlass, in: Capsule())
                #endif
        }
        #if os(tvOS)
        .buttonStyle(TVReferenceButtonStyle(horizontalPadding: 18))
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier("nova.library.smb.shares")
    }

    @ViewBuilder
    private func libraryResultsContent(useReusableGrid: Bool) -> some View {
        if !displayedItems.isEmpty && libraryPage == .library { librarySectionHeader }
        if isTraktTab {
            traktGrid
        } else if displayedItems.isEmpty {
            EmptyStateView(systemImage: emptyIcon, title: emptyTitle, message: emptyMessage,
                           actionTitle: emptyActionTitle, actionSystemImage: emptyActionSystemImage,
                           action: emptyAction)
        } else if useReusableGrid {
            #if os(iOS)
            PosterCollectionGrid(items: displayedItems,
                                 minItemWidth: Theme.CardSize.posterWidth * 0.90,
                                 spacing: Theme.Spacing.lg,
                                 sectionInsets: EdgeInsets(top: Theme.Spacing.md, leading: Theme.Spacing.edge,
                                                           bottom: Theme.Spacing.md, trailing: Theme.Spacing.edge),
                                 reloadToken: AnyHashable("\(bulkEditing)|\(selectedIDs.hashValue)"),
                                 prefetchURL: { $0.posterURL }) { item in
                libraryGridContent(item)
            }
            #else
            swiftUIGrid
            #endif
        } else {
            swiftUIGrid
        }
    }

    private var swiftUIGrid: some View {
        LazyVGrid(columns: columns, spacing: Theme.Spacing.lg) {
            ForEach(displayedItems) { item in libraryGridCard(item) }
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.vertical, Theme.Spacing.xs)
    }

    private func libraryThumbnailURL(_ item: MediaItem) -> URL? { item.posterURL }
    private func libraryGridContent(_ item: MediaItem) -> some View {
        libraryGridCard(item).environmentObject(library)
    }

    @ViewBuilder
    private var trackerRails: some View {
        if !trackedWatching.isEmpty || !trackedTVWatchlist.isEmpty || !trackedMovieWatchlist.isEmpty || !trackedCollection.isEmpty {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                trackerRail("Currently Watching", items: trackedWatching)
                trackerRail("TV Watchlist", items: trackedTVWatchlist)
                trackerRail("Movie Watchlist", items: trackedMovieWatchlist)
                trackerRail("Collection", items: trackedCollection)
            }
            .padding(.vertical, Theme.Spacing.xs)
        }
    }

    @ViewBuilder
    private func trackerRail(_ title: String, items: [CatalogItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                Text(title)
                    .font(Theme.Font.sectionTitle())
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .padding(.horizontal, Theme.Spacing.edge)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: Theme.Spacing.md) {
                        ForEach(items) { item in
                            NavigationLink(value: item) {
                                VStack(alignment: .leading, spacing: 6) {
                                    CachedAsyncImage(url: item.posterURL, maxPixel: 600) { image in
                                        image.resizable().aspectRatio(contentMode: .fill)
                                    } placeholder: { Theme.Colors.card }
                                    .frame(width: Theme.isCompact ? 116 : 150, height: Theme.isCompact ? 174 : 225)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    Text(item.title).font(.appFont(13, weight: .medium))
                                        .foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                                }
                                .frame(width: Theme.isCompact ? 116 : 150, alignment: .leading)
                            }
                            .buttonStyle(NovaListRowStyle())
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.edge)
                }
            }
        }
    }

    private func loadTrackerRails() async {
        async let watching = env.novaTracker.statusItems("watching")
        async let watchlist = env.trackers.watchlist()
        async let collection = env.novaTracker.libraryItems("collected")
        let loaded = await (watching, watchlist, collection)
        async let enrichedWatching = env.tmdb.enrichArtwork(loaded.0)
        async let enrichedWatchlist = env.tmdb.enrichArtwork(loaded.1)
        async let enrichedCollection = env.tmdb.enrichArtwork(loaded.2)
        let enriched = await (enrichedWatching, enrichedWatchlist, enrichedCollection)
        trackedWatching = enriched.0
        trackedTVWatchlist = enriched.1.filter { $0.contentID.type == .series }
        trackedMovieWatchlist = enriched.1.filter { $0.contentID.type == .movie }
        trackedCollection = enriched.2
        #if os(tvOS)
        for item in enriched.0 + enriched.1 + enriched.2 where !item.genres.isEmpty {
            cachedGenres[item.id] = item.genres
        }
        #endif
    }

    /// Opens the library item matching a deep-link content key, then clears the
    /// pending key so it doesn't re-fire.
    private func openPendingContent(_ key: String?) {
        guard let key, !key.isEmpty else { return }
        if let match = library.items.first(where: { $0.contentKey == key || $0.contentID?.stableKey == key }) {
            detailItem = match
        }
        nav.pendingContentKey = nil
    }

    // MARK: - Headers (clean vs classic)

    /// The original header: title, inline sort/edit/collections icons, tag row, bulk
    /// bar, and the stacked filter chips.
    @ViewBuilder
    private var classicHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Library")
                .font(Theme.Font.screenTitle())
                .screenTitleStyle()
                .foregroundStyle(Theme.Colors.textPrimary)
            Spacer()
            if !usesCollectionOrder {
                Menu {
                    Picker("Sort", selection: $sortOrder) {
                        ForEach(LibrarySortOrder.allCases) { Label($0.title, systemImage: $0.systemImage).tag($0) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down.circle")
                        .font(.appFont(20))
                        .foregroundStyle(Theme.Colors.accent)
                        .accessibilityLabel("Sort Library")
                }
            }
            Button {
                bulkEditing.toggle()
                if !bulkEditing { selectedIDs.removeAll() }
            } label: {
                Image(systemName: bulkEditing ? "checkmark.circle.fill" : "checklist")
                    .font(.appFont(20))
                    .foregroundStyle(Theme.Colors.accent)
            }
            NavigationLink { watchNightDestination } label: { Label("Watch Night", systemImage: "moon.stars") }.novaRowStyle()
            Button { showCollectionPicker = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                    Text("Collections")
                }
                .font(.appFont(18, weight: .semibold))
                .foregroundStyle(Theme.Colors.accent)
            }
            .novaRowStyle()
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.top, Theme.Spacing.lg)

        if !library.allTags.isEmpty {
            tagFilterRow
        }
        if bulkEditing {
            bulkBar
        }

        HStack {
            filterBar
            Spacer()
            if filter == .continueWatching && !displayedItems.isEmpty {
                Button {
                    confirmClearContinueWatching = true
                } label: {
                    Text("Clear All")
                        .font(.appFont(17, weight: .semibold))
                        .foregroundStyle(Theme.Colors.accent)
                }
                .novaRowStyle()
                .padding(.trailing, Theme.Spacing.edge)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var libraryHeroItems: [MediaItem] {
        library.viewingHistoryHeroItems.filter {
            ($0.backdropURL != nil || $0.posterURL != nil)
                && LibrarySourcePartition.copy($0, for: libraryPage, reachableShares: authenticatedSMBShareIDs) != nil
        }
    }

    private var hasLibraryHeroArt: Bool { !libraryHeroItems.isEmpty }

    private var reducesLibraryArtworkMotion: Bool {
        HomeArtworkMotionPolicy.reduced(system: reduceMotion, preferences: profiles.preferences)
    }

    #if os(iOS)
    /// The Library controls stay below the menu's safe zone while the art
    /// continues to the edge of the screen, like Home.
    @ViewBuilder
    private func cleanHeader(topInset: CGFloat) -> some View {
        let height: CGFloat = hasLibraryHeroArt
            ? (Theme.isCompact ? 170 : 205)
            : (Theme.isCompact ? 112 : 128)
        libraryMarquee(topInset: topInset, height: height) {
            CenteredScreenToolbar {
                Color.clear.frame(width: 0, height: 0)
                Text(libraryPage.title)
                    .font(.appFont(Theme.isCompact ? 30 : 44, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                Group {
                    if libraryPage == .library { optionsMenu }
                    else {
                        Menu {
                            Button { showSMBBrowser = true } label: {
                                Label("SMB Shares", systemImage: "folder")
                            }
                            NavigationLink { LibraryFoldersView() } label: {
                                Label("Scan Folders", systemImage: "folder.badge.plus")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: 44, height: 44)
                                .background(Theme.Colors.controlGlass, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("SMB options")
                        .accessibilityIdentifier("nova.library.smb.options")
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.edge)
            .padding(.bottom, 14)
        }
        .simultaneousGesture(libraryPageSwipe)

        if libraryPage == .library && !library.allTags.isEmpty { tagFilterRow }
        if bulkEditing { bulkBar }
    }
    #endif

    #if os(iOS) || os(tvOS)
    private func libraryMarquee<Controls: View>(topInset: CGFloat, height: CGFloat,
                                                 @ViewBuilder controls: () -> Controls) -> some View {
        let heroes = libraryHeroItems
        let hero = heroes.isEmpty ? nil : heroes[min(historyHeroIndex, heroes.count - 1)]
        let artwork = hero?.backdropURL ?? hero?.posterURL
        let shouldRotate = !reducesLibraryArtworkMotion && nav.selection == .library
            && path.isEmpty && detailItem == nil && selectedItem == nil && scenePhase == .active
        return ZStack(alignment: .bottom) {
            GeometryReader { geometry in
                CachedAsyncImage(url: artwork, maxPixel: 1920) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    LinearGradient(colors: [Theme.Colors.backgroundElevated, Theme.Colors.background],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .id(artwork)
                .transition(.opacity)
            }
            .accessibilityHidden(true)

            LinearGradient(stops: [
                .init(color: .black.opacity(0.70), location: 0),
                .init(color: .black.opacity(0.20), location: 0.22),
                .init(color: .clear, location: 0.43),
                .init(color: .black.opacity(0.24), location: 0.60),
                .init(color: Theme.Colors.background.opacity(0.96), location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            controls()
        }
        .frame(height: height + topInset)
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: PlatformCapabilities.platform == .appleTV ? 32 : 26))
        .animation(reducesLibraryArtworkMotion ? nil : Theme.Motion.crossfade, value: artwork)
        .onChange(of: heroes.map(\.contentKey)) { _, _ in historyHeroIndex = 0 }
        .task(id: shouldRotate ? heroes.map(\.contentKey) : []) {
            guard shouldRotate, heroes.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled else { return }
                historyHeroIndex = (historyHeroIndex + 1) % heroes.count
            }
        }
        .accessibilityIdentifier("nova.library.marquee")
    }
    #endif

    private var watchNightDestination: some View {
        WatchNightView { item in
            if item.isDirectPlay { openDirect(item) } else { detailItem = item }
        }
    }

    /// The consolidated options menu behind the sliders icon in the clean header.
    private var optionsMenu: some View {
        Menu {
            NavigationLink { watchNightDestination } label: { Label("Watch Night", systemImage: "moon.stars") }
            Button { surpriseMe(from: displayedItems) } label: { Label("Surprise Me", systemImage: "dice") }
                .disabled(displayedItems.isEmpty)
            Divider()
            Button {
                showStats = true
            } label: {
                Label("Your Watch Stats", systemImage: "chart.bar.xaxis")
            }
            Divider()
            Picker("View", selection: $filter) {
                ForEach(activeFilters) { f in
                    Label(filterTitle(f), systemImage: filterIcon(f)).tag(f)
                }
            }
            Picker("Media Type", selection: $typeFilter) {
                ForEach(LibraryTypeFilter.allCases) { target in
                    Text(target.title).tag(target)
                }
            }
            if !usesCollectionOrder {
                Picker("Sort", selection: $sortOrder) {
                    ForEach(LibrarySortOrder.allCases) { Label($0.title, systemImage: $0.systemImage).tag($0) }
                }
            }
            Toggle(isOn: $hideWatched) {
                Label("Hide Watched", systemImage: "checkmark.circle.badge.xmark")
            }
            NavigationLink { MediaServersView() } label: {
                Label("Media Servers", systemImage: "play.tv")
            }
            NavigationLink { LibraryEnrichView() } label: {
                Label("Clean Up Library (AI)", systemImage: "wand.and.stars")
            }
            NavigationLink { LibraryCategoryManagerView() } label: {
                Label("Edit Library Categories", systemImage: "rectangle.3.group")
            }
            Divider()
            Button {
                bulkEditing.toggle()
                if !bulkEditing { selectedIDs.removeAll() }
            } label: {
                Label(bulkEditing ? "Done Editing" : "Select Items",
                      systemImage: bulkEditing ? "checkmark.circle.fill" : "checklist")
            }
            if bulkEditing && !selectedIDs.isEmpty {
                Button {
                    library.setWatched(false, for: selectedIDs); endBulk()
                } label: {
                    Label("Mark Selected Unwatched", systemImage: "circle")
                }
            }
            Button {
                showCollectionPicker = true
            } label: {
                Label("Collections", systemImage: "rectangle.stack")
            }
            if filter == .continueWatching && !displayedItems.isEmpty {
                Button(role: .destructive) {
                    confirmClearContinueWatching = true
                } label: {
                    Label("Clear Continue Watching", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.appFont(16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Theme.Colors.backgroundElevated, in: Circle())
                .overlay(Circle().strokeBorder(Theme.Colors.separator, lineWidth: 0.75))
        }
        .novaIconStyle()
        .accessibilityLabel("Library options")
    }

    private var libraryStatusRow: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Label(librarySummaryText, systemImage: "line.3.horizontal.decrease.circle")
                .font(.appFont(14, weight: .medium))
                .foregroundStyle(Theme.Colors.textSecondary)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
            if activeTag != nil || hideWatched || showingHidden || typeFilter != .all {
                Button("Reset Filters") {
                    activeTag = nil
                    hideWatched = false
                    showingHidden = false
                    typeFilter = .all
                }
                .font(.appFont(14, weight: .semibold))
                .foregroundStyle(Theme.Colors.accent)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.top, Theme.Spacing.xs)
        .accessibilityElement(children: .combine)
    }

    /// Keeps secondary destinations discoverable without stacking several full-width
    /// rows above the library. The horizontal layout remains calm on iPhone and grows
    /// naturally on iPad/tvOS.
    @ViewBuilder
    private var libraryQuickActions: some View {
        if Theme.isCompact {
            HStack(spacing: Theme.Spacing.sm) {
                NavigationLink { CollectionsView() } label: {
                    libraryQuickAction(title: "Collections",
                                       detail: "\(library.collections.count)",
                                       systemImage: "rectangle.stack")
                }
                NavigationLink { AiringCalendarView() } label: {
                    libraryQuickAction(title: "Upcoming",
                                       detail: "Episodes",
                                       systemImage: "calendar")
                }
                #if os(iOS)
                NavigationLink { OfflineDownloadsView() } label: {
                    libraryQuickAction(title: "Downloads",
                                       detail: "\(env.downloads.downloads.count)",
                                       systemImage: "arrow.down.circle")
                }
                #endif
            }
            .padding(.horizontal, Theme.Spacing.edge)
            .padding(.top, 2)
            .padding(.bottom, 4)
            .buttonStyle(LibraryQuickActionButtonStyle())
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    NavigationLink { CollectionsView() } label: {
                        libraryQuickAction(title: "Collections", detail: "\(library.collections.count)", systemImage: "rectangle.stack")
                    }
                    NavigationLink { AiringCalendarView() } label: {
                        libraryQuickAction(title: "Upcoming", detail: "Episodes", systemImage: "calendar")
                    }
                    #if os(iOS)
                    NavigationLink { OfflineDownloadsView() } label: {
                        libraryQuickAction(title: "Downloads", detail: "\(env.downloads.downloads.count)", systemImage: "arrow.down.circle")
                    }
                    #endif
                    Button { showStats = true } label: {
                        libraryQuickAction(title: "Watch Stats", detail: "Progress", systemImage: "chart.bar.xaxis")
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
                .padding(.vertical, 2)
            }
            .buttonStyle(LibraryQuickActionButtonStyle())
        }
    }

    private func libraryQuickAction(title: String, detail: String, systemImage: String) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: systemImage)
                .font(.appFont(15, weight: .semibold))
                .foregroundStyle(Theme.Colors.accent)
                .frame(width: 30, height: 30)
                .background(Theme.Colors.accent.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.appFont(Theme.isCompact ? 12 : 14, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Text(detail)
                    .font(.appFont(Theme.isCompact ? 11 : 12))
                    .foregroundStyle(Theme.Colors.textTertiary)
            }
        }
        .frame(minWidth: Theme.isCompact ? 0 : 132,
               maxWidth: Theme.isCompact ? .infinity : nil,
               minHeight: Theme.isCompact ? 42 : Theme.minTouchTarget,
               alignment: .leading)
        .padding(.horizontal, Theme.isCompact ? 7 : Theme.Spacing.sm)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
    }

    private var librarySectionHeader: some View {
        HStack {
            Text(filterTitle(filter))
                .font(.appFont(19, weight: .semibold))
                .foregroundStyle(Theme.Colors.textPrimary)
            Spacer()
            if !Theme.isCompact {
                Text("\(displayedItems.count) items")
                    .font(.appFont(13, weight: .medium))
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .padding(.horizontal, Theme.isCompact ? 20 : Theme.Spacing.edge)
        .padding(.top, Theme.isCompact ? 8 : 6)
    }

    private var librarySummaryText: String {
        let count = displayedItems.count
        let itemWord = count == 1 ? "item" : "items"
        if checkingSMBAvailability && libraryPage == .smb {
            return "Checking connected SMB folders…"
        }
        if isTraktTab {
            return traktLoading ? "Loading \(filterTitle(filter))" : "\(traktCatalog.count) Trakt \(traktCatalog.count == 1 ? "item" : "items")"
        }
        if let activeTag {
            return "\(count) \(itemWord) tagged \(activeTag)"
        }
        if showingHidden {
            return "\(count) hidden \(itemWord)"
        }
        if hideWatched {
            return "\(count) unwatched \(itemWord)"
        }
        return "\(count) \(itemWord)"
    }

    private func filterIcon(_ f: LibraryFilter) -> String {
        switch f {
        case .recentlyAdded:    return "clock"
        case .favorites:        return "star"
        case .continueWatching: return "play.circle"
        case .mediaServers:     return "play.tv"
        case .traktWatchlist:   return "text.badge.star"
        case .traktTrending:    return "flame"
        case .collection:       return "rectangle.stack"
        }
    }

    // MARK: - Filter bar

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    ForEach(activeFilters) { f in
                        FocusableButton(title: f.title, prominent: f == filter) {
                            filter = f
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
            }
            // Movie / show type filter, applied on top of the active filter.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    ForEach(LibraryTypeFilter.allCases) { t in
                        FocusableButton(title: t.title, systemImage: t.systemImage,
                                        prominent: t == typeFilter) {
                            typeFilter = t
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
            }
        }
        .padding(.vertical, Theme.Spacing.sm)
    }

    // MARK: - Data

    private var activeFilters: [LibraryFilter] {
        var f = categoryStore.visibleFilters
        if !env.mediaServers.connections.isEmpty { f.append(.mediaServers) }
        for idString in settings.pinnedCollections {
            if let id = UUID(uuidString: idString),
               library.collections.contains(where: { $0.id == id }) {
                f.append(.collection(id))
            }
        }
        return f
    }

    private func filterTitle(_ f: LibraryFilter) -> String {
        if case .collection(let id) = f,
           let c = library.collections.first(where: { $0.id == id }) { return c.name }
        return categoryStore.title(for: f)
    }

    private var isTraktTab: Bool { libraryPage == .library && (filter == .traktWatchlist || filter == .traktTrending) }

    // MARK: - Per-profile filter persistence
    /// Library sort/filter/type/hide-watched are remembered independently for each
    /// viewing profile, so switching profiles restores that profile's view.
    private func libKey(_ field: String) -> String {
        "library.\(profiles.activeProfileID.uuidString).\(field)"
    }

    private func loadLibraryPrefs() {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: libKey("sort")), let s = LibrarySortOrder(rawValue: raw) { sortOrder = s }
        if let fi = d.object(forKey: libKey("filter")) as? Int, LibraryFilter.allCases.indices.contains(fi) {
            filter = LibraryFilter.allCases[fi]
        }
        if let ti = d.object(forKey: libKey("type")) as? Int, LibraryTypeFilter.allCases.indices.contains(ti) {
            typeFilter = LibraryTypeFilter.allCases[ti]
        }
        hideWatched = d.bool(forKey: libKey("hideWatched"))
        #if os(tvOS)
        selectedGenre = d.string(forKey: libKey("tvGenre"))
        #endif
    }

    private func saveLibraryPrefs() {
        let d = UserDefaults.standard
        d.set(sortOrder.rawValue, forKey: libKey("sort"))
        if let fi = LibraryFilter.allCases.firstIndex(of: filter) { d.set(fi, forKey: libKey("filter")) }
        if let ti = LibraryTypeFilter.allCases.firstIndex(of: typeFilter) { d.set(ti, forKey: libKey("type")) }
        d.set(hideWatched, forKey: libKey("hideWatched"))
    }

    private func loadTraktIfNeeded() async {
        guard isTraktTab else { return }
        traktLoading = true
        defer { traktLoading = false }
        let raw: [CatalogItem]
        if filter == .traktWatchlist {
            raw = await env.trackers.watchlist()
        } else {
            raw = await env.trackers.trendingShows()
        }
        traktCatalog = await env.tmdb.enrichArtwork(raw)
    }

    @ViewBuilder private var traktGrid: some View {
        if traktLoading && traktCatalog.isEmpty {
            SkeletonGrid(columns: columns)
        } else if traktCatalog.isEmpty {
            EmptyStateView(systemImage: "text.badge.star",
                           title: "Nothing here yet",
                           message: "Connect Trakt in Settings and add titles to see them here.")
        } else {
            LazyVGrid(columns: columns, spacing: Theme.Spacing.lg) {
                ForEach(traktCatalog) { item in
                    NavigationLink(value: item) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            CachedAsyncImage(url: item.posterURL, maxPixel: 700) { image in
                                image.resizable().aspectRatio(contentMode: .fill)
                            } placeholder: {
                                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                                    .fill(Theme.Colors.card)
                            }
                            .aspectRatio(2.0 / 3.0, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                            Text(item.title)
                                .font(.appFont(15, weight: .medium))
                                .foregroundStyle(Theme.Colors.textPrimary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(NovaListRowStyle())
                }
            }
            .padding(.horizontal, Theme.Spacing.edge)
            .padding(.vertical, Theme.Spacing.md)
        }
    }

    private var usesCollectionOrder: Bool {
        if libraryPage == .library, case .collection = filter { return true }
        return false
    }

    private var displayedItems: [MediaItem] {
        let partition = { (items: [MediaItem]) in
            items.compactMap { LibrarySourcePartition.copy($0, for: libraryPage, reachableShares: authenticatedSMBShareIDs) }
        }
        if libraryPage == .smb {
            let visible = partition(library.items).filter { !$0.isHidden }
            return sortItems(LibrarySourcePartition.uniqueMovies(in: library.collapseToShow(visible)))
        }

        var input: [MediaItem]
        switch filter {
        case .recentlyAdded:      input = library.items
        case .favorites:          input = library.items.filter(\.isFavorite)
        case .continueWatching:   input = library.items.filter(\.hasResumePoint)
        case .mediaServers:       input = library.items
        case .traktWatchlist, .traktTrending:
            input = []   // Trakt tabs render their own catalog grid
        case .collection(let id):
            if let c = library.collections.first(where: { $0.id == id }) {
                input = library.items(in: c)
            } else { input = [] }
        }
        var base = partition(input)
        if filter == .mediaServers { base = base.filter { $0.metadata.mediaServerID != nil } }
        var result: [MediaItem]
        switch typeFilter {
        case .all:    result = base
        #if os(tvOS)
        case .shows:  result = base.filter(\.isSeries)
        case .movies: result = base.filter { !$0.isSeries && $0.sourceType != .liveTV }
        #else
        case .shows:  result = base.filter { $0.episode != nil || $0.seriesTitle != nil }
        case .movies: result = base.filter { $0.episode == nil && $0.seriesTitle == nil }
        #endif
        }
        // Hide hidden/archived items unless the user is viewing them.
        result = result.filter { showingHidden ? $0.isHidden : !$0.isHidden }
        // Optionally hide fully-watched titles.
        if hideWatched {
            result = result.filter { !$0.isWatched }
        }
        // Tag filter, when one is selected.
        if let tag = activeTag {
            result = result.filter { $0.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }
        }
        // Collections, favorites, source filters, and the main library all use the
        // same one-card-per-series rule. The chosen card is the latest watched
        // episode, never a separate card for every episode.
        let collapsed = library.collapseToShow(result)
        return sortItems(usesCollectionOrder ? collapsed : LibrarySourcePartition.uniqueMovies(in: collapsed))
    }

    /// Revalidates each configured SMB source using the same authenticated connect
    /// path as playback. When library folders are configured, at least one folder on
    /// the share must also be listable before its items become visible.
    private func refreshSMBAvailability() async {
        guard !checkingSMBAvailability else { return }
        checkingSMBAvailability = true
        let shares = smbShares.shares
        let folders = env.libraryFolders.folders
        defer {
            checkingSMBAvailability = false
            if shares != smbShares.shares || folders != env.libraryFolders.folders {
                Task { await refreshSMBAvailability() }
            }
        }
        var verified: Set<UUID> = []

        for share in shares {
            guard !Task.isCancelled else { return }
            do {
                try await env.smb.connect(to: share)
                let configuredFolders = folders.filter { $0.shareID == share.id }
                if configuredFolders.isEmpty {
                    verified.insert(share.id)
                } else {
                    var foundReachableFolder = false
                    for folder in configuredFolders where !foundReachableFolder {
                        let path = folder.path.isEmpty ? "/" : folder.path
                        if (try? await env.smb.listDirectory(path)) != nil {
                            foundReachableFolder = true
                        }
                    }
                    if foundReachableFolder { verified.insert(share.id) }
                }
            } catch {
                NovaLog.network.notice("Hiding unavailable SMB share \(share.displayName, privacy: .public) from My Nova")
            }
        }

        guard shares == smbShares.shares, folders == env.libraryFolders.folders else { return }
        authenticatedSMBShareIDs = verified
    }

    /// Keeps a pinned collection in its saved order. Other sections use the active
    /// sort and a stable content-key tie break while artwork and metadata load.
    private func sortItems(_ items: [MediaItem]) -> [MediaItem] {
        guard !usesCollectionOrder else { return items }
        return items.sorted { left, right in
            switch sortOrder {
            case .recentlyAdded:
                if left.addedDate != right.addedDate { return left.addedDate > right.addedDate }
            case .title:
                let comparison = (left.seriesTitle ?? left.title).localizedCaseInsensitiveCompare(right.seriesTitle ?? right.title)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            case .year:
                let leftYear = left.metadata.year ?? 0, rightYear = right.metadata.year ?? 0
                if leftYear != rightYear { return leftYear > rightYear }
            case .recentlyPlayed:
                let leftDate = left.lastPlayedDate ?? .distantPast, rightDate = right.lastPlayedDate ?? .distantPast
                if leftDate != rightDate { return leftDate > rightDate }
            }
            return left.contentKey < right.contentKey
        }
    }

    // MARK: - Batch B views

    private var tagFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.sm) {
                tagChip(title: "All", active: activeTag == nil) { activeTag = nil }
                ForEach(library.allTags, id: \.self) { tag in
                    tagChip(title: tag, active: activeTag?.caseInsensitiveCompare(tag) == .orderedSame) {
                        activeTag = (activeTag?.caseInsensitiveCompare(tag) == .orderedSame) ? nil : tag
                    }
                }
                // Toggle showing hidden/archived items.
                tagChip(title: showingHidden ? "Hidden Items" : "Show Hidden",
                        active: showingHidden,
                        systemImage: "eye.slash") { showingHidden.toggle() }
            }
            .padding(.horizontal, Theme.Spacing.edge)
        }
    }

    private func tagChip(title: String, active: Bool, systemImage: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
                if active { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .font(.appFont(15, weight: .medium))
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
            .contentShape(Capsule())
        }
        .buttonStyle(NovaChipButtonStyle(selected: active, providesSurface: true))
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }

    private var bulkBar: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text("\(selectedIDs.count) selected")
                .font(.appFont(15, weight: .semibold))
                .foregroundStyle(Theme.Colors.textSecondary)
            Spacer()
            Button(allVisibleSelected ? "Deselect" : "Select All") {
                toggleVisibleSelection()
            }
            .font(.appFont(12, weight: .semibold))
            .foregroundStyle(Theme.Colors.accent)
            .buttonStyle(.plain)
            .disabled(displayedItems.isEmpty)
            bulkAction("star", "Favorite") { library.setFavorite(true, for: selectedIDs); endBulk() }
            bulkAction("checkmark.circle", "Watched") { library.setWatched(true, for: selectedIDs); endBulk() }
            bulkAction("text.badge.plus", "Up Next") { queueSelection(); endBulk() }
            bulkAction("tag", "Tag") { showTagPrompt = true }
            bulkAction("eye.slash", "Hide") { library.setHidden(!showingHidden, for: selectedIDs); endBulk() }
            bulkAction("trash", "Remove", destructive: true) { confirmBulkRemove = true }
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .padding(.vertical, Theme.Spacing.sm)
        .sheet(isPresented: $showTagPrompt) {
            TextPromptSheet(title: "Add Tag",
                             message: "Tag \(selectedIDs.count) selected items.",
                             placeholder: "Tag name",
                             confirmTitle: "Add") { entered in
                library.addTag(entered, to: selectedIDs)
                endBulk()
            }
        }
        .background(.thinMaterial)
    }

    private func bulkAction(_ icon: String, _ label: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                Text(label).font(.appFont(11))
            }
            .foregroundStyle(destructive ? Theme.Colors.error : Theme.Colors.accent)
            .padding(.horizontal, Theme.Spacing.sm)
            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(selectedIDs.isEmpty)
        .opacity(selectedIDs.isEmpty ? 0.4 : 1)
        .accessibilityLabel(label)
    }

    private func endBulk() {
        selectedIDs.removeAll()
        bulkEditing = false
    }

    /// Queues the selection in the order it appears on screen.
    private func queueSelection() {
        #if os(tvOS)
        let ordered = tvDisplayedItems.map(\.id).filter { selectedIDs.contains($0) }
        #else
        let ordered = displayedItems.map(\.id).filter { selectedIDs.contains($0) }
        #endif
        library.addToQueue(ids: ordered)
        ToastCenter.shared.show("Added \(ordered.count) to Up Next")
    }

    private func toggleSelection(_ id: UUID) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    private var visibleIDs: Set<UUID> {
        #if os(tvOS)
        Set(tvDisplayedItems.map(\.id))
        #else
        Set(displayedItems.map(\.id))
        #endif
    }

    private var allVisibleSelected: Bool {
        !visibleIDs.isEmpty && visibleIDs.isSubset(of: selectedIDs)
    }

    private func toggleVisibleSelection() {
        if allVisibleSelected {
            selectedIDs.subtract(visibleIDs)
        } else {
            selectedIDs.formUnion(visibleIDs)
        }
    }

    private var emptyMessage: String {
        if libraryPage == .smb {
            if checkingSMBAvailability { return "Nova is checking your saved network shares." }
            return "Connect to a share or open SMB Shares to browse your network folders."
        }
        if showingHidden { return "Hidden titles appear here after you hide them from the main library." }
        if activeTag != nil { return "No titles match this tag with the current filters." }
        if hideWatched { return "Everything in this view is already watched, or nothing matches the current filters." }
        switch filter {
        case .favorites:        return "Tap the star on any title to keep it close."
        case .continueWatching: return "Start watching something and it'll show up here."
        default:                return "Add a source or discover something to get started."
        }
    }

    private var emptyTitle: String {
        if libraryPage == .smb {
            return checkingSMBAvailability ? "Checking SMB shares…" : "No connected SMB titles"
        }
        if showingHidden { return "No hidden items" }
        if activeTag != nil { return "No tagged items" }
        switch filter {
        case .favorites:        return "No favorites yet"
        case .continueWatching: return "Nothing in progress"
        default:                return "Your library is empty"
        }
    }

    private var emptyIcon: String {
        if libraryPage == .smb { return LibrarySourcePage.smb.symbol }
        if showingHidden { return "eye.slash" }
        if activeTag != nil { return "tag" }
        switch filter {
        case .favorites:        return "star"
        case .continueWatching: return "play.circle"
        default:                return "rectangle.stack"
        }
    }

    private var emptyActionTitle: String? {
        if libraryPage == .smb { return "Browse SMB Shares" }
        if showingHidden || activeTag != nil || hideWatched { return "Reset Filters" }
        switch filter {
        case .favorites:        return nil
        case .continueWatching: return "Discover"
        default:                return "Set Up Sources"
        }
    }

    private var emptyActionSystemImage: String? {
        if libraryPage == .smb { return "folder" }
        if showingHidden || activeTag != nil || hideWatched { return "line.3.horizontal.decrease.circle" }
        switch filter {
        case .continueWatching: return "magnifyingglass"
        case .favorites:        return nil
        default:                return "gearshape"
        }
    }

    private func emptyAction() {
        if libraryPage == .smb { showSMBBrowser = true; return }
        if showingHidden || activeTag != nil || hideWatched {
            showingHidden = false
            activeTag = nil
            hideWatched = false
            typeFilter = .all
            return
        }
        switch filter {
        case .continueWatching: nav.selection = .discover
        case .favorites:        break
        default:                nav.selection = .settings
        }
    }
}

// MARK: - Source shelf partition

enum LibrarySourcePage: String, CaseIterable, Identifiable {
    case library, smb
    var id: Self { self }
    var title: String { self == .library ? "Library" : "SMB" }
    var symbol: String { self == .library ? "books.vertical.fill" : "externaldrive.connected.to.line.below" }
}

enum LibrarySourcePartition {
    /// A merged title may have a legitimate copy on each page. Projections
    /// reuse its ID and watch state, but never change its saved primary source.
    static func copy(_ item: MediaItem, for page: LibrarySourcePage,
                     reachableShares: Set<UUID>) -> MediaItem? {
        let primaryMatches = (item.sourceType == .smb) == (page == .smb)
        var copy = item
        if !primaryMatches {
            guard let location = item.alternateSources.first(where: {
                ($0.sourceType == .smb) == (page == .smb)
            }) else { return nil }
            copy.sourceType = location.sourceType
            copy.playbackURL = location.playbackURL
            copy.metadata.mediaServerID = location.mediaServerID
            copy.metadata.mediaServerItemID = location.mediaServerItemID
        }
        if page == .smb {
            if let shareID = copy.metadata.smbShareID {
                guard reachableShares.contains(shareID) else { return nil }
            } else {
                // Older merged alternates didn't retain their SMB paths.
                // Show that saved copy with connected shares, but require browsing
                // again rather than trying its stale bridge URL.
                guard !primaryMatches, !reachableShares.isEmpty else { return nil }
            }
        }
        return copy
    }

    static func uniqueMovies(in items: [MediaItem]) -> [MediaItem] {
        var positions: [String: Int] = [:]
        var result: [MediaItem] = []
        for item in items {
            guard !item.isSeries, item.sourceType != .liveTV else {
                result.append(item)
                continue
            }
            let key = item.contentID?.stableKey.nonUnknownMovieKey
                ?? "movie:\(item.title.lowercased())|\(item.metadata.year.map(String.init) ?? "")"
            if let index = positions[key] {
                let old = result[index]
                if (item.lastPlayedDate ?? .distantPast, item.lastPlayedPosition, item.addedDate)
                    > (old.lastPlayedDate ?? .distantPast, old.lastPlayedPosition, old.addedDate) {
                    result[index] = item
                }
            } else {
                positions[key] = result.count
                result.append(item)
            }
        }
        return result
    }
}

private extension String {
    var nonUnknownMovieKey: String? { hasPrefix("unknown:") ? nil : self }
}

#if os(tvOS)
/// Focus belongs to the poster, preserving both the image colors and row geometry.
private struct TVLibraryPosterButtonStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        PosterBody(configuration: configuration, selected: selected)
    }

    private struct PosterBody: View {
        let configuration: Configuration
        let selected: Bool
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .overlay {
                    RoundedRectangle(cornerRadius: TVReferenceStyle.cornerRadius, style: .continuous)
                        .strokeBorder(focused ? .white : selected ? Theme.Colors.accent : .clear,
                                      lineWidth: focused ? 4 : 3)
                }
                .shadow(color: .black.opacity(focused ? 0.65 : 0.15), radius: focused ? 14 : 4, y: 5)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focused)
        }
    }
}
#endif

// MARK: - Filters

/// Filters the library by content type, applied on top of the section filter.
enum LibrarySortOrder: String, Hashable, Identifiable, CaseIterable {
    case recentlyAdded, title, year, recentlyPlayed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .recentlyAdded:  return "Recently Added"
        case .title:          return "Title"
        case .year:           return "Year"
        case .recentlyPlayed: return "Recently Played"
        }
    }
    var systemImage: String {
        switch self {
        case .recentlyAdded:  return "clock"
        case .title:          return "textformat"
        case .year:           return "calendar"
        case .recentlyPlayed: return "play"
        }
    }
}

enum LibraryTypeFilter: Hashable, Identifiable, CaseIterable {
    case all, movies, shows

    var id: String {
        switch self {
        case .all:    return "all"
        case .movies: return "movies"
        case .shows:  return "shows"
        }
    }

    var title: String {
        switch self {
        case .all:    return "All"
        case .movies: return "Movies"
        case .shows:  return "Shows"
        }
    }

    var systemImage: String {
        switch self {
        case .all:    return "square.grid.2x2"
        case .movies: return "film"
        case .shows:  return "tv"
        }
    }
}

private struct LibraryCategoryPreference: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var isEnabled: Bool
}

@MainActor
private final class LibraryCategoryStore: ObservableObject {
    static let shared = LibraryCategoryStore()
    @Published var categories: [LibraryCategoryPreference] { didSet { persist() } }
    private let key = "nova.library.categories.v1"

    private static let defaults = [
        LibraryCategoryPreference(id: "recent", title: "Recently Added", isEnabled: true),
        LibraryCategoryPreference(id: "fav", title: "Favorites", isEnabled: true),
        LibraryCategoryPreference(id: "continue", title: "Continue Watching", isEnabled: true),
    ]

    private init() {
        let saved = UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([LibraryCategoryPreference].self, from: $0) }
        // Older saved category files may still contain the retired SMB filter.
        let current = saved?.filter { $0.id != "smb" } ?? []
        categories = current.isEmpty ? Self.defaults : current
    }

    var visibleFilters: [LibraryFilter] {
        let filters = categories.filter(\.isEnabled).compactMap { LibraryFilter(stableID: $0.id) }
        return filters.isEmpty ? [.recentlyAdded] : filters
    }

    func title(for filter: LibraryFilter) -> String {
        categories.first(where: { $0.id == filter.id })?.title ?? filter.title
    }

    func remove(at offsets: IndexSet) {
        categories.remove(atOffsets: offsets)
        if categories.isEmpty { categories = Self.defaults }
    }

    func move(from offsets: IndexSet, to destination: Int) {
        categories.move(fromOffsets: offsets, toOffset: destination)
    }

    func restoreDefaults() { categories = Self.defaults }

    func importJSON(from url: URL) throws {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let decoded = try JSONDecoder().decode([LibraryCategoryPreference].self, from: Data(contentsOf: url))
        let allowed = Set(Self.defaults.map(\.id))
        let sanitized = decoded
            .filter { allowed.contains($0.id) }
            .reduce(into: [LibraryCategoryPreference]()) { result, entry in
                guard !result.contains(where: { $0.id == entry.id }) else { return }
                var clean = entry
                clean.title = String(entry.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
                if clean.title.isEmpty { clean.title = LibraryFilter(stableID: entry.id)?.title ?? "Category" }
                result.append(clean)
            }
        guard !sanitized.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        categories = sanitized
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(categories) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

private struct LibraryCategoryManagerView: View {
    @StateObject private var store = LibraryCategoryStore.shared
    @State private var importing = false
    @State private var importError: String?

    @ViewBuilder
    var body: some View {
        #if os(tvOS)
        categoryList
            .listStyle(.plain)
            .background(TVReferenceStyle.canvas.ignoresSafeArea())
            .preferredColorScheme(.dark)
        #else
        categoryList
            #if os(iOS)
            .toolbar { EditButton() }
            #endif
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                do { try store.importJSON(from: result.get()) }
                catch { importError = error.localizedDescription }
            }
        #endif
    }

    private var categoryList: some View {
        List {
            Section {
                ForEach($store.categories) { $category in
                    HStack(spacing: 12) {
                        Toggle("", isOn: $category.isEnabled).labelsHidden()
                        TextField("Category name", text: $category.title)
                    }
                }
                .onDelete(perform: store.remove)
                .onMove(perform: store.move)
            } header: {
                Text("Library categories")
            } footer: {
                Text("Rename, hide, reorder, or remove the default Library categories. At least one usable category is always retained.")
            }

            Section {
                #if !os(tvOS)
                Button { importing = true } label: {
                    Label("Import Categories JSON", systemImage: "square.and.arrow.down")
                }
                #endif
                Button("Restore Defaults", role: .destructive) { store.restoreDefaults() }
            }
        }
        .navigationTitle("Library Categories")
        .alert("Couldn't Import Categories", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(importError ?? "Unknown error") }
    }
}

private struct LibraryQuickActionButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)

        configuration.label
            .background {
                if reduceTransparency {
                    shape.fill(Theme.Colors.backgroundElevated)
                } else if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
                    shape
                        .fill(Theme.Colors.backgroundElevated.opacity(0.34))
                        .glassEffect(.regular.interactive(), in: shape)
                } else {
                    shape.fill(Theme.Colors.backgroundElevated)
                }
            }
            .shadow(color: .black.opacity(configuration.isPressed ? 0.14 : 0.24),
                    radius: configuration.isPressed ? 4 : 8,
                    x: 0,
                    y: configuration.isPressed ? 2 : 4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : Theme.Motion.quick, value: configuration.isPressed)
    }
}

enum LibraryFilter: Hashable, Identifiable, CaseIterable {
    case recentlyAdded
    case favorites
    case continueWatching
    case mediaServers
    case traktWatchlist
    case traktTrending
    case collection(UUID)

    static var allCases: [LibraryFilter] {
        [.recentlyAdded, .favorites, .continueWatching]
    }

    var id: String {
        switch self {
        case .recentlyAdded:      return "recent"
        case .favorites:          return "fav"
        case .continueWatching:   return "continue"
        case .mediaServers:       return "media-servers"
        case .traktWatchlist:     return "trakt-watchlist"
        case .traktTrending:      return "trakt-trending"
        case .collection(let id): return "collection-\(id.uuidString)"
        }
    }

    init?(stableID: String) {
        switch stableID {
        case "recent": self = .recentlyAdded
        case "fav": self = .favorites
        case "continue": self = .continueWatching
        case "media-servers": self = .mediaServers
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .recentlyAdded:     return "Recently Added"
        case .favorites:         return "Favorites"
        case .continueWatching:  return "Continue Watching"
        case .mediaServers:      return "Media Servers"
        case .traktWatchlist:    return "Trakt Watchlist"
        case .traktTrending:     return "Trakt Trending"
        case .collection:        return "Collection"
        }
    }
}
