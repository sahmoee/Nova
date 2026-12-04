//
//  RootView.swift
//  Nova
//
//  Adaptive shell with a top-leading menu on iPhone, iPad, and Apple TV.
//  Mac uses the native split-view sidebar. Each section keeps its navigation stack.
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
    #endif
    #if os(iOS) || os(tvOS)
    @State private var mountedTabs: Set<AppTab> = [.home]
    @State private var menuOpen = false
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
                .presentationBackground(Theme.Colors.backgroundElevated)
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
                .presentationBackground(Theme.Colors.backgroundElevated)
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
        #if os(macOS)
        iPadSidebarRoot
        #else
        touchAndTVRoot
        #endif
    }

    #if os(iOS) || os(tvOS)
    private var launcherVisible: Bool { nav.isAtRoot(nav.selection) }

    private var touchAndTVRoot: some View {
        VStack(spacing: 0) {
            if launcherVisible && nav.selection != .home && nav.selection != .library {
                // Home and Library artwork continue behind the launcher. Other roots
                // reserve this row so the launcher never covers their controls.
                Color.clear.frame(height: NovaNavigationChrome.launcherSize + NovaNavigationChrome.topInset * 2)
                    .accessibilityHidden(true)
            }
            ZStack {
                ForEach(AppTab.allCases.filter { mountedTabs.contains($0) }, id: \.self) { tab in
                    let active = nav.selection == tab
                    screen(for: tab)
                        .opacity(active ? 1 : 0)
                        .disabled(!active || menuOpen)
                        .allowsHitTesting(active && !menuOpen)
                        .accessibilityHidden(!active || menuOpen)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { Theme.Colors.appBackground.ignoresSafeArea() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                #if os(tvOS)
                if launcherVisible {
                    nowPlayingBar.padding(.horizontal, OmniStyle.edge).padding(.bottom, 24)
                }
                #else
                nowPlayingBar
                quickTabBar
                #endif
            }
            .disabled(menuOpen)
            .accessibilityHidden(menuOpen)
        }
        .overlay(alignment: .topLeading) {
            if launcherVisible || menuOpen {
                NovaNavigationLauncher(isOpen: $menuOpen, selection: nav.selection,
                                       select: { nav.selectionBinding.wrappedValue = $0 },
                                       remoteHelp: showNavigationHelp)
            }
        }
        .onChange(of: nav.selection) { _, tab in mountedTabs.insert(tab) }
        .onChange(of: launcherVisible) { _, visible in
            if !visible { menuOpen = false }
        }
        #if os(tvOS)
        .environment(\.openTVMenu, {
            guard launcherVisible, !nowPlaying.playerPresented else { return }
            menuOpen = true
        })
        .sheet(isPresented: $showRemoteHelp) { TVRemoteHelpView() }
        #endif
    }

    private func showNavigationHelp() {
        #if os(tvOS)
        showRemoteHelp = true
        #endif
    }

    #if os(iOS)
    private var quickTabBar: some View {
        HStack(spacing: 2) {
            ForEach(AppTab.phoneTabs, id: \.self) { tab in
                let selected = nav.selection == tab
                Button { nav.selectionBinding.wrappedValue = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 17, weight: selected ? .semibold : .regular))
                        Text(tab.title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(selected ? Color.white.opacity(0.12) : .clear, in: Capsule())
                    .foregroundStyle(selected ? .white : Theme.Colors.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("nova.tab." + tab.title.lowercased())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .frame(maxWidth: 550)
        .frame(maxWidth: .infinity)
        .background(Theme.Colors.backgroundElevated)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Nova tabs")
    }
    #endif
    #endif

    #if os(macOS)
    /// Mac retains the native sidebar and the current section in its detail column.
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
            case .tracker:
                NavigationStack(path: $nav.trackerPath) {
                    #if os(tvOS)
                    NovaTrackerDashboardView(isTabRoot: true).tvRootMenu()
                    #else
                    NovaTrackerDashboardView(isTabRoot: true)
                    #endif
                }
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
            .background(Theme.Colors.controlGlass,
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

#if os(iOS) || os(tvOS)
enum NovaNavigationChrome {
    #if os(tvOS)
    static let launcherSize: CGFloat = 58
    static let topInset: CGFloat = 10
    static let sideInset: CGFloat = 54
    #else
    static let launcherSize: CGFloat = 44
    static let topInset: CGFloat = 5
    static let sideInset: CGFloat = 16
    #endif
}

private struct NovaNavigationLauncher: View {
    @Binding var isOpen: Bool
    let selection: AppTab
    let select: (AppTab) -> Void
    let remoteHelp: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AccessibilityFocusState private var accessibilityFocus: Focus?
    #if os(tvOS)
    @FocusState private var remoteFocus: Focus?
    #endif

    private enum Focus: Hashable { case trigger, destination(AppTab), help }
    #if os(tvOS)
    private let menuWidth: CGFloat = 335
    private let rowHeight: CGFloat = TVReferenceStyle.controlHeight
    private let rowSpacing: CGFloat = 4
    #else
    private let menuWidth: CGFloat = 286
    private let rowHeight: CGFloat = 44
    private let rowSpacing: CGFloat = 1
    #endif

    private var animation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.21) }

    var body: some View {
        GeometryReader { geometry in
            let width = max(NovaNavigationChrome.launcherSize, min(menuWidth, geometry.size.width - 2 * NovaNavigationChrome.sideInset))
            #if os(tvOS)
            let rowCount = AppTab.primaryTabs.count + 1
            #else
            let rowCount = AppTab.primaryTabs.count
            #endif
            let desiredHeight = NovaNavigationChrome.launcherSize + CGFloat(rowCount) * (rowHeight + rowSpacing) + 10
            let height = max(NovaNavigationChrome.launcherSize, min(desiredHeight, geometry.size.height - 2 * NovaNavigationChrome.topInset))
            ZStack(alignment: .topLeading) {
                if isOpen {
                    Color.black.opacity(0.46)
                        .ignoresSafeArea()
                        .onTapGesture { close() }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }

                VStack(alignment: .leading, spacing: 0) {
                    trigger
                    if isOpen {
                        destinations
                            .transition(.opacity)
                    }
                }
                .frame(width: isOpen ? width : NovaNavigationChrome.launcherSize,
                       height: isOpen ? height : NovaNavigationChrome.launcherSize, alignment: .topLeading)
                .background {
                    if reduceTransparency { Theme.Colors.backgroundElevated }
                    else { Rectangle().fill(.regularMaterial).overlay(.black.opacity(0.28)) }
                }
                .clipShape(RoundedRectangle(cornerRadius: isOpen ? 23 : NovaNavigationChrome.launcherSize / 2))
                .overlay {
                    RoundedRectangle(cornerRadius: isOpen ? 23 : NovaNavigationChrome.launcherSize / 2)
                        .strokeBorder(.white.opacity(0.17), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(isOpen ? 0.34 : 0.16), radius: isOpen ? 20 : 5, y: 4)
                .padding(.leading, NovaNavigationChrome.sideInset)
                .padding(.top, NovaNavigationChrome.topInset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .animation(animation, value: isOpen)
        }
        .onChange(of: isOpen) { _, open in
            if open {
                #if os(tvOS)
                remoteFocus = .destination(selection)
                #endif
                accessibilityFocus = .destination(selection)
            } else {
                #if os(tvOS)
                remoteFocus = .trigger
                #endif
                accessibilityFocus = .trigger
            }
        }
        .accessibilityAction(.escape) { if isOpen { close() } }
    }

    private var trigger: some View {
        Button {
            if isOpen { close() } else { isOpen = true }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Capsule().frame(width: 18, height: 2)
                Capsule().frame(width: 12, height: 2)
            }
            .frame(width: NovaNavigationChrome.launcherSize, height: NovaNavigationChrome.launcherSize)
            .contentShape(Circle())
        }
        #if os(tvOS)
        .buttonStyle(TVReferenceButtonStyle(cornerRadius: NovaNavigationChrome.launcherSize / 2, minimumWidth: NovaNavigationChrome.launcherSize))
        .focused($remoteFocus, equals: .trigger)
        #else
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        #endif
        .accessibilityLabel(isOpen ? "Close navigation menu" : "Open navigation menu")
        .accessibilityIdentifier("nova.navigation.menu")
        .accessibilityFocused($accessibilityFocus, equals: .trigger)
        #if os(tvOS)
        .onExitCommand(perform: isOpen ? { close() } : nil)
        #endif
    }

    private var destinations: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: rowSpacing) {
                    ForEach(AppTab.primaryTabs, id: \.self) { tab in
                        destination(tab).id(tab)
                    }
                    #if os(tvOS)
                    Button {
                        close()
                        remoteHelp()
                    } label: {
                        Label("Remote Help", systemImage: "appletvremote.gen1")
                            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                    }
                    .buttonStyle(TVReferenceButtonStyle(horizontalPadding: 12))
                    .focused($remoteFocus, equals: .help)
                    #endif
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)
            .onAppear { proxy.scrollTo(selection, anchor: .center) }
        }
        #if os(tvOS)
        .focusSection()
        .onExitCommand { close() }
        #endif
    }

    private func destination(_ tab: AppTab) -> some View {
        Button {
            close()
            select(tab)
        } label: {
            HStack(spacing: 12) {
                Label(tab.title, systemImage: tab.systemImage)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer()
                if selection == tab { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            #if os(iOS)
            .padding(.horizontal, 12)
            .background(selection == tab ? Color.white.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            #endif
        }
        #if os(tvOS)
        .buttonStyle(TVReferenceButtonStyle(selected: selection == tab, horizontalPadding: 12))
        .focused($remoteFocus, equals: .destination(tab))
        #else
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        #endif
        .accessibilityFocused($accessibilityFocus, equals: .destination(tab))
        .accessibilityAddTraits(selection == tab ? .isSelected : [])
        .accessibilityIdentifier("nova.navigation." + tab.title.lowercased())
    }

    private func close() { isOpen = false }
}
#endif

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

// MARK: - Release calendar
// Keep the list about upcoming episodes. Only explicitly tracked movies with a
// date in the near-term window get a one-time release card.
struct AiringCalendarView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var library: LibraryStore

    private struct Entry: Identifiable {
        var id: String { "\(catalog.contentID.type.rawValue):\(catalog.contentID.tmdb ?? 0)" }
        var title: String { catalog.title }
        let date: Date; let label: String; let catalog: CatalogItem
    }

    private struct ScheduleResult: Sendable {
        let catalog: CatalogItem
        let date: Date
        let episode: TMDBNextEpisode?
        let releasedToday: Bool
    }
    @State private var entries: [Entry] = []
    @State private var loading = false
    @State private var loaded = false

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
                        Text("No upcoming releases")
                            .font(.appFont(20, weight: .semibold)).foregroundStyle(Theme.Colors.textPrimary)
                        Text("Follow a show for episode dates. Movies on your watchlist appear here only within 90 days of release.")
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
            CachedAsyncImage(url: e.catalog.posterURL ?? e.catalog.backdropURL, maxPixel: 360) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Theme.Colors.card.overlay {
                    Image(systemName: e.catalog.isSeries ? "tv" : "film")
                        .font(.appFont(19, weight: .semibold))
                        .foregroundStyle(Theme.Colors.textTertiary)
                }
            }
            .frame(width: 58, height: 87)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .accessibilityHidden(true)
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

    private func trackedTitles(now: Date, calendar: Calendar) async -> [CatalogItem] {
        let localShows = (library.continueWatching + library.favorites + library.items)
            .filter { $0.isSeries && !$0.isHidden }.map { $0.asCatalogItem() }
        let queuedMovies = library.queuedEntries.filter { !$0.isHidden && !$0.isSeries && $0.contentID?.type == .movie }
            .map { $0.asCatalogItem() }
        async let watching = env.novaTracker.statusItems("watching")
        async let watchlist = env.trackers.watchlist()
        let (trackedShows, trackedWatchlist) = await (watching, watchlist)
        let movies = (trackedWatchlist.filter { $0.contentID.type == .movie } + queuedMovies)
            .filter { TrackerCalendarDatePolicy.couldReleaseSoon(year: $0.year, now: now, calendar: calendar) }
        let candidates = localShows + trackedShows.filter(\.isSeries) + trackedWatchlist.filter(\.isSeries) + movies
        var order: [String] = []
        var byKey: [String: CatalogItem] = [:]
        for item in candidates {
            guard item.contentID.tmdb != nil || item.contentID.imdb != nil else { continue }
            let key = item.contentID.tmdb.map { "tmdb:\(item.contentID.type.rawValue):\($0)" } ?? item.id
            if var first = byKey[key] {
                first.posterURL = first.posterURL ?? item.posterURL
                first.backdropURL = first.backdropURL ?? item.backdropURL
                first.contentID.imdb = first.contentID.imdb ?? item.contentID.imdb
                byKey[key] = first
            } else {
                order.append(key)
                byKey[key] = item
            }
        }
        return order.compactMap { byKey[$0] }
    }

    private func load() async {
        guard !loaded && !loading else { return }
        loading = true
        defer { loading = false }
        let now = Date()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let titles = await trackedTitles(now: now, calendar: calendar)
        var built: [Entry] = []
        // Small batches keep a large watchlist from creating a burst of requests.
        for start in stride(from: 0, to: titles.count, by: 5) {
            guard !Task.isCancelled else { return }
            let batch = Array(titles[start..<min(start + 5, titles.count)])
            let tmdb = env.tmdb
            let details = await withTaskGroup(of: ScheduleResult?.self) { group in
                for item in batch {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        var catalog = item
                        let isMovie = catalog.contentID.type == .movie
                        if catalog.contentID.tmdb == nil, let imdb = catalog.contentID.imdb,
                           imdb.hasPrefix("tt"), imdb.dropFirst(2).count >= 7,
                           imdb.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) {
                            catalog.contentID.tmdb = try? await tmdb.tmdbID(forIMDB: imdb, isMovie: isMovie)
                        }
                        guard let id = catalog.contentID.tmdb, id > 0 else { return nil }
                        if isMovie, let detail = try? await tmdb.movieSchedule(tmdbID: id),
                           let day = TrackerCalendarDatePolicy.movieDay(detail.release_date, now: now, calendar: calendar) {
                            catalog.posterURL = catalog.posterURL ?? TMDBImage.poster(detail.poster_path)
                            catalog.backdropURL = catalog.backdropURL ?? TMDBImage.backdrop(detail.backdrop_path)
                            return ScheduleResult(catalog: catalog, date: day, episode: nil, releasedToday: false)
                        }
                        guard !isMovie, let detail = try? await tmdb.seriesSchedule(tmdbID: id) else { return nil }
                        let next = detail.next_episode_to_air.flatMap { ep -> (TMDBNextEpisode, Date)? in
                            guard let day = TrackerCalendarDatePolicy.day(ep.air_date, calendar: calendar),
                                  TrackerCalendarDatePolicy.isUpcoming(day, now: now, calendar: calendar),
                                  (ep.episode_number ?? 0) > 0, (ep.season_number ?? -1) >= 0 else { return nil }
                            return (ep, day)
                        }
                        let released = detail.last_episode_to_air.flatMap { ep -> (TMDBNextEpisode, Date)? in
                            guard TrackerCalendarDatePolicy.day(ep.air_date, calendar: calendar) == today,
                                  (ep.episode_number ?? 0) > 0, (ep.season_number ?? -1) >= 0 else { return nil }
                            return (ep, today)
                        }
                        guard let (episode, day) = released ?? next else { return nil }
                        catalog.posterURL = catalog.posterURL ?? TMDBImage.poster(detail.poster_path)
                        catalog.backdropURL = catalog.backdropURL ?? TMDBImage.backdrop(detail.backdrop_path)
                        return ScheduleResult(catalog: catalog, date: day, episode: episode, releasedToday: released != nil)
                    }
                }
                var values: [ScheduleResult] = []
                for await result in group { if let result { values.append(result) } }
                return values
            }
            for result in details {
                let catalog = result.catalog
                let label: String
                if let episode = result.episode, let season = episode.season_number, let number = episode.episode_number {
                    let info = EpisodeInfo(season: season, number: number, title: episode.name)
                    let display = EpisodeSpoilerPolicy.displayTitle(info, in: catalog, library: library)
                    var parts = [info.label]
                    if display != info.label { parts.append(display) }
                    parts.append(result.releasedToday ? "Released today" : "Upcoming")
                    label = parts.joined(separator: " · ")
                } else {
                    label = result.date == today ? "Movie release · Today" : "Movie release"
                }
                built.append(Entry(date: result.date, label: label, catalog: catalog))
            }
        }
        guard !Task.isCancelled else { return }
        var seen = Set<String>()
        entries = built
            .sorted {
                if $0.date != $1.date { return $0.date < $1.date }
                if $0.catalog.posterURL != nil && $1.catalog.posterURL == nil { return true }
                if $0.catalog.posterURL == nil && $1.catalog.posterURL != nil { return false }
                return $0.id < $1.id
            }
            .filter { seen.insert($0.id).inserted }
        loaded = true
    }
}
