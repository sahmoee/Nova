//
//  SettingsView.swift
//  Nova
//
//  A shared settings directory, adapted for touch, pointer, and remote input.
//
import SwiftUI

struct SettingsView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var settings: SettingsStore

    @State private var settingsSearch = ""
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var contrast

    // MARK: - Directory model

    /// A single directory entry: how it looks in the list plus the screen it opens.
    private struct Category: Identifiable {
        let id: String
        let icon: String
        let color: Color
        let title: String
        var detail: String? = nil
        var status: Color? = nil
        var keywords: String = ""
        let destination: () -> AnyView
    }

    private struct CategoryRoute: Hashable {
        let id: String
    }

    private struct CategoryGroup: Identifiable {
        var id: String { header ?? items.map(\.id).joined(separator: "|") }
        var header: String? = nil
        let items: [Category]
    }

    var body: some View {
        #if os(tvOS)
        tvOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - iPhone, iPad, and Mac

    #if !os(tvOS)
    private var iOSBody: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    #if !os(macOS)
                    heading
                    #endif
                    searchField
                    if searchQuery.isEmpty {
                        if dynamicTypeSize.isAccessibilitySize {
                            stackedDirectory
                        } else {
                            ViewThatFits(in: .horizontal) {
                                wideDirectory
                                stackedDirectory
                            }
                        }
                    } else {
                        searchResults
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, Theme.Spacing.xl)
                .frame(maxWidth: 1120, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.Colors.appBackground.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationDestination(for: CategoryRoute.self) { route in
                if let category = (directoryGroups.flatMap(\.items) + quickActions)
                    .first(where: { $0.id == route.id }) {
                    category.destination()
                }
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Nova", systemImage: "gearshape")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("Settings")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var stackedDirectory: some View {
        VStack(alignment: .leading, spacing: 24) {
            #if os(macOS)
            ForEach(directoryGroups.prefix(1)) { directorySection($0) }
            if !quickActions.isEmpty { quickAccess }
            ForEach(directoryGroups.dropFirst()) { directorySection($0) }
            #else
            if !quickActions.isEmpty { quickAccess }
            ForEach(directoryGroups) { directorySection($0) }
            #endif
        }
    }

    private var wideDirectory: some View {
        HStack(alignment: .top, spacing: 24) {
            let groups = directoryGroups
            VStack(alignment: .leading, spacing: 24) {
                if !quickActions.isEmpty { quickAccess }
                ForEach(groups.prefix(2)) { directorySection($0) }
            }
            .frame(minWidth: 330, maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 24) {
                ForEach(groups.dropFirst(2)) { directorySection($0) }
            }
            .frame(minWidth: 330, maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 730)
    }

    private var quickAccess: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quick access")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(quickActions) { category in
                NavigationLink(value: CategoryRoute(id: category.id)) {
                    HStack(spacing: 14) {
                        SettingsIconTile(systemImage: category.icon, color: category.color)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(category.title).font(.headline)
                                .foregroundStyle(.primary)
                            if let detail = category.detail {
                                Text(detail).font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(14)
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(SettingsRowButtonStyle())
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(.primary.opacity(contrast == .increased ? 0.4 : 0.12))
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .accessibilityIdentifier("settings.quick.\(category.id)")
            }
        }
    }

    private var searchResults: some View {
        Group {
            if filteredGroups.isEmpty {
                EmptyStateView(systemImage: "magnifyingglass", title: "No settings found",
                               message: "Try searching for playback, profiles, or backup.")
                    .frame(minHeight: 220)
            } else {
                ForEach(filteredGroups) { directorySection($0) }
            }
        }
    }

    private func directorySection(_ group: CategoryGroup) -> some View {
        SettingsGroup(header: group.header, rows: group.items.map { rowLink(for: $0) })
    }

    private var searchField: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.Colors.textTertiary)
            TextField("Search settings", text: $settingsSearch, prompt:
                PlatformCapabilities.platform == .mac ? Text("") : nil)
                .textFieldStyle(.plain)
                .font(.body)
                #if os(macOS)
                .overlay(alignment: .leading) {
                    if settingsSearch.isEmpty {
                        Text("Search settings")
                            .foregroundStyle(.primary.opacity(0.72))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                #endif
                .foregroundStyle(.primary)
                .autocorrectionDisabled(true)
                .accessibilityIdentifier("settings.search")
            if !settingsSearch.isEmpty {
                Button { settingsSearch = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.Colors.textTertiary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear settings search")
            }
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .frame(minHeight: 44)
        .padding(.vertical, 4)
        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(contrast == .increased ? 0.4 : 0.12))
                .allowsHitTesting(false)
        }
    }

    private func rowLink(for cat: Category) -> AnyView {
        AnyView(
            NavigationLink(value: CategoryRoute(id: cat.id)) {
                SettingsRow(icon: cat.icon, color: cat.color, title: cat.title,
                            detail: cat.detail, status: cat.status)
            }
            .buttonStyle(SettingsRowButtonStyle())
        )
    }

    private var searchQuery: String {
        settingsSearch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredGroups: [CategoryGroup] {
        let terms = searchQuery.split(whereSeparator: \.isWhitespace)
        var groups = directoryGroups
        if !quickActions.isEmpty {
            groups.insert(CategoryGroup(header: "Quick access", items: quickActions), at: 0)
        }
        return groups.compactMap { group in
            let items = group.items.filter { category in
                let searchable = [category.title, category.detail ?? "", category.id,
                                  category.keywords, group.header ?? ""].joined(separator: " ")
                return terms.allSatisfy { searchable.localizedStandardContains(String($0)) }
            }
            return items.isEmpty ? nil : CategoryGroup(header: group.header, items: items)
        }
    }
    #endif

    // MARK: - tvOS remote-first directory

    #if os(tvOS)
    private var tvOSBody: some View {
        NavigationStack(path: $path) {
            VStack(alignment: .leading, spacing: 20) {
                TVPageHeading(title: "Settings", systemImage: "gearshape.fill")
                    .padding(.horizontal, TVReferenceStyle.edge)
                    .padding(.top, TVReferenceStyle.top)

                List {
                    if !quickActions.isEmpty {
                        Section("Quick access") {
                            ForEach(quickActions) { tvRow(for: $0) }
                        }
                    }
                    Section("Preferences") {
                        ForEach(tvCategories) { tvRow(for: $0) }
                    }
                }
                .listStyle(.plain)
                .scrollIndicators(.hidden)
                .focusSection()
                .padding(.horizontal, TVReferenceStyle.edge - 24)
            }
            .background(Theme.Colors.appBackground.ignoresSafeArea())
            .tvRootMenu()
        }
    }

    private func tvRow(for cat: Category) -> some View {
        NavigationLink { cat.destination() } label: {
            HStack(spacing: 22) {
                Image(systemName: cat.icon)
                    .font(.system(size: 29, weight: .medium))
                    .frame(width: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(cat.title)
                        .font(.system(size: 29, weight: .semibold))
                    if let detail = cat.detail {
                        Text(detail)
                            .font(.system(size: 21))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 12)
            }
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier("settings.tv.\(cat.id)")
    }

    private var tvCategories: [Category] {
        func tab(_ id: String, _ title: String, _ detail: String, _ icon: String,
                 _ destination: @escaping () -> AnyView) -> Category {
            Category(id: id, icon: icon, color: Theme.Colors.accent, title: title,
                     detail: detail, destination: destination)
        }

        var categories = [
            tab("playback", "Playback", "Player, streams, subtitles, and Auto-Play", "play.rectangle") {
                AnyView(TVPlayerSettingsPanel())
            },
            tab("library", "Library & Downloads", "Folders, history, downloads, and storage", "rectangle.stack") {
                AnyView(TVLibrarySettingsPanel())
            },
            tab("experience", "Home & Profiles", "Shelves, viewing profiles, and appearance", "house") {
                AnyView(TVInterfaceSettingsPanel())
            },
            tab("accessibility", "Accessibility", "Text, motion, contrast, and transparency", "accessibility") {
                AnyView(SettingsScreen(title: "Accessibility") { AccessibilitySettingsContent() })
            },
            tab("data", "Privacy & Support", "Diagnostics, maintenance, and legal", "hand.raised") {
                AnyView(TVDataSettingsPanel())
            }
        ]
        if !settings.guestMode {
            categories.insert(tab("sources", "Sources & Accounts", "Media servers, shares, add-ons, and accounts",
                                  "externaldrive.connected.to.line.below") { AnyView(TVSourcesSettingsPanel()) }, at: 1)
        }
        return categories
    }
    #endif

    // MARK: - Categories

    private var quickActions: [Category] {
        guard !settings.guestMode else { return [] }
        return [
            quickAction("aisearch", "AI & Family", "Set up AI search or enter a family code",
                        "sparkles", "artificial intelligence household PIN worker recommendations") {
                AnyView(AISearchSettingsView())
            },
            quickAction("backup", "Sync & Backup", backupDetail,
                        "icloud", "iCloud restore export import snapshot share setup transfer") {
                #if os(tvOS)
                AnyView(TVBackupSettingsPanel(addonStore: env.addonStore) { AnyView(BackupView()) })
                #else
                AnyView(BackupView())
                #endif
            }
        ]
    }

    private func quickAction(_ id: String, _ title: String, _ detail: String, _ icon: String,
                             _ keywords: String, _ destination: @escaping () -> AnyView) -> Category {
        Category(id: id, icon: icon, color: Theme.Colors.accent, title: title, detail: detail,
                 keywords: keywords, destination: destination)
    }

    #if !os(tvOS)
    private var directoryGroups: [CategoryGroup] {
        var groups: [CategoryGroup] = []

        // Experience & playback.
        var core: [Category] = [
            Category(id: "playback", icon: "play.rectangle.on.rectangle", color: Theme.Colors.iconRed,
                     title: "Playback", detail: playerDetail) {
                         AnyView(SettingsScreen(title: "Playback") { PlaybackSettingsContent() })
                     },
        ]
        if !settings.guestMode {
            core.append(Category(id: "streaming", icon: "dot.radiowaves.left.and.right",
                                 color: Theme.Colors.iconRed, title: "Streaming") {
                AnyView(SettingsScreen(title: "Streaming") { StreamingSettingsContent() })
            })
        }
        core.append(Category(id: "appearance", icon: "paintbrush.fill", color: Theme.Colors.iconRed, title: "Browse Layout") {
            AnyView(SettingsScreen(title: "Browse Layout") { AppearanceSettingsContent() })
        })
        core.append(Category(id: "subtitles", icon: "captions.bubble.fill", color: Theme.Colors.iconSilver, title: "Subtitles") {
            AnyView(SettingsScreen(title: "Subtitles") { SubtitleSettingsContent() })
        })
        core.append(Category(id: "accessibility", icon: "accessibility", color: Theme.Colors.iconGraphite, title: "Accessibility") {
            AnyView(SettingsScreen(title: "Accessibility") { AccessibilitySettingsContent() })
        })
        groups.append(CategoryGroup(header: "Playback & Display", items: core))

        // Sources & accounts (hidden in guest mode).
        if !settings.guestMode {
            var accounts: [Category] = [
                Category(id: "sources", icon: "point.3.connected.trianglepath.dotted", color: Theme.Colors.iconSilver,
                         title: "Sources & Health", detail: sourcesHealthDetail, status: sourcesHealthStatusColor, keywords: "SMB server Plex Jellyfin Emby stream URL") {
                             AnyView(SourcesView())
                         },
            ]
            accounts.append(Category(id: "accounts", icon: "person.crop.circle.badge.checkmark", color: Theme.Colors.iconGraphite,
                                     title: "Accounts", detail: accountsDetail, status: accountsStatusColor) {
                AnyView(AccountsView())
            })
            if !settings.reviewSafeMode {
                accounts.append(Category(id: "addons", icon: "puzzlepiece.extension.fill", color: Theme.Colors.iconRed,
                                         title: "Add-ons", detail: "\(env.addonStore.addons.count) installed") {
                    AnyView(AddonsView())
                })
            }
            accounts.append(Category(id: "playlink", icon: "link", color: Theme.Colors.iconGraphite, title: "Play from Link") {
                AnyView(PlayFromLinkView())
            })
            accounts.append(Category(id: "setup", icon: "checklist", color: Theme.Colors.iconSilver, title: "Setup Checklist") {
                AnyView(SetupChecklistView())
            })
            groups.append(CategoryGroup(header: "Connections", items: accounts))
        }

        // Library & home.
        groups.append(CategoryGroup(header: "Library", items: [
            Category(id: "library", icon: "books.vertical.fill", color: Theme.Colors.iconRed, title: "Library") {
                AnyView(SettingsScreen(title: "Library") { LibrarySettingsContent() })
            },
            Category(id: "downloads", icon: "arrow.down.circle.fill", color: Theme.Colors.iconRed,
                     title: "Offline Downloads",
                     detail: "\(env.downloads.downloads.count) items") {
                AnyView(OfflineDownloadsView())
            },
            Category(id: "library-folders", icon: "externaldrive.connected.to.line.below", color: Theme.Colors.iconSilver,
                     title: "SMB Library Folders", detail: "\(env.libraryFolders.folders.count) configured") {
                AnyView(LibraryFoldersView())
            },
            Category(id: "experience", icon: "appletv.fill", color: Theme.Colors.iconGraphite, title: "Home & Profiles") {
                AnyView(SettingsScreen(title: "Home & Profiles") { ExperienceSettingsContent() })
            },
        ]))

        var tools: [Category] = [
            Category(id: "bookmarks", icon: "bookmark.fill", color: Theme.Colors.iconRed,
                     title: "Playback Bookmarks", detail: "Saved moments across your library") {
                AnyView(NovaBookmarksView(item: nil))
            },
            Category(id: "up-next", icon: "text.line.first.and.arrowtriangle.forward", color: Theme.Colors.iconSilver,
                     title: "Up Next Queue", detail: library.queueIDs.isEmpty ? "Empty" : "\(library.queueIDs.count) queued") {
                AnyView(NovaUpNextQueueView())
            },
            Category(id: "playback-speed", icon: "gauge.with.dots.needle.67percent", color: Theme.Colors.iconGraphite,
                     title: "Playback Speed", detail: NovaSpeedControl.label(for: settings.playbackSpeed)) {
                AnyView(NovaSpeedPickerSheet())
            },
            Category(id: "sleep-timer", icon: "moon.zzz.fill", color: Theme.Colors.iconGraphite,
                     title: "Sleep Timer", detail: NovaSleepTimerManager.shared.isActive ? NovaSleepTimerManager.shared.displayString : "Off") {
                AnyView(NovaSleepTimerSheet())
            },
        ]

        #if os(iOS)
        tools.append(Category(id: "calendar", icon: "calendar", color: Theme.Colors.iconGraphite,
                              title: "Episode Calendar", detail: "Choose where to save air dates") {
            AnyView(NovaCalendarSettingsView(calService: .shared))
        })
        #endif
        groups.append(CategoryGroup(header: "Viewing Tools", items: tools))

        var system: [Category] = []
        #if !os(macOS)
        system.append(Category(id: "qa", icon: "checkmark.seal.fill", color: Theme.Colors.iconGraphite,
                               title: "Quality Assurance", detail: "Off by default") {
            AnyView(UnifiedQASettingsView())
        })
        #endif
        system.append(Category(id: "advanced", icon: "gearshape.2.fill", color: Theme.Colors.iconGraphite, title: "Advanced") {
            AnyView(SettingsScreen(title: "Advanced") { AdvancedSettingsContent() })
        })
        system.append(Category(id: "privacy", icon: "hand.raised.fill", color: Theme.Colors.iconGraphite, title: "Privacy & Legal") {
            AnyView(SettingsScreen(title: "Privacy & Legal") { PrivacyLegalSettingsContent() })
        })
        groups.append(CategoryGroup(header: "Privacy & Support", items: system))

        return groups
    }

    // MARK: - Row detail values

    private var playerDetail: String {
        #if os(macOS)
        return BuiltInPlayer.appleNative.title
        #else
        #if os(iOS)
        if settings.useExternalPlayer { return settings.preferredExternalPlayer.title }
        #endif
        return settings.builtInPlayer.title
        #endif
    }

    private var sourcesHealthDetail: String {
        let items = SourceHealth.all(addonStore: env.addonStore, smbShareCount: 0)
        let s = SourceHealth.summary(items)
        return s.needsAttention == 0 ? "All connected" : "\(s.needsAttention) need attention"
    }

    private var sourcesHealthStatusColor: Color {
        let items = SourceHealth.all(addonStore: env.addonStore, smbShareCount: 0)
        return SourceHealth.summary(items).needsAttention == 0 ? Theme.Colors.success : Theme.Colors.warning
    }

    private var accountsDetail: String {
        let connectedCount = [
            AppConfig.shared.value(for: .traktAccessToken)?.isEmpty == false,
            KeychainStore.shared.realDebridToken != nil
        ].filter { $0 }.count
        return connectedCount == 0 ? "Set up" : "\(connectedCount) connected"
    }

    private var accountsStatusColor: Color {
        accountsDetail == "Set up" ? Theme.Colors.textTertiary : Theme.Colors.success
    }

    #endif

    private var backupDetail: String {
        if let date = BackupManager.shared.lastBackupDate {
            return "Last: \(date.mediumDateTimeText)"
        }
        return "Back up, share, or restore your setup"
    }
}
