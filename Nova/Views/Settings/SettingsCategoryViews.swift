//
//  SettingsCategoryViews.swift
//  Nova
//
//  The individual Settings categories, extracted from the old single-screen Settings
//  into focused sub-screens. Each exposes a `*Content` view (just the grouped rows)
//  so it can be pushed as its own screen on iOS/iPadOS or rendered inside the tvOS
//  horizontal-tabs panel, without duplicating the controls.
//

import SwiftUI

// MARK: - Playback

struct PlaybackSettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore
    #if os(iOS)
    @AppStorage(NovaWatchSnapshot.sharingKey) private var shareWithWatch = false
    @ObservedObject private var watchProfiles = ViewingProfileStore.shared
    #endif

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

    var body: some View {
        Group {
            SettingsGroup(rows: [
                AnyView(
                    NavigationLink { PlayerSettingsView() } label: {
                        SettingsRow(icon: "play.rectangle.on.rectangle", color: Theme.Colors.iconRed,
                                    title: "Player", detail: playerDetail)
                    }.buttonStyle(SettingsRowButtonStyle())
                )
            ])
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                SettingsGroup(header: "Apple Watch", rows: [
                    AnyView(SettingsToggleRow(icon: "applewatch", color: Theme.Colors.iconSilver,
                                              title: "Share with Apple Watch", isOn: $shareWithWatch)
                        .disabled(watchProfiles.profiles.count != 1 || watchProfiles.activeProfile.isKidsProfile)),
                    AnyView(Text(watchProfiles.profiles.count == 1 && !watchProfiles.activeProfile.isKidsProfile
                                  ? "Shows up to five recently watched titles on your paired watch."
                                  : "Apple Watch sharing is paused for children or when Nova has multiple profiles.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 8)),
                ])
            }
            #endif
            SettingsGroup(header: "Playback", rows: [
                AnyView(SettingsToggleRow(icon: "play.circle", color: Theme.Colors.iconSilver,
                                          title: "Resume Playback", isOn: $settings.resumePlaybackEnabled)),
                AnyView(SettingsToggleRow(icon: "forward.end", color: Theme.Colors.iconGraphite,
                                          title: "Auto-Play Next Episode", isOn: $settings.autoPlayNext)),
                AnyView(SettingsToggleRow(icon: "forward", color: Theme.Colors.iconRed,
                                          title: "Show Skip Intro", isOn: $settings.skipIntroEnabled)),
                AnyView(SettingsToggleRow(icon: "forward.fill", color: Theme.Colors.iconRed,
                                          title: "Automatically Skip Intro", isOn: $settings.autoSkipIntro)),
                AnyView(SettingsToggleRow(icon: "forward.frame", color: Theme.Colors.iconRed,
                                          title: "Show Skip Outro", isOn: $settings.skipOutroEnabled)),
                AnyView(SettingsToggleRow(icon: "checkmark.seal", color: Theme.Colors.iconRed,
                                          title: "Scrobble to Trakt", isOn: $settings.traktScrobblingEnabled)),
            ])
        }
    }
}

// MARK: - Streaming

struct StreamingSettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var ruleStore = StreamRuleStore.shared

    private var streamRulesDetail: String {
        let active = ruleStore.rules.filter(\.isEnabled).count
        return active == 0 ? "None" : "\(active) active"
    }

    private var audioLanguageOptions: [String] {
        ["", "EN", "ES", "FR", "DE", "IT", "PT", "JA", "KO", "ZH", "HI", "RU"]
    }

    private func audioLanguageLabel(_ tag: String) -> String {
        guard !tag.isEmpty else { return "Any" }
        let names = ["EN": "English", "ES": "Spanish", "FR": "French", "DE": "German",
                     "IT": "Italian", "PT": "Portuguese", "JA": "Japanese", "KO": "Korean",
                     "ZH": "Chinese", "HI": "Hindi", "RU": "Russian"]
        return names[tag] ?? tag
    }

    var body: some View {
        Group {
            SettingsGroup(rows: [
                AnyView(
                    NavigationLink { StreamRulesView() } label: {
                        SettingsRow(icon: "tag", color: Theme.Colors.iconSilver,
                                    title: "Stream Rules", detail: streamRulesDetail)
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(SettingsToggleRow(icon: "wand.and.stars", color: Theme.Colors.iconRed,
                                          title: "Auto-Select Best Stream", isOn: $settings.autoSelectStream)),
                AnyView(SettingsToggleRow(icon: "bolt", color: Theme.Colors.iconSilver,
                                          title: "Prefer Cached / Instant", isOn: $settings.requireCachedStreams)),
                AnyView(SettingsToggleRow(icon: "square.stack.3d.down.right", color: Theme.Colors.iconSilver,
                                          title: "Prefer Efficient Codecs", isOn: $settings.preferEfficientCodec)),
            ])

            SettingsGroup(header: "Preferences", rows: [
                AnyView(SettingsPickerRow(icon: "4k.tv", color: Theme.Colors.iconRed, title: "Preferred Quality",
                                          selection: $settings.preferredStreamQuality,
                                          options: StreamQuality.allCases.filter { $0 != .unknown && $0 != .cam },
                                          label: { $0.rawValue })),
                AnyView(SettingsPickerRow(icon: "point.3.connected.trianglepath.dotted", color: Theme.Colors.iconSilver,
                                          title: "Preferred Source",
                                          selection: $settings.preferredSourceKind,
                                          options: SourceKindPreference.allCases,
                                          label: { $0.displayName })),
                AnyView(SettingsPickerRow(icon: "internaldrive", color: Theme.Colors.iconGraphite, title: "Max File Size",
                                          selection: $settings.maxStreamSizeGB,
                                          options: [0, 5, 10, 15, 20, 30, 50, 80],
                                          label: { $0 == 0 ? "No Limit" : "\($0) GB" })),
                AnyView(SettingsPickerRow(icon: "person.3", color: Theme.Colors.iconGraphite, title: "Minimum Seeders",
                                          selection: $settings.minSeeders,
                                          options: [0, 1, 3, 5, 10, 20, 50],
                                          label: { $0 == 0 ? "No Minimum" : "\($0)+" })),
                AnyView(SettingsPickerRow(icon: "waveform", color: Theme.Colors.iconRed, title: "Preferred Audio",
                                          selection: $settings.preferredAudioLanguage,
                                          options: audioLanguageOptions,
                                          label: { audioLanguageLabel($0) })),
            ])

            sourcePriorityGroup
        }
    }

    // MARK: Source priority

    private var sourcePriorityGroup: some View {
        let kinds: [SourceKind] = [.cloud, .torrent, .localSMB, .directURL]
        let current = settings.sourceKindPriority.compactMap(SourceKind.init(rawValue:))
        let combined = current.isEmpty ? kinds : current + kinds.filter { !current.contains($0) }
        var seen = Set<SourceKind>()
        let ordered = combined.filter { seen.insert($0).inserted }
        return SettingsGroup(
            header: "Source Priority",
            footer: "Streams from higher sources rank first when quality is comparable.",
            rows: ordered.enumerated().map { index, kind in
                AnyView(sourcePriorityRow(index: index, kind: kind, count: ordered.count, ordered: ordered))
            }
        )
    }

    private func sourcePriorityRow(index: Int, kind: SourceKind, count: Int, ordered: [SourceKind]) -> some View {
        HStack(spacing: SettingsMetrics.rowSpacing) {
            Text("\(index + 1)")
                .font(.system(size: SettingsMetrics.detail, weight: .bold))
                .foregroundStyle(Theme.Colors.textTertiary)
                .frame(width: SettingsMetrics.tile, height: SettingsMetrics.tile)
                .background(Theme.Colors.cardElevated,
                            in: RoundedRectangle(cornerRadius: SettingsMetrics.tileRadius, style: .continuous))
            Text(sourceKindLabel(kind))
                .font(.system(size: SettingsMetrics.title))
                .foregroundStyle(Theme.Colors.textPrimary)
            Spacer(minLength: 8)
            Button { move(kind, up: true, in: ordered) } label: {
                Image(systemName: "chevron.up").font(.system(size: SettingsMetrics.chevron, weight: .semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(NovaIconButtonStyle())
            .accessibilityLabel("Move \(sourceKindLabel(kind)) earlier")
            .foregroundStyle(index == 0 ? Theme.Colors.textTertiary : Theme.Colors.accent)
            .disabled(index == 0)
            Button { move(kind, up: false, in: ordered) } label: {
                Image(systemName: "chevron.down").font(.system(size: SettingsMetrics.chevron, weight: .semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(NovaIconButtonStyle())
            .accessibilityLabel("Move \(sourceKindLabel(kind)) later")
            .foregroundStyle(index == count - 1 ? Theme.Colors.textTertiary : Theme.Colors.accent)
            .disabled(index == count - 1)
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .padding(.vertical, SettingsMetrics.rowVPad * 0.7)
    }

    private func sourceKindLabel(_ kind: SourceKind) -> String {
        switch kind {
        case .cloud:     return "Cloud (Debrid)"
        case .torrent:   return "Torrent"
        case .localSMB:  return "SMB / Local"
        case .directURL: return "Direct URL"
        case .liveTV:    return "Live TV"
        case .unknown:   return "Other"
        }
    }

    private func move(_ kind: SourceKind, up: Bool, in ordered: [SourceKind]) {
        var list = ordered
        guard let idx = list.firstIndex(of: kind) else { return }
        let target = up ? idx - 1 : idx + 1
        guard list.indices.contains(target) else { return }
        list.swapAt(idx, target)
        settings.sourceKindPriority = list.map(\.rawValue)
    }
}

// MARK: - Appearance

struct AppearanceSettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        SettingsGroup(footer: "Nova uses one cinematic interface across Apple Player and VLC playback.",
                      rows: appearanceRows)
    }

    private var appearanceRows: [AnyView] {
        [AnyView(SettingsPickerRow(icon: "square.grid.2x2", color: Theme.Colors.iconSilver, title: "Browse Layout",
                                   selection: $settings.searchLayout,
                                   options: SearchLayoutStyle.allCases, label: { $0.displayName }))]
    }
}

// MARK: - Subtitles

struct SubtitleSettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore

    private static let languages: [(String, String)] = [
        ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
        ("it", "Italian"), ("pt", "Portuguese"), ("ru", "Russian"), ("ja", "Japanese"),
        ("ko", "Korean"), ("zh", "Chinese"), ("ar", "Arabic"), ("nl", "Dutch")
    ]

    var body: some View {
        Group {
            SettingsGroup(rows: enableRows)
            SettingsGroup(rows: [
                AnyView(SettingsPickerRow(icon: "globe", color: Theme.Colors.iconGraphite, title: "Preferred Language",
                                          selection: $settings.subtitleLanguage,
                                          options: Self.languages.map(\.0),
                                          label: { code in Self.languages.first { $0.0 == code }?.1 ?? code })),
            ])
        }
    }

    private var enableRows: [AnyView] {
        var rows: [AnyView] = [
            AnyView(SettingsToggleRow(icon: "captions.bubble", color: Theme.Colors.iconSilver,
                                      title: "Enable Subtitles", isOn: $settings.subtitlesEnabled)),
        ]
        if settings.subtitlesEnabled {
            rows.append(AnyView(SettingsToggleRow(icon: "arrow.down.circle", color: Theme.Colors.iconGraphite,
                                                  title: "Auto-Download from Add-ons",
                                                  isOn: $settings.autoDownloadSubtitles)))
            rows.append(AnyView(SettingsNote("When playback starts, Nova searches enabled subtitle providers and automatically uses your preferred language. You can also search manually from the player subtitle picker.")))
        }
        return rows
    }
}

// MARK: - Accessibility

struct AccessibilitySettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            #if os(iOS)
            SettingsGroup(rows: [
                AnyView(SettingsToggleRow(icon: "textformat.size", color: Theme.Colors.iconGraphite,
                                          title: "Respect System Text Size", isOn: $settings.respectSystemTextSize)),
            ])
            SettingsGroup(footer: "Adjusts Nova's text. Turn on Respect System Text Size to also follow your device's Display & Text Size setting. Changes apply as you move between screens.",
                          rows: [AnyView(textSizeRow)])
            #elseif os(tvOS)
            SettingsGroup(rows: [
                AnyView(SettingsNote("Text size follows the living-room layout on Apple TV. Adjust text size on iPhone or iPad in Settings ▸ Accessibility.",
                                     tint: Theme.Colors.textSecondary)),
            ])
            #endif
            SettingsGroup(header: "System Appearance", footer: "Nova follows your device’s accessibility settings.", rows: [
                AnyView(SettingsRow(icon: "figure.walk", color: Theme.Colors.iconSilver, title: "Reduce Motion", detail: reduceMotion ? "On" : "Off", showsChevron: false)),
                AnyView(SettingsRow(icon: "square.on.square", color: Theme.Colors.iconSilver, title: "Reduce Transparency", detail: reduceTransparency ? "On" : "Off", showsChevron: false)),
                AnyView(SettingsRow(icon: "circle.lefthalf.filled", color: Theme.Colors.iconSilver, title: "Contrast", detail: contrast == .increased ? "Increased" : "Standard", showsChevron: false)),
            ])
        }
    }

    #if os(iOS)
    private var textSizeRow: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing * 0.7) {
            HStack {
                Label("Text Size", systemImage: "character.magnify")
                    .font(.system(size: SettingsMetrics.title))
                    .foregroundStyle(Theme.Colors.textPrimary)
                Spacer()
                Text("\(Int(settings.textSizeBoost * 100))%")
                    .font(.system(size: SettingsMetrics.detail))
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .monospacedDigit()
            }
            HStack(spacing: SettingsMetrics.rowSpacing) {
                Image(systemName: "textformat.size.smaller").foregroundStyle(Theme.Colors.textSecondary)
                Slider(value: $settings.textSizeBoost, in: 0.65...1.25, step: 0.05).tint(Theme.Colors.accent)
                    .accessibilityLabel("Nova text size")
                    .accessibilityValue("\(Int(settings.textSizeBoost * 100)) percent")
                Image(systemName: "textformat.size.larger").foregroundStyle(Theme.Colors.textSecondary)
            }
            if settings.textSizeBoost != 1.0 {
                Button("Reset to 100%") { settings.textSizeBoost = 1.0 }
                    .font(.system(size: SettingsMetrics.detail))
                    .foregroundStyle(Theme.Colors.accent)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .padding(.vertical, SettingsMetrics.rowVPad)
    }
    #endif
}

// MARK: - Apple TV Experience

struct ExperienceSettingsContent: View {
    @StateObject private var profiles = ViewingProfileStore.shared
    @EnvironmentObject private var env: AppEnvironment
    #if os(tvOS)
    @EnvironmentObject private var settings: SettingsStore
    @AppStorage(TopShelfPolicy.optInKey) private var topShelfOptedInProfile = ""
    #endif

    private func experienceBinding(_ keyPath: WritableKeyPath<AppleTVExperiencePreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { profiles.preferences[keyPath: keyPath] },
            set: { value in profiles.preferences[keyPath: keyPath] = value }
        )
    }

    private var platformSymbol: String {
        switch PlatformCapabilities.platform {
        case .iPhone: return "iphone"
        case .iPad:   return "ipad"
        case .appleTV: return "appletv.fill"
        case .mac: return "desktopcomputer"
        }
    }

    var body: some View {
        Group {
            SettingsGroup(rows: [
                AnyView(
                    NavigationLink { ViewingProfileSwitcherView(store: profiles) } label: {
                        SettingsRow(icon: "person.2.circle", color: Theme.Colors.iconSilver, title: "Viewing Profiles",
                                    detail: profiles.activeProfile.name)
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(
                    NavigationLink { HomeCustomizeView() } label: {
                        SettingsRow(icon: "rectangle.3.group", color: Theme.Colors.iconGraphite,
                                    title: "Catalogs", detail: "Order, Top Row and layout")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(
                    NavigationLink { AppearanceSettingsView() } label: {
                        SettingsRow(icon: "paintbrush", color: Theme.Colors.iconSilver,
                                    title: "Appearance", detail: "Posters, sidebar and focus")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
            ])
            SettingsGroup(header: "Home", rows: homeRows)
            #if os(tvOS)
            if !settings.guestMode && profiles.profiles.count == 1 && !profiles.activeProfile.isKidsProfile {
                SettingsGroup(header: "Apple TV Home Screen", rows: [
                    AnyView(SettingsToggleRow(icon: "appletv.fill", color: Theme.Colors.iconSilver,
                                              title: "Show Library Titles in Top Shelf", isOn: Binding(
                                                get: { topShelfOptedInProfile == profiles.activeProfile.id.uuidString },
                                                set: { enabled in
                                                    if enabled {
                                                        topShelfOptedInProfile = profiles.activeProfile.id.uuidString
                                                        env.library.writeWidgetSnapshot()
                                                    } else {
                                                        TopShelfStorage.disable()
                                                    }
                                                }
                                              ))),
                    AnyView(Text("Anyone using this Apple TV can see Continue Watching and Recently Added titles on its Home Screen. Guest Mode or adding a profile turns this off.")
                        .foregroundStyle(Theme.Colors.textSecondary)),
                ])
            }
            #endif
            SettingsGroup(rows: [
                AnyView(SettingsRow(icon: platformSymbol, color: Theme.Colors.iconGraphite, title: "This Device",
                                    detail: PlatformCapabilities.platform.displayName, showsChevron: false)),
            ])
        }
        #if os(iOS) || os(macOS)
        .onChange(of: profiles.spoilerSafeEpisodes) { _, enabled in
            if enabled { NovaEpisodeCalendar.shared.redactOwnedUnwatchedEvents(library: env.library) }
        }
        #endif
    }

    private var homeRows: [AnyView] {
        var rows: [AnyView] = [
            AnyView(SettingsToggleRow(icon: "rectangle.on.rectangle.angled", color: Theme.Colors.iconRed,
                                      title: "Auto-Advance Featured", isOn: experienceBinding(\.autoAdvanceHero))),
        ]
        #if os(iOS)
        rows.append(AnyView(SettingsToggleRow(icon: "square.grid.2x2", color: Theme.Colors.iconGraphite,
                                              title: "Quick Access Row", isOn: experienceBinding(\.showQuickAccess))))
        rows.append(AnyView(SettingsToggleRow(icon: "point.3.connected.trianglepath.dotted", color: Theme.Colors.iconSilver,
                                              title: "Source Health on Home", isOn: experienceBinding(\.showSourceHub))))
        rows.append(AnyView(SettingsToggleRow(icon: "sparkles.rectangle.stack", color: Theme.Colors.iconRed,
                                              title: "Smart Collections", isOn: experienceBinding(\.showSmartCollections))))
        #endif
        rows.append(AnyView(SettingsToggleRow(icon: "clock.arrow.circlepath", color: Theme.Colors.iconRed,
                                              title: "Watch History Rail", isOn: experienceBinding(\.showWatchHistory))))
        rows.append(AnyView(SettingsToggleRow(icon: "wand.and.stars", color: Theme.Colors.iconRed,
                                              title: "Because You Watched", isOn: experienceBinding(\.showBecauseYouWatched))))
        rows.append(AnyView(SettingsToggleRow(icon: "figure.walk.motion", color: Theme.Colors.iconSilver,
                                              title: "Reduce Artwork Motion", isOn: experienceBinding(\.reduceArtworkMotion))))
        rows.append(AnyView(SettingsToggleRow(icon: "eye.slash", color: Theme.Colors.iconSilver,
                                              title: "Hide Unwatched Episode Details",
                                              isOn: $profiles.spoilerSafeEpisodes)))
        return rows
    }
}

// MARK: - Library

struct LibrarySettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var library: LibraryStore
    @State private var confirmClearLibrary = false
    @State private var confirmClearHistory = false
    @State private var clearingLibrary = false
    @State private var clearLibraryError: String?

    private var duplicateCountDetail: String {
        let n = library.duplicateGroups().count
        return n == 0 ? "None found" : "\(n) to review"
    }

    var body: some View {
        Group {
            SettingsGroup(rows: [
                AnyView(
                    NavigationLink { MediaServersView() } label: {
                        SettingsRow(icon: "play.tv", color: Theme.Colors.accent,
                                    title: "Media Servers", detail: "Jellyfin, Plex & Emby")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(
                    NavigationLink { SonarrView() } label: {
                        SettingsRow(icon: "calendar.badge.clock", color: Theme.Colors.iconSilver,
                                    title: "Sonarr", detail: "Upcoming, missing & queue")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(
                    NavigationLink { LibraryHealthView() } label: {
                        SettingsRow(icon: "checkmark.seal", color: Theme.Colors.iconSilver, title: "Library Health",
                                    detail: duplicateCountDetail)
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(
                    NavigationLink { LibraryEnrichView() } label: {
                        SettingsRow(icon: "wand.and.stars", color: Theme.Colors.iconRed, title: "Clean Up Library (AI)")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
            ])
            SettingsGroup(rows: safeModeRows)
            SettingsGroup(rows: [
                AnyView(
                    Button { confirmClearHistory = true } label: {
                        SettingsRow(icon: "clock.arrow.circlepath", color: Theme.Colors.iconRed,
                                    title: "Clear Watch History", showsChevron: false, tint: Theme.Colors.warning)
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(
                    Button { confirmClearLibrary = true } label: {
                        SettingsRow(icon: "trash", color: Theme.Colors.iconRed, title: "Clear Library",
                                    showsChevron: false, tint: Theme.Colors.error)
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
            ])
        }
        .alert("Clear entire library?", isPresented: $confirmClearLibrary) {
            Button("Clear", role: .destructive) {
                guard !clearingLibrary else { return }
                clearingLibrary = true
                Task {
                    if await WatchNightStore.shared.deleteAllLocalData() { library.clearAll() }
                    else { clearLibraryError = WatchNightStore.shared.error ?? "Watch Night data could not be removed. Your library was kept." }
                    clearingLibrary = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all saved items, this device’s Watch Night plans, and private viewing notes. Your sources and credentials stay.")
        }
        .disabled(clearingLibrary)
        .alert("Library could not be cleared", isPresented: Binding(get: { clearLibraryError != nil }, set: { if !$0 { clearLibraryError = nil } })) {
            Button("OK") { clearLibraryError = nil }
        } message: { Text(clearLibraryError ?? "") }
        .alert("Clear watch history?", isPresented: $confirmClearHistory) {
            Button("Clear", role: .destructive) { library.clearWatchHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This resets resume points and Continue Watching.")
        }
    }

    private var safeModeRows: [AnyView] {
        var rows: [AnyView] = [
            AnyView(SettingsToggleRow(icon: "exclamationmark.shield", color: Theme.Colors.iconRed,
                                      title: "Safe Mode", isOn: $settings.safeMode)),
        ]
        if settings.safeMode {
            rows.append(AnyView(SettingsNote("Safe Mode is on. Addons, AI search, and external sources are disabled so the app loads quickly. Turn it off once things are stable.",
                                             tint: Theme.Colors.warning)))
        }
        return rows
    }
}

// MARK: - Advanced

struct AdvancedSettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Group {
            SettingsGroup(rows: advancedRows)
        }
    }

    private var advancedRows: [AnyView] {
        var rows: [AnyView] = [
            AnyView(
                NavigationLink { GuestModeView() } label: {
                    SettingsRow(icon: "person.2", color: Theme.Colors.iconGraphite, title: "Guest Mode",
                                detail: settings.guestMode ? "On" : "Off")
                }.buttonStyle(SettingsRowButtonStyle())
            ),
        ]
        if !settings.guestMode {
            rows.append(AnyView(
                NavigationLink { DebugReportView() } label: {
                    SettingsRow(icon: "ladybug", color: Theme.Colors.iconRed, title: "Debug Report", detail: "Export")
                }.buttonStyle(SettingsRowButtonStyle())
            ))
        }
        return rows
    }
}

// MARK: - Privacy & Legal

struct PrivacyLegalSettingsContent: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Group {
            SettingsGroup(rows: [
                AnyView(
                    NavigationLink {
                        WhatsNewView(note: WhatsNewTracker.shared.currentNote) {}
                    } label: {
                        SettingsRow(icon: "sparkles", color: Theme.Colors.iconSilver, title: "What's New",
                                    detail: "v\(WhatsNewTracker.shared.currentVersion)")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
                AnyView(SettingsToggleRow(icon: "checkmark.shield", color: Theme.Colors.iconSilver,
                                          title: "Require Legal Confirmation",
                                          isOn: $settings.requireLegalConfirmation)),
                AnyView(
                    NavigationLink { PrivacyLegalView() } label: {
                        SettingsRow(icon: "hand.raised", color: Theme.Colors.iconGraphite, title: "Privacy & Legal Info")
                    }.buttonStyle(SettingsRowButtonStyle())
                ),
            ])
        }
    }
}
