//
//  StreamPickerView.swift
//  Nova
//
//  Presents the ranked streams for a movie or episode. The user picks one (or
//  auto-select picks the best), Nova resolves it to a playable URL, and hands off
//  to the player. Shows quality, size, seeders, source, and a cached badge.
//

import SwiftUI

struct StreamPickerView: View {
    let catalog: CatalogItem
    let episode: EpisodeInfo?
    /// When true, the auto-select shortcut is skipped and the list is always shown,
    /// even if the user has auto-select enabled (used by the "Choose Stream" button).
    var forceManual: Bool = false

    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var network = NetworkConditionMonitor.shared
    @ObservedObject private var ruleStore = StreamRuleStore.shared
    @AppStorage(StreamRowDetail.storageKey) private var rowDetailsRaw = StreamRowDetail.defaultValue

    @State private var streams: [StreamOption] = []
    @State private var deadStreamIDs: Set<String> = []
    @State private var autoFailingOver = false
    /// The most informative failure seen during one fail-over run. The last
    /// source tried is often the least relevant (e.g. a link-less entry).
    @State private var bestFailure: String?
    @State private var lastPlayedStream: StreamOption?
    @State private var state: ViewState = .loading
    @State private var resolvingStreamID: String?
    @State private var playable: MediaItem?
    @State private var showAddonsSetup = false
    @State private var addonProgress: [UUID: AddonStreamProgress] = [:]
    @State private var loadTask: Task<Void, Never>?
    @State private var resolutionTask: Task<Void, Never>?
    @State private var availabilityTask: Task<Void, Never>?
    @State private var loadGeneration = UUID()
    @State private var resolutionGeneration = UUID()
    @State private var isSearching = false
    @State private var loadedContentKey: String?
    @State private var userChoseSource = false

    // Result filters.
    @State private var minQuality: StreamQuality? = nil      // nil = any
    @State private var selectedSource: String? = nil         // nil = all addons
    @State private var maxSizeGB: Double? = nil              // nil = any
    @State private var cachedOnly = UserDefaults.standard.bool(forKey: PrefKey.streamsCachedOnly)
    @State private var showFilters = false

    // Smart (natural-language) filter, e.g. "cached 1080p under 8GB english".
    @State private var smartFilterText = ""
    @State private var smartFilter = ParsedStreamFilter()

    // Group the list by source kind (Cloud, Torrent, SMB, Direct, Addon).
    @State private var groupBySource = true

    enum ViewState: Equatable { case loading, loaded, empty, error(String) }

    private var epRef: EpisodeRef? {
        episode.map { EpisodeRef(season: $0.season, number: $0.number, episodeTitle: $0.title) }
    }

    var body: some View {
        ZStack {
            Theme.Colors.appBackground.ignoresSafeArea()

            switch state {
            case .loading:
                loadingContent
            case .empty:
                EmptyStateView(
                    systemImage: emptyIcon,
                    title: emptyTitle,
                    message: emptyMessage,
                    actionTitle: emptyActionTitle,
                    action: emptyAction
                )
            case .error(let m):
                ScrollView {
                    ErrorStateView(message: m, onRetry: startLoading, onBack: { cancelWork(); dismiss() })
                }
            case .loaded:
                content
            }
        }
        .novaFullScreenCover(item: $playable) { item in
            // Present the player as a full-screen cover so no tab bar, sidebar,
            // or mini-bar remains visible during playback on any platform.
            NavigationStack {
                PlayerView(item: item, series: catalog.isSeries ? catalog : nil, onStreamExpired: {
                    // The stream the player was using died. Mark it and auto-play the next.
                    if let dead = lastPlayedStream { markDead(dead) }
                    if let next = nextCandidate() {
                        startPlayback(next)
                    } else {
                        state = .error("All available sources have failed. Retry to check them again, or choose another title.")
                    }
                })
            }
        }
        .navigationDestination(isPresented: $showAddonsSetup) {
            AddonsView()
        }
        .task(id: contentKey) {
            // Returning from playback must not immediately auto-play the title again.
            if loadedContentKey != contentKey || (state == .loading && !isSearching) {
                loadedContentKey = contentKey
                startLoading()
            }
        }
        .onDisappear { cancelWork() }
        .onChange(of: showAddonsSetup) { _, showing in if !showing { startLoading() } }
        .onChange(of: cachedOnly) { _, value in
            UserDefaults.standard.set(value, forKey: PrefKey.streamsCachedOnly)
        }
    }

    private var titleLine: String {
        if let episode { return "\(catalog.title) · \(episode.label)" }
        return catalog.title
    }

    private var contentKey: String {
        "\(catalog.contentID.stableKey)|\(epRef?.season ?? 0)|\(epRef?.number ?? 0)"
    }

    private var loadingMessage: String {
        let total = max(env.addonStore.streamAddons.count, addonProgress.count)
        let finished = addonProgress.values.filter { $0.phase != .started }.count
        return total > 0 ? "Checking sources · \(finished) of \(total)" : "Finding streams…"
    }

    private var loadingContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack(alignment: .center, spacing: Theme.Spacing.md) {
                    PosterImage(url: catalog.posterURL,
                                width: Theme.scaled(124, min: 64),
                                height: Theme.scaled(186, min: 96), title: catalog.title)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Finding streams")
                            .font(.appFont(15, weight: .semibold))
                            .foregroundStyle(Theme.Colors.textSecondary)
                        Text(titleLine)
                            .font(Theme.Font.sectionTitle())
                            .foregroundStyle(Theme.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)

                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text(loadingMessage)
                        .font(.appFont(16))
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
                .padding(.vertical, Theme.Spacing.sm)

                addonProgressPanel

                Button("Cancel") { cancelWork(); dismiss() }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                    .padding(.top, Theme.Spacing.sm)
            }
            .frame(maxWidth: Theme.contentMaxWidth(980), alignment: .leading)
            .padding(Theme.Spacing.edge)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    /// The cause of an empty result drives the icon, message, and suggested action.
    private enum EmptyCause { case safeMode, noAddons, noResults }
    private var emptyCause: EmptyCause {
        if SafeMode.isOn { return .safeMode }
        if env.addonStore.streamAddons.isEmpty { return .noAddons }
        return .noResults
    }

    private var emptyIcon: String {
        switch emptyCause {
        case .safeMode:  return "exclamationmark.shield"
        case .noAddons:  return "puzzlepiece.extension"
        case .noResults: return "magnifyingglass"
        }
    }

    private var emptyTitle: String {
        switch emptyCause {
        case .safeMode:  return "Safe Mode is on"
        case .noAddons:  return "No stream sources yet"
        case .noResults: return "No streams found"
        }
    }

    private var emptyMessage: String {
        switch emptyCause {
        case .safeMode:
            return "Addons are disabled while Safe Mode is on, so no streams can be found. Turn off Safe Mode to use your addons again."
        case .noAddons:
            return "Install a stream addon to find streams for this title. AIOStreams and Comet are supported."
        case .noResults:
            return "No addon returned a stream for this title. Try a different quality, or check that your addons are working."
        }
    }

    private var emptyActionTitle: String? {
        switch emptyCause {
        case .safeMode:  return "Turn Off Safe Mode"
        case .noAddons:  return "Set Up Addons"
        case .noResults: return "Check Addons"
        }
    }

    private var emptyAction: (() -> Void)? {
        switch emptyCause {
        case .safeMode:
            return { settings.safeMode = false; startLoading() }
        case .noAddons, .noResults:
            return { showAddonsSetup = true }
        }
    }

    /// A one-tap minimum-quality chip. Any clears the minimum quality.
    private func qualityChip(_ quality: StreamQuality?, label: String) -> some View {
        let isActive = minQuality == quality
        return Button {
            withAnimation { minQuality = quality }
        } label: {
            HStack(spacing: 6) {
                if isActive { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(label)
            }
            .font(.appFont(16, weight: .semibold))
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, 7)
        }
        .buttonStyle(NovaChipButtonStyle(selected: isActive, providesSurface: true))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityLabel(quality == nil ? "Any quality" : "Minimum quality \(label)")
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                Text(titleLine)
                    .font(Theme.Font.screenTitle())
                    .screenTitleStyle()
                    .foregroundStyle(Theme.Colors.textPrimary)

                (dynamicTypeSize.isAccessibilitySize || Theme.isCompact
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.sm))
                    : AnyLayout(HStackLayout(spacing: Theme.Spacing.sm))) {
                    Text(filterSummary)
                        .font(.appFont(20))
                        .foregroundStyle(Theme.Colors.textSecondary)
                    Spacer()
                    Button { withAnimation { groupBySource.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: groupBySource ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                            Text("Group")
                            if groupBySource { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                        .font(.appFont(18, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    .buttonStyle(NovaChipButtonStyle(selected: groupBySource, providesSurface: true))
                    .accessibilityLabel("Group sources")
                    .accessibilityValue(groupBySource ? "Grouped by source" : "Ranked list")
                    Button { withAnimation { showFilters.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "line.3.horizontal.decrease.circle\(anyFilterActive ? ".fill" : "")")
                            Text(anyFilterActive ? "Filters On" : "Filters")
                            Image(systemName: showFilters ? "chevron.up" : "chevron.down")
                                .accessibilityHidden(true)
                        }
                        .font(.appFont(18, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    .buttonStyle(NovaChipButtonStyle(selected: showFilters, providesSurface: true))
                    .accessibilityLabel("Source filters")
                    .accessibilityValue((showFilters ? "Expanded" : "Collapsed") + (anyFilterActive ? ", filters applied" : ", no filters applied"))
                }

                if showFilters { filterBar }

                // Quick quality chips: one-tap minimum-quality filtering without
                // opening the full filter sheet. "Any" clears it.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.sm) {
                        qualityChip(nil, label: "Any")
                        ForEach([StreamQuality.uhd4k, .fhd1080, .hd720], id: \.self) { q in
                            qualityChip(q, label: "\(q.rawValue)+")
                        }
                        Button {
                            withAnimation { cachedOnly.toggle() }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: cachedOnly ? "bolt.fill" : "bolt")
                                Text("Cached")
                                if cachedOnly { Image(systemName: "checkmark").accessibilityHidden(true) }
                            }
                            .font(.appFont(16, weight: .semibold))
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, 7)
                        }
                        .buttonStyle(NovaChipButtonStyle(selected: cachedOnly, providesSurface: true))
                        .accessibilityLabel("Cached sources only")
                        .accessibilityValue(cachedOnly ? "On" : "Off")
                        .accessibilityAddTraits(cachedOnly ? .isSelected : [])
                    }
                }

                networkBanner

                addonProgressPanel

                if resolvingStreamID != nil {
                    Button("Cancel Opening Source") {
                        resolutionTask?.cancel()
                        resolutionGeneration = UUID()
                        resolvingStreamID = nil
                        autoFailingOver = false
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                }

                if groupBySource {
                    ForEach(groupedStreams, id: \.0) { group in
                        sourceGroupHeader(group.0, count: group.1.count)
                        ForEach(group.1) { stream in
                            streamRow(stream, labels: streamLabels[stream.id] ?? [])
                        }
                    }
                } else {
                    ForEach(streamsPreviousFirst) { stream in
                        streamRow(stream, labels: streamLabels[stream.id] ?? [])
                    }
                }

                if filteredStreams.isEmpty {
                    EmptyStateView(systemImage: "line.3.horizontal.decrease.circle", title: "No matching sources",
                        message: isSearching ? "More sources are still being checked. You can also clear your filters." : "Your quality, source, size, or smart filters hide the available streams.",
                        actionTitle: anyFilterActive ? "Clear All Filters" : "Retry Sources",
                        actionSystemImage: "arrow.counterclockwise",
                        action: anyFilterActive ? resetFilters : startLoading)
                }
            }
            .padding(Theme.Spacing.edge)
            .frame(maxWidth: Theme.contentMaxWidth(1200), alignment: .leading)
        }
    }

    // MARK: - Filtering

    /// Streams after applying the active filters, preserving rank order. Combines the
    /// chip filters with any active smart (natural-language) filter.
    /// Streams after chip, smart and rule filters. Rule-hidden streams drop out
    /// unless every remaining stream is hidden, so the list is never emptied by rules.
    private var filteredStreams: [StreamOption] {
        let engine = ruleStore.engine
        let candidates = chipFilteredStreams
        guard !engine.isEmpty else { return candidates }
        let visible = candidates.filter { !engine.isHidden($0) }
        return visible.isEmpty ? candidates : visible
    }

    private var chipFilteredStreams: [StreamOption] {
        streams.filter { s in
            // Streams that already failed to resolve this session are excluded.
            if deadStreamIDs.contains(s.id) { return false }
            // Chip filters.
            if let minQuality, s.quality.rank < minQuality.rank { return false }
            if let selectedSource, s.addonName != selectedSource { return false }
            if cachedOnly, !s.isCached { return false }
            if let maxSizeGB, let bytes = s.sizeBytes {
                if Double(bytes) > maxSizeGB * 1_073_741_824 { return false }
            }
            // Smart filter (natural language).
            if let q = smartFilter.minQuality, s.quality.rank < q.rank { return false }
            if smartFilter.cachedOnly, !s.isCached { return false }
            if let gb = smartFilter.maxSizeGB, let bytes = s.sizeBytes {
                if Double(bytes) > gb * 1_073_741_824 { return false }
            }
            if let lang = smartFilter.language,
               !s.languages.contains(where: { $0.uppercased() == lang }) { return false }
            if smartFilter.codecPreferred, s.videoCodec == .avc || s.videoCodec == .unknown { return false }
            if smartFilter.hdrOnly, s.hdr.rank == 0 { return false }
            return true
        }
    }

    /// filteredStreams with the previously-used stream pulled to the front, for the
    /// flat (ungrouped) list. Grouped mode gets its own "Continue" section instead.
    private var streamsPreviousFirst: [StreamOption] {
        guard let prevID = previousEntry?.stream.id,
              let idx = filteredStreams.firstIndex(where: { $0.id == prevID }) else {
            return filteredStreams
        }
        var list = filteredStreams
        let prev = list.remove(at: idx)
        list.insert(prev, at: 0)
        return list
    }

    /// "Best Match" superlative labels (Best Overall, Fastest Start, etc.), computed
    /// across the full stream set using the user's preferences and keyed by stream id.
    private var streamLabels: [String: [StreamRanker.StreamLabel]] {
        StreamRanker.labels(for: streams, preferences: settings.streamPreferences)
    }

    /// Streams grouped by source kind, in a sensible order (Cloud, Torrent, SMB,
    /// Direct, then anything else), preserving rank order within each group. Returns
    /// pairs of (group title, streams).
    private var groupedStreams: [(String, [StreamOption])] {
        let order: [SourceKind] = [.cloud, .torrent, .localSMB, .directURL, .liveTV, .unknown]
        var result: [(String, [StreamOption])] = []
        // Continue: the exact stream last used for this title, surfaced at the very
        // top as a one-tap resume.
        if let prevID = previousEntry?.stream.id,
           let prev = filteredStreams.first(where: { $0.id == prevID }) {
            result.append(("Continue where you left off", [prev]))
        }
        // Recommended: the top few streams overall (already rank-sorted in
        // filteredStreams), surfaced first so the best pick is immediate.
        let recommended = Array(filteredStreams.prefix(3)).filter { $0.id != previousEntry?.stream.id }
        if !recommended.isEmpty {
            result.append(("Recommended", recommended))
        }
        // Each source has one focus target, even when promoted to Continue/Recommended.
        let promoted = Set(result.flatMap { $0.1.map(\.id) })
        let grouped = Dictionary(grouping: filteredStreams.filter { !promoted.contains($0.id) }, by: { $0.sourceKind })
        result += order.compactMap { kind in
            guard let items = grouped[kind], !items.isEmpty else { return nil }
            return (sourceGroupTitle(kind), items)
        }
        return result
    }

    private func sourceGroupTitle(_ kind: SourceKind) -> String {
        switch kind {
        case .cloud:     return "Cloud / Debrid"
        case .torrent:   return "Torrents"
        case .localSMB:  return "Local SMB"
        case .directURL: return "Direct URLs"
        case .liveTV:    return "Live TV"
        case .unknown:   return "Other"
        }
    }

    private func sourceGroupHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.appFont(20, weight: .bold))
                .foregroundStyle(Theme.Colors.textPrimary)
            Text("\(count)")
                .font(.appFont(15, weight: .semibold))
                .foregroundStyle(Theme.Colors.textTertiary)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Color.white.opacity(0.08), in: Capsule())
            Spacer()
        }
        .padding(.top, Theme.Spacing.md)
    }

    private var availableSources: [String] {
        Array(Set(streams.map(\.addonName))).sorted()
    }

    private var anyFilterActive: Bool {
        minQuality != nil || selectedSource != nil || maxSizeGB != nil || cachedOnly
            || !smartFilter.isEmpty
    }

    private var filterSummary: String {
        let n = filteredStreams.count
        let total = streams.count
        return n == total ? "\(total) streams" : "\(n) of \(total) streams"
    }

    /// Advisory banner when the network looks limited (cellular / metered / Low Data),
    /// suggesting Bandwidth Saver. One-tap enables it; the app then prefers smaller,
    /// cached streams.
    @ViewBuilder
    private var networkBanner: some View {
        if let reason = network.suggestionReason, !settings.bandwidthSaver {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bandwidth Saver suggested")
                        .font(.appFont(16, weight: .semibold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text("\(reason). Prefer smaller, cached streams to avoid heavy data use.")
                        .font(.appFont(14))
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer()
                Button("Enable") { settings.bandwidthSaver = true }
                    .font(.appFont(15, weight: .semibold))
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
            }
            .padding(Theme.Spacing.md)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            // Smart (natural-language) filter.
            VStack(alignment: .leading, spacing: 6) {
                Text("Smart Filter")
                    .font(.appFont(16, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textSecondary)
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Theme.Colors.accent)
                    TextField("e.g. cached 1080p under 8GB english", text: $smartFilterText)
                        .font(.appFont(18))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        #endif
                        .onSubmit { smartFilter = StreamFilterParser.parse(smartFilterText) }
                    if !smartFilterText.isEmpty {
                        Button {
                            smartFilterText = ""
                            smartFilter = ParsedStreamFilter()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(NovaIconButtonStyle())
                        // Accessibility: icon-only clear button needs a spoken name.
                        .accessibilityLabel("Clear smart filter")
                    }
                }
                .padding(Theme.Spacing.sm)
                .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
                // Re-parse as the user types so the list updates live.
                .onChange(of: smartFilterText) { _, new in
                    smartFilter = StreamFilterParser.parse(new)
                }
            }

            // Quality.
            filterGroup("Minimum Quality") {
                chip("Any", active: minQuality == nil) { minQuality = nil }
                ForEach([StreamQuality.uhd4k, .fhd1080, .hd720, .sd480], id: \.self) { q in
                    chip(q.rawValue, active: minQuality == q) { minQuality = q }
                }
            }
            // Source.
            if availableSources.count > 1 {
                filterGroup("Source") {
                    chip("All", active: selectedSource == nil) { selectedSource = nil }
                    ForEach(availableSources, id: \.self) { src in
                        chip(src, active: selectedSource == src) { selectedSource = src }
                    }
                }
            }
            // Max size.
            filterGroup("Max Size") {
                chip("Any", active: maxSizeGB == nil) { maxSizeGB = nil }
                ForEach([2.0, 5.0, 10.0, 20.0], id: \.self) { gb in
                    chip("\(Int(gb)) GB", active: maxSizeGB == gb) { maxSizeGB = gb }
                }
            }
            // Cached only.
            chip("Instant (cached) only", active: cachedOnly) { cachedOnly.toggle() }

            if anyFilterActive {
                Button("Clear filters", action: resetFilters)
                .font(.appFont(17, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                .padding(.top, 4)
            }
        }
        .padding(Theme.Spacing.md)
        .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
    }

    private func filterGroup<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.appFont(16, weight: .semibold))
                .foregroundStyle(Theme.Colors.textTertiary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], alignment: .leading, spacing: 8) { content() }
        }
    }

    private func chip(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if active { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(label)
            }
            .font(.appFont(17, weight: .semibold))
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .buttonStyle(NovaChipButtonStyle(selected: active, providesSurface: true))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// The remembered stream entry for this movie/episode, if any.
    private var previousEntry: StreamHistoryEntry? {
        StreamHistoryStore.shared.entry(catalogKey: catalog.contentID.stableKey, episode: epRef)
    }

    /// A pill marking the stream the user last played, with a relative "Used … ago".
    private func previousUsedBadge(_ date: Date) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "clock.arrow.circlepath")
            Text(StreamHistoryStore.usedAgoText(date))
        }
        .font(.appFont(13, weight: .semibold))
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
    }

    /// One user-ordered metadata item on a stream row (see StreamRowDetail).
    @ViewBuilder
    private func rowDetail(_ detail: StreamRowDetail, for stream: StreamOption) -> some View {
        switch detail {
        case .addon: Label(stream.addonName, systemImage: "puzzlepiece.extension")
        case .size: if let size = stream.sizeDisplay { Text(size) }
        case .seeders: if let seeders = stream.seeders { Label("\(seeders)", systemImage: "arrow.up.circle") }
        case .codec: if stream.videoCodec != .unknown { Text(stream.videoCodec.rawValue) }
        case .audio: if let ch = stream.audioChannels { Text(ch) }
        case .language: if let lang = stream.languages.first { Text(lang) }
        }
    }

    private func streamRow(_ stream: StreamOption, labels: [StreamRanker.StreamLabel]) -> some View {
        Button { startPlayback(stream) } label: {
            (dynamicTypeSize.isAccessibilitySize || Theme.isCompact
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.md))
                : AnyLayout(HStackLayout(spacing: Theme.Spacing.md))) {
                // Neutral quality label inherits the focused control's contrast.
                Text(stream.quality.rawValue)
                    .font(.appFont(18, weight: .bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .foregroundStyle(.primary)
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Source: \(stream.addonName) · \(expectedPlayer(for: stream)) · Subtitles unknown until playback")
                        .font(.appFont(13))
                        .foregroundStyle(Theme.Colors.textSecondary)
                    // "Previously used" marker: if this is the exact stream the user
                    // last played for this title, show when — e.g. "Used 6 hrs ago".
                    if let entry = previousEntry, entry.stream.id == stream.id {
                        previousUsedBadge(entry.lastUsed)
                    }
                    // Best-match labels (Best Overall, Fastest Start, etc.). Uses a
                    // wrapping layout so multiple labels flow onto new lines instead of
                    // being squeezed into vertical text.
                    if !labels.isEmpty {
                        WrapFlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(labels, id: \.rawValue) { label in
                                matchLabel(label)
                            }
                        }
                    }
                    // User stream rule tags, in rule order.
                    let ruleTags = ruleStore.engine.matches(stream)
                    if !ruleTags.isEmpty {
                        WrapFlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(ruleTags) { StreamRuleTagChip(rule: $0) }
                        }
                    }
                    // Playback confidence: an instant plain-language read.
                    confidenceBadge(StreamRanker.confidence(stream))
                    // Cinematic quality marks (boxd vibe) over Nova's parsed signals.
                    StreamQualityChips(stream: stream)
                    Text(stream.rawTitle)
                        .font(.appFont(20, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    // "Why this stream?" — a plain-language reason line for the top pick.
                    if labels.contains(.bestOverall) {
                        let reasons = StreamRanker.explain(stream, preferences: settings.streamPreferences)
                        Text("Why: " + reasons.prefix(4).joined(separator: " · "))
                            .font(.appFont(14))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                    // Source health badges (Cached, Fast, 4K, HDR, Dolby, Low Seed
                    // Risk, Local SMB, Cloud), parsed from the stream's title.
                    if !stream.badges.isEmpty {
                        #if os(tvOS)
                        FlowLayout(spacing: 6) {
                            ForEach(stream.badges) { badge in
                                Label(badge.label, systemImage: badge.systemImage)
                                    .font(.appFont(13, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                            }
                        }
                        #else
                        FlowBadges(badges: stream.badges)
                        #endif
                    }
                    WrapFlowLayout(spacing: Theme.Spacing.sm, lineSpacing: 6) {
                        ForEach(StreamRowDetail.decode(rowDetailsRaw)) { detail in
                            rowDetail(detail, for: stream)
                        }
                    }
                    .font(.appFont(15))
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !dynamicTypeSize.isAccessibilitySize && !Theme.isCompact { Spacer() }
                if resolvingStreamID == stream.id {
                    VStack(spacing: 4) {
                        ProgressView().tint(.primary)
                        Text(autoFailingOver ? "Trying next" : "Opening")
                            .font(.appFont(12, weight: .semibold))
                    }
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.appFont(30))
                        .foregroundStyle(.primary)
                }
            }
            .padding(.vertical, Theme.Spacing.sm)
            .frame(minHeight: Theme.minTouchTarget)
        }
        .novaRowStyle()
        .disabled(resolvingStreamID != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Play \(stream.rawTitle)")
        .accessibilityValue([stream.quality.rawValue, stream.addonName, stream.isCached ? "Cached" : "Not verified cached", stream.sizeDisplay ?? "Size unknown", StreamRanker.confidence(stream).rawValue].joined(separator: ", "))
        .accessibilityHint("Opens this source. Nova tries another source if it cannot play.")
    }

    private func expectedPlayer(for stream: StreamOption) -> String {
        guard let url = stream.url else { return "Player route unknown until link resolution" }
        let preview = MediaItem(title: catalog.title, sourceType: .directURL, playbackURL: url)
        let name = PlaybackEngineRouter.shouldUseVLC(for: preview, preference: settings.builtInPlayer) ? "VLC" : "Apple Player"
        return "Expected \(name) for listed URL; route can change after resolution"
    }

    /// A single "Best Match" badge. Positive labels use the accent; the low-seeders
    /// warning uses a cautionary orange.
    private func matchLabel(_ label: StreamRanker.StreamLabel) -> some View {
        HStack(spacing: 4) {
            Image(systemName: label.systemImage)
            Text(label.rawValue)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.appFont(13, weight: .bold))
        .padding(.horizontal, 8).padding(.vertical, 3)
        #if os(tvOS)
        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        .foregroundStyle(.primary)
        #else
        .background((label.isWarning ? Color.orange : Theme.Colors.accent).opacity(0.18),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        .foregroundStyle(label.isWarning ? Color.orange : Theme.Colors.accent)
        #endif
    }

    private func confidenceBadge(_ c: StreamRanker.PlaybackConfidence) -> some View {
        let color: Color
        switch c {
        case .readyToPlay:      color = Theme.Colors.success
        case .likelyCompatible: color = Theme.Colors.accent
        case .mayNeedVLC:       color = Color.orange
        case .slowSource:       color = Color.orange
        case .lowConfidence:    color = Theme.Colors.textTertiary
        }
        return HStack(spacing: 5) {
            Image(systemName: c.systemImage)
            Text(c.rawValue)
        }
        .font(.appFont(14, weight: .semibold))
        #if os(tvOS)
        .foregroundStyle(.primary)
        #else
        .foregroundStyle(color)
        #endif
    }

    @ViewBuilder
    private var addonProgressPanel: some View {
        if !addonProgress.isEmpty {
            let finished = addonProgress.values.filter { $0.phase != .started }.count
            let total = isSearching ? max(env.addonStore.streamAddons.count, addonProgress.count) : addonProgress.count
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack {
                    Text("Sources · \(finished) of \(total)")
                        .font(.appFont(16, weight: .bold))
                        .foregroundStyle(Theme.Colors.textSecondary)
                    Spacer()
                    if !isSearching {
                        Button("Refresh Sources", action: startLoading)
                            .font(.appFont(15, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                            .disabled(isSearching || resolvingStreamID != nil)
                    }
                }
                ProgressView(value: Double(finished), total: Double(max(total, 1)))
                    .tint(Theme.Colors.accent)
                    .accessibilityLabel("Sources checked")
                    .accessibilityValue("\(finished) of \(total)")
                ForEach(addonProgress.values.sorted(by: { $0.addonName < $1.addonName }), id: \.addonID) { progress in
                    ViewThatFits(in: .horizontal) {
                        if !dynamicTypeSize.isAccessibilitySize {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                sourceName(progress)
                                    .fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 8)
                                Text(progressStatus(progress))
                                    .fixedSize()
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            sourceName(progress)
                            Text(progressStatus(progress))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 24)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.appFont(14))
                    .foregroundStyle(Theme.Colors.textTertiary)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(Theme.scaled(20, min: 16))
            .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        }
    }

    private func sourceName(_ progress: AddonStreamProgress) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: progressIcon(progress.phase))
                .foregroundStyle(progressColor(progress.phase))
                .accessibilityHidden(true)
            Text(progress.addonName)
                .font(.appFont(15, weight: .semibold))
                .foregroundStyle(Theme.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progressStatus(_ progress: AddonStreamProgress) -> String {
        switch progress.phase {
        case .started:
            return "Searching…"
        case .succeeded:
            let count = progress.streams.count
            let result = count == 1 ? "1 stream" : "\(count) streams"
            if let latency = progress.latencyMS { return "\(result) · \(latency) ms" }
            return result
        case .failed:
            return progress.message.map { "Failed: \($0)" } ?? "Failed"
        case .circuitOpen:
            return progress.message.map { "Unavailable: \($0)" } ?? "Unavailable"
        }
    }

    private func progressIcon(_ phase: AddonStreamProgress.Phase) -> String {
        switch phase {
        case .started: return "hourglass"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .circuitOpen: return "pause.circle.fill"
        }
    }

    private func progressColor(_ phase: AddonStreamProgress.Phase) -> Color {
        switch phase {
        case .started: return Theme.Colors.warning
        case .succeeded: return Theme.Colors.success
        case .failed, .circuitOpen: return Theme.Colors.error
        }
    }

    // MARK: - Actions

    private func resetFilters() {
        minQuality = nil
        selectedSource = nil
        maxSizeGB = nil
        cachedOnly = false
        smartFilterText = ""
        smartFilter = ParsedStreamFilter()
    }

    private func cancelWork() {
        loadTask?.cancel()
        resolutionTask?.cancel()
        availabilityTask?.cancel()
        loadGeneration = UUID()
        resolutionGeneration = UUID()
        isSearching = false
        resolvingStreamID = nil
        autoFailingOver = false
    }

    private func startLoading() {
        cancelWork()
        let generation = loadGeneration
        deadStreamIDs.removeAll()
        userChoseSource = false
        loadTask = Task { await load(generation: generation) }
    }

    private func startPlayback(_ stream: StreamOption) {
        guard resolvingStreamID == nil else { return }
        userChoseSource = true
        let generation = UUID()
        resolutionGeneration = generation
        resolvingStreamID = stream.id
        bestFailure = nil
        resolutionTask = Task { await play(stream, generation: generation) }
    }

    private func load(generation: UUID) async {
        guard !Task.isCancelled, generation == loadGeneration else { return }
        isSearching = true
        defer { if generation == loadGeneration { isSearching = false } }
        state = .loading
        streams = []
        resolvingStreamID = nil
        autoFailingOver = false
        addonProgress = [:]
        // Progressive: show results as each addon responds. As soon as we have
        // any streams, flip to the loaded state so the user sees them building up.
        let found = await env.catalog.streamsProgressive(
            for: catalog.contentID,
            episode: epRef,
            preferredQuality: settings.preferredStreamQuality,
            onPartial: { partial in
                guard !Task.isCancelled, generation == loadGeneration else { return }
                self.streams = StreamRanker.dedupeByIdentity(partial).filter { !deadStreamIDs.contains($0.id) }
                if !partial.isEmpty, self.state == .loading {
                    self.state = .loaded
                }
            },
            onStatus: { progress in
                guard !Task.isCancelled, generation == loadGeneration else { return }
                self.addonProgress[progress.addonID] = progress
            }
        )
        guard !Task.isCancelled, generation == loadGeneration else { return }
        // Re-rank the complete set using the user's full streaming preferences so the
        // manual list order respects source, size, seeders, language, codec, HDR,
        // the source fallback chain, and the user's addon order.
        let prefs = settings.streamPreferences(addonOrder: env.addonStore.addons.map(\.name))
        streams = StreamRanker.rank(StreamRanker.dedupeByIdentity(found), preferences: prefs)
            .filter { !deadStreamIDs.contains($0.id) }
        if found.isEmpty { state = .empty; return }

        // Batch Real-Debrid instant-availability: one request marks every torrent
        // hash that is actually cached, instead of trusting addon labels alone.
        // Verification refines badges/ranking, but never delays auto-play.
        availabilityTask = Task { await refreshInstantAvailability(preferences: prefs, generation: generation) }

        // A user may already have chosen a progressive result. Never override that choice.
        guard resolvingStreamID == nil, playable == nil, !userChoseSource else { return }

        // Prefer the previously-used stream when resuming: if the user played a
        // specific source before and it's still in the results, reuse it instead of
        // re-running generic auto-select. Skipped when the user explicitly asked to
        // pick manually.
        if !forceManual,
           let previous = StreamHistoryStore.shared.entry(catalogKey: catalog.contentID.stableKey,
                                                          episode: epRef),
           let match = filteredStreams.first(where: { $0.id == previous.stream.id && (!settings.requireCachedStreams || $0.isCached) }) {
            state = .loaded
            startPlayback(match)
            return
        }

        // Auto-select path (skipped when the user explicitly chose to pick manually).
        if settings.autoSelectStream, !forceManual,
           let best = StreamRanker.autoSelect(filteredStreams,
                                              preferences: prefs,
                                              requireCached: settings.requireCachedStreams) {
            state = .loaded
            startPlayback(best)
        } else {
            state = .loaded
        }
    }

    private func play(_ stream: StreamOption, generation: UUID) async {
        guard !Task.isCancelled, generation == resolutionGeneration else { return }
        resolvingStreamID = stream.id
        defer { if generation == resolutionGeneration { resolvingStreamID = nil; autoFailingOver = false } }
        do {
            let item = try await env.catalog.makePlayable(
                stream: stream, catalog: catalog, episode: episode
            )
            guard !Task.isCancelled, generation == resolutionGeneration else { return }
            env.library.add(item)
            lastPlayedStream = stream
            // Remember this exact stream (and when) so Resume reuses it and the picker
            // can mark it "Used … ago".
            StreamHistoryStore.shared.record(stream,
                                             catalogKey: catalog.contentID.stableKey,
                                             episode: epRef)
            playable = item
        } catch {
            guard !Task.isCancelled, generation == resolutionGeneration else { return }
            // This stream failed to resolve — mark it dead, drop it from the list, and
            // automatically try the next best candidate. Only surface an error if
            // nothing is left to try.
            markDead(stream)
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if bestFailure == nil || (error as? StreamResolveError)?.isSpecific ?? true {
                bestFailure = message
            }
            if let next = nextCandidate() {
                autoFailingOver = true
                await play(next, generation: generation)
            } else {
                autoFailingOver = false
                state = .error(bestFailure ?? message)
            }
        }
    }

    /// One batched Real-Debrid check upgrades isCached on streams whose infohash is
    /// in the user's cloud, then re-ranks so cached copies float up.
    private func refreshInstantAvailability(preferences: StreamRanker.StreamPreferences, generation: UUID) async {
        guard KeychainStore.shared.realDebridToken != nil else { return }
        let hashes = Array(Set(streams.compactMap { $0.isCached ? nil : $0.infoHash?.lowercased() }))
        guard !hashes.isEmpty,
              let available = try? await env.realDebrid.instantAvailability(hashes: hashes),
              !available.isEmpty else { return }
        guard !Task.isCancelled, generation == loadGeneration else { return }
        var updated = streams
        for idx in updated.indices {
            if let hash = updated[idx].infoHash?.lowercased(), available.contains(hash) {
                updated[idx].isCached = true
                updated[idx].sourceKind = .cloud
            }
        }
        streams = StreamRanker.rank(updated, preferences: preferences)
    }

    /// Marks a stream dead so it is filtered out and never auto-selected again this
    /// session.
    private func markDead(_ stream: StreamOption) {
        deadStreamIDs.insert(stream.id)
        streams.removeAll { $0.id == stream.id }
    }

    /// The next best still-alive stream to try, honoring the current filters and
    /// preferring cached/instant sources first.
    private func nextCandidate() -> StreamOption? {
        filteredStreams.first { !deadStreamIDs.contains($0.id) && (!settings.requireCachedStreams || $0.isCached) }
    }
}

// MARK: - Stream quality chips (boxd vibe)
// At-a-glance quality marks (HDR / Dolby Vision / audio format / channels / codec)
// rendered as calm capsule chips over StreamOption's already-parsed signals.
struct StreamQualityChips: View {
    let stream: StreamOption

    private struct Mark: Identifiable {
        var id: String { label }
        let label: String
        let tint: Color
        let systemImage: String?
        let dolby: Bool
    }

    private var marks: [Mark] {
        var out: [Mark] = []
        switch stream.hdr {
        case .dolbyVision: out.append(Mark(label: "Dolby Vision", tint: Theme.Colors.markVision, systemImage: nil, dolby: true))
        case .hdr10Plus:   out.append(Mark(label: "HDR10+", tint: Theme.Colors.markHDR, systemImage: "sun.max.fill", dolby: false))
        case .hdr10, .hdr: out.append(Mark(label: "HDR", tint: Theme.Colors.markHDR, systemImage: "sun.max.fill", dolby: false))
        case .none: break
        }
        switch stream.audioFormat {
        case .atmos:  out.append(Mark(label: "Atmos", tint: Theme.Colors.markAudio, systemImage: nil, dolby: true))
        case .trueHD: out.append(Mark(label: "TrueHD", tint: Theme.Colors.markAudio, systemImage: "waveform", dolby: false))
        case .dtsHD:  out.append(Mark(label: "DTS-HD", tint: Theme.Colors.markAudio, systemImage: "waveform.path.ecg", dolby: false))
        case .dts:    out.append(Mark(label: "DTS", tint: Theme.Colors.markAudio, systemImage: "waveform.path.ecg", dolby: false))
        case .eac3:   out.append(Mark(label: "DD+", tint: Theme.Colors.markAudio, systemImage: "speaker.wave.3.fill", dolby: false))
        case .ac3:    out.append(Mark(label: "DD", tint: Theme.Colors.markAudio, systemImage: "speaker.wave.3.fill", dolby: false))
        case .aac:    out.append(Mark(label: "AAC", tint: Theme.Colors.markAudio, systemImage: "speaker.wave.2.fill", dolby: false))
        case .unknown: break
        }
        if let ch = stream.audioChannels, !ch.isEmpty {
            out.append(Mark(label: ch, tint: Theme.Colors.markAudio, systemImage: "hifispeaker.fill", dolby: false))
        }
        if stream.videoCodec != .unknown {
            out.append(Mark(label: stream.videoCodec.rawValue, tint: Theme.Colors.markNeutral, systemImage: "film", dolby: false))
        }
        return out
    }

    var body: some View {
        if marks.isEmpty {
            EmptyView()
        } else {
            WrapFlowLayout(spacing: 6, lineSpacing: 6) {
                ForEach(marks) { mark in
                    HStack(spacing: 5) {
                        if mark.dolby {
                            NovaDolbyDMark(color: mark.tint).frame(width: 14, height: 14)
                        } else if let sys = mark.systemImage {
                            Image(systemName: sys).font(.appFont(12, weight: .semibold))
                        }
                        Text(mark.label).font(.appFont(13, weight: .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(mark.tint.opacity(0.95))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Theme.Colors.backgroundElevated.opacity(0.9), in: Capsule())
                    .overlay(Capsule().strokeBorder(mark.tint.opacity(0.18), lineWidth: 1))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(marks.map(\.label).joined(separator: ", "))
        }
    }
}

/// Minimal double-D Dolby glyph (boxd), drawn so no bundled asset is required.
private struct NovaDolbyDMark: View {
    var color: Color = .white
    var body: some View {
        Canvas { context, size in
            let h = size.height, w = size.width
            func dee(offsetX: CGFloat) -> Path {
                var outer = Path(roundedRect: CGRect(x: offsetX, y: h * 0.05, width: w * 0.55, height: h * 0.9), cornerRadius: h * 0.22)
                let inner = Path(roundedRect: CGRect(x: offsetX + w * 0.16, y: h * 0.22, width: w * 0.28, height: h * 0.56), cornerRadius: h * 0.12)
                let stem = Path(CGRect(x: offsetX, y: h * 0.05, width: w * 0.14, height: h * 0.9))
                outer.addPath(stem)
                return outer.subtracting(inner)
            }
            context.fill(dee(offsetX: 0), with: .color(color))
            context.fill(dee(offsetX: w * 0.30), with: .color(color))
        }
        .accessibilityHidden(true)
    }
}
