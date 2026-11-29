//
//  ContentDetailView.swift
//  Nova
//
//  Detail screen for a catalog item. For movies it shows artwork, overview, and a
//  "Find Streams" action. For series it hydrates seasons/episodes and lists them,
//  with each episode routing into the stream picker.
//

import SwiftUI
#if os(iOS)
import UIKit
#endif

/// iPad title detail uses the navigation column's width, not the physical screen.
struct NovaPadTitleLayout {
    let isPad: Bool
    let width: CGFloat
    let accessibilityText: Bool

    var usesNarrowArtwork: Bool { isPad && width < 620 }
    var movesActionsBelowArtwork: Bool { usesNarrowArtwork || (isPad && accessibilityText) }
    var usesTwoPanels: Bool { isPad && width >= 900 && !accessibilityText }
}

struct ContentDetailView: View {
    let initialItem: CatalogItem

    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var profiles = ViewingProfileStore.shared
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    @Environment(\.dynamicAccent) private var accent
    @State private var item: CatalogItem
    @State private var isHydrating = false
    @State private var selectedSeason: Int?
    @State private var streamTarget: StreamTarget?
    @State private var selectedLocalCopy: MediaItem?
    @State private var favoriteRefresh = false   // toggles to re-read favorite state
    @State private var trailerURL: URL?          // fetched from TMDB if available
    @State private var logoURL: URL?             // TMDB clear logo for the title header
    @State private var ratings = ExternalRatings()   // IMDb/RT/Metacritic from OMDb
    @State private var showCollectionPicker = false
    @State private var newCollectionName = ""
    @State private var cast: [CastMember] = []
    @State private var related: [CatalogItem] = []
    @State private var extrasLoading = false
    // Nova Tracker (first-party) state for this title.
    @State private var novaStatus: String? = nil
    @State private var novaRating: Int? = nil
    @State private var novaTrackLoaded = false
    @State private var novaCustomLists: [NovaTrackerList] = []
    @State private var airDateAlerts = false
    @State private var holdReason = ""
    @State private var holdSince = Date()
    @State private var annotationIdentity: String?

    private var currentAnnotationIdentity: String? {
        guard let token = AppConfig.shared.value(for: .novaTrackerToken), !token.isEmpty else { return nil }
        return LocalTrackerAnnotation.identity(token: token, profileID: profiles.activeProfileID,
                                               contentID: item.contentID)
    }

    init(item: CatalogItem) {
        self.initialItem = item
        _item = State(initialValue: item)
    }

    /// Identifies what the stream picker should look for. `forceManual` makes the
    /// picker show the list even when auto-select is enabled (for "Choose Stream").
    struct StreamTarget: Identifiable, Hashable {
        let id = UUID()
        let catalog: CatalogItem
        let episode: EpisodeInfo?
        var forceManual: Bool = false
    }

    var body: some View {
        GeometryReader { proxy in
            let tablet = tabletLayout(width: proxy.size.width)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    // The hero column is handed the concrete container width rather
                    // than being wrapped in a `.frame(width:)`. A frame does not clamp
                    // an over-wide child — it just centers it and lets it hang off
                    // both edges — which is how the description and the action rail
                    // kept ending up cut off. Passing the width down means every
                    // child is proposed a width that actually fits.
                    heroHeader(width: proxy.size.width, screenHeight: proxy.size.height,
                               actionsBelowArtwork: Theme.isCompact || tablet.movesActionsBelowArtwork,
                               usesNarrowPadArtwork: tablet.usesNarrowArtwork)

                    if Theme.isCompact || tablet.movesActionsBelowArtwork {
                        compactHeroDetails(adaptsForPad: tablet.isPad)
                            .frame(width: proxy.size.width, alignment: .leading)
                    }

                    titleStatusPanels(width: proxy.size.width, tablet: tablet)

                    if item.isSeries {
                        seriesBody
                            .frame(width: proxy.size.width, alignment: .leading)
                    }

                    if !related.isEmpty {
                        relatedSection
                            .frame(width: proxy.size.width, alignment: .leading)
                    } else if extrasLoading {
                        // Skeleton row so Related doesn't pop in after the fact.
                        extrasSkeletonRow
                            .frame(width: proxy.size.width, alignment: .leading)
                    }

                    if !cast.isEmpty {
                        castSection
                            .frame(width: proxy.size.width, alignment: .leading)
                    }

                    if isHydrating {
                        ProgressView().tint(Theme.Colors.accent)
                            .frame(width: proxy.size.width)
                            .padding(.vertical, Theme.Spacing.lg)
                    }
                }
                .frame(width: proxy.size.width, alignment: .leading)
                .padding(.bottom, Theme.Spacing.xl)
            }
            .ignoresSafeArea(edges: .top)
        }
        .background(Theme.Colors.background.ignoresSafeArea())
        .navigationDestination(for: CatalogItem.self) { rel in
            ContentDetailView(item: rel)
        }
        .navigationDestination(for: CastMember.self) { member in
            PersonView(member: member)
        }
        .navigationDestination(item: $streamTarget) { target in
            StreamPickerView(catalog: target.catalog, episode: target.episode,
                             forceManual: target.forceManual)
        }
        .novaFullScreenCover(item: $selectedLocalCopy) { copy in
            NavigationStack { PlayerView(item: copy) }
        }
        .task { await hydrate() }
        .task(id: item.contentID.tmdb) { await fetchTrailer() }
        .task(id: item.contentID.tmdb) { await fetchExtras() }
        .task(id: item.contentID.imdb) { await fetchRatings() }
        .task(id: item.contentID.imdb) { await warmStreams() }
        .sheet(isPresented: $showCollectionPicker) {
            collectionPickerSheet
        }
        .onAppear { AccentManager.shared.deriveAccent(from: item.posterURL ?? item.backdropURL) }
        .onDisappear { AccentManager.shared.reset() }
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    private func tabletLayout(width: CGFloat) -> NovaPadTitleLayout {
        #if os(iOS)
        NovaPadTitleLayout(isPad: Theme.isPad, width: width,
                           accessibilityText: dynamicTypeSize.isAccessibilitySize)
        #else
        NovaPadTitleLayout(isPad: false, width: width, accessibilityText: false)
        #endif
    }

    private func titleStatusPanels(width: CGFloat, tablet: NovaPadTitleLayout) -> some View {
        // AnyLayout retains the tracking controls and their tasks as the window resizes.
        let layout = tablet.usesTwoPanels
            ? AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Spacing.sm))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.md))
        let spacing = tablet.usesTwoPanels ? Theme.Spacing.sm : 0
        let panelWidth = tablet.usesTwoPanels ? max(1, (width - spacing) / 2) : width
        return layout {
            novaTrackingPanel(adaptsForPad: tablet.isPad)
                .frame(width: panelWidth, alignment: .leading)
            sourceAuthorityPanel
                .frame(width: panelWidth, alignment: .leading)
        }
    }

    /// Movies only: after a short pause on the page, quietly resolve the stream list
    /// into the shared short-lived stream cache so Play opens instantly. Skipped in
    /// Safe Mode, on constrained networks, and when no stream add-on is enabled.
    /// Leaving the page before the pause cancels it; nothing is auto-played.
    private func warmStreams() async {
        guard !item.isSeries, item.contentID.imdb != nil, !SafeMode.isOn,
              !NetworkConditionMonitor.shared.shouldSuggestBandwidthSaver,
              !env.addonStore.streamAddons.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(800))
        guard !Task.isCancelled else { return }
        _ = await env.catalog.streams(for: item.contentID, episode: nil, preferredQuality: nil)
    }

    // MARK: - Hero header (centered, Apple TV style)

    /// Adapt artwork to the available vertical space. Narrow iPad windows save
    /// room for the overview and controls below the artwork.
    private func heroHeight(screenHeight: CGFloat, usesNarrowPadArtwork: Bool) -> CGFloat {
        #if os(iOS)
        if Theme.isPad {
            if usesNarrowPadArtwork { return min(max(screenHeight * 0.48, 240), 480) }
            return min(max(screenHeight * 0.62, 560), 820)
        }
        return min(max(screenHeight * 0.68, 520), 690)
        #else
        return 720
        #endif
    }

    private func heroHeader(width: CGFloat, screenHeight: CGFloat, actionsBelowArtwork: Bool,
                            usesNarrowPadArtwork: Bool) -> some View {
        #if os(tvOS)
        omniTitleHero(width: width, height: screenHeight * 0.9, actionsBelowArtwork: actionsBelowArtwork)
        #else
        omniTitleHero(width: width,
                      height: heroHeight(screenHeight: screenHeight, usesNarrowPadArtwork: usesNarrowPadArtwork),
                      actionsBelowArtwork: actionsBelowArtwork)
        #endif
    }

    /// Omni-style title header: full-bleed backdrop, clear logo (or serif title),
    /// metadata, overview and one action row. Compact and accessibility-friendly
    /// layouts move the overview and actions below the artwork.
    private func omniTitleHero(width: CGFloat, height: CGFloat, actionsBelowArtwork: Bool) -> some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: item.backdropURL ?? item.posterURL, maxPixel: 1920) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(Theme.Colors.backgroundElevated).shimmering()
            }
            .frame(width: width, height: height)
            .clipped()
            .accessibilityHidden(true)

            LinearGradient(stops: [.init(color: .black.opacity(0.88), location: 0),
                                   .init(color: .black.opacity(0.4), location: 0.45),
                                   .init(color: .clear, location: 0.8)],
                           startPoint: .leading, endPoint: .trailing)
            LinearGradient(stops: [.init(color: .clear, location: 0.3),
                                   .init(color: .black.opacity(0.75), location: 0.8),
                                   .init(color: .black, location: 1)],
                           startPoint: .top, endPoint: .bottom)

            VStack(alignment: .leading, spacing: titleSpacing) {
                titleArtwork
                Text(metaLine)
                    .font(.appFont(metaFontSize, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(2)
                if !actionsBelowArtwork {
                    if let overview = item.overview, !overview.isEmpty {
                        Text(overview)
                            .font(.appFont(metaFontSize))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(3)
                    }
                    omniActionRow
                        .padding(.top, titleSpacing * 0.5)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: max(1, min(width - OmniStyle.edge * 2, titleColumnWidth)), alignment: .leading)
            .padding(.horizontal, OmniStyle.edge)
            .padding(.bottom, actionsBelowArtwork ? 18 : 56)
        }
        .frame(width: width, height: height)
        .clipped()
        .task(id: item.contentID.stableKey) {
            logoURL = try? await env.tmdb.titleLogoURL(for: item.contentID)
        }
    }

    @ViewBuilder
    private var titleArtwork: some View {
        if let logoURL {
            CachedAsyncImage(url: logoURL, maxPixel: 1200) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                titleText
            }
            .frame(maxWidth: logoMaxWidth, maxHeight: logoMaxHeight, alignment: .bottomLeading)
            .accessibilityLabel(item.title)
            .accessibilityAddTraits(.isHeader)
        } else {
            titleText
        }
    }

    private var titleText: some View {
        Text(item.title)
            .font(.appFont(titleFontSize, weight: .bold, design: .serif))
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .accessibilityAddTraits(.isHeader)
    }

    /// Play/Resume, Trailer, Watched, Favorite, then everything else in More.
    private var omniActionRow: some View {
        HStack(spacing: Theme.isCompact ? 10 : 16) {
            Button {
                streamTarget = StreamTarget(catalog: item, episode: item.isSeries ? nextUnwatchedEpisode() : nil)
            } label: {
                Label(item.isSeries ? "Watch Now" : playButtonTitle, systemImage: "play.fill")
                    .font(.appFont(actionFontSize, weight: .bold))
                    .lineLimit(1)
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: true))

            #if os(iOS)
            if let trailer = trailerURL {
                Button { UIApplication.shared.open(trailer) } label: {
                    Image(systemName: "film").font(.appFont(actionFontSize, weight: .semibold))
                }
                .buttonStyle(OmniHeroButtonStyle(prominent: false))
                .accessibilityLabel("Play Trailer")
            }
            #endif

            Button { toggleWatched() } label: {
                Image(systemName: isWatched ? "checkmark.circle.fill" : "checkmark")
                    .font(.appFont(actionFontSize, weight: .semibold))
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: false))
            .accessibilityLabel(isWatched ? "Mark as unwatched" : "Mark as watched")
            .accessibilityValue(isWatched ? "Watched" : "Not watched")
            .accessibilityAddTraits(isWatched ? .isSelected : [])

            Button { toggleFavorite() } label: {
                Image(systemName: isFavorited ? "star.fill" : "star")
                    .font(.appFont(actionFontSize, weight: .semibold))
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: false))
            .accessibilityLabel(isFavorited ? "Remove Favorite" : "Favorite")

            Menu {
                Button { streamTarget = StreamTarget(catalog: item, episode: item.isSeries ? nextUnwatchedEpisode() : nil, forceManual: true) } label: {
                    Label("Choose Stream", systemImage: "list.bullet")
                }
                Button { showCollectionPicker = true } label: { Label("Add to Collection", systemImage: "rectangle.stack.badge.plus") }
                Button {
                    RecommendationFeedbackStore.shared.moreLikeThis(genres: item.genres)
                    ToastCenter.shared.show("We'll show more like this", systemImage: "hand.thumbsup.fill")
                } label: { Label("More Like This", systemImage: "hand.thumbsup") }
                Button {
                    RecommendationFeedbackStore.shared.notInterested(key: item.contentID.stableKey, genres: item.genres)
                    ToastCenter.shared.show("We'll show this less", systemImage: "hand.thumbsdown.fill")
                } label: { Label("Not Interested", systemImage: "hand.thumbsdown") }
                Button {
                    RecommendationFeedbackStore.shared.alreadyWatched(key: item.contentID.stableKey)
                    ToastCenter.shared.show("Hidden from recommendations", systemImage: "eye.slash")
                } label: { Label("Already Watched", systemImage: "eye") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.appFont(actionFontSize, weight: .bold))
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: false))
            .accessibilityLabel("More actions for \(item.title)")
        }
        .omniFocusSection()
    }

    #if os(tvOS)
    private let titleSpacing: CGFloat = 18
    private let titleFontSize: CGFloat = 72
    private let metaFontSize: CGFloat = 23
    private let actionFontSize: CGFloat = 23
    private let titleColumnWidth: CGFloat = 900
    private let logoMaxWidth: CGFloat = 620
    private let logoMaxHeight: CGFloat = 220
    #else
    private var titleSpacing: CGFloat { Theme.isPad ? 14 : 10 }
    private var titleFontSize: CGFloat { Theme.isPad ? 52 : 36 }
    private var metaFontSize: CGFloat { Theme.isPad ? 17 : 14 }
    private var actionFontSize: CGFloat { Theme.isPad ? 17 : 15 }
    private var titleColumnWidth: CGFloat { Theme.isPad ? 640 : 560 }
    private var logoMaxWidth: CGFloat { Theme.isPad ? 420 : 260 }
    private var logoMaxHeight: CGFloat { Theme.isPad ? 150 : 96 }
    #endif

    /// Keeping actions out of narrow artwork makes them discoverable rather than cropped.
    private func compactHeroDetails(adaptsForPad: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            if let overview = item.overview, !overview.isEmpty {
                OmniExpandableText(text: overview)
                    .padding(.horizontal, OmniStyle.edge)
            }
            if adaptsForPad {
                ViewThatFits(in: .horizontal) {
                    omniActionRow.fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OmniStyle.edge)
                    ScrollView(.horizontal) {
                        omniActionRow.padding(.horizontal, OmniStyle.edge)
                    }
                }
            } else {
                omniActionRow.padding(.horizontal, OmniStyle.edge)
            }
        }
    }

    // MARK: - Nova Tracker panel (status + rating)

    private static let novaStatuses: [(String, String)] = [
        ("plantowatch", "Plan to Watch"),
        ("watching", "Watching"),
        ("completed", "Completed"),
        ("hold", "On Hold"),
        ("dropped", "Dropped"),
    ]

    private func novaTrackingPanel(adaptsForPad: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("Tracking")
                .font(.appFont(18, weight: .bold))
                .foregroundStyle(Theme.Colors.textSecondary)
            Group {
                if adaptsForPad {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Theme.Spacing.sm) { trackingActions }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) { trackingActions }
                    }
                } else {
                    HStack(spacing: Theme.Spacing.sm) { trackingActions }
                }
            }
            #if os(macOS)
            .buttonStyle(.bordered)
            #else
            .buttonStyle(.glass)
            #endif
            .buttonBorderShape(.roundedRectangle(radius: 14))
            #if os(iOS)
            if item.isSeries, let tmdbID = item.contentID.tmdb {
                Toggle("Air date alerts for this series", isOn: $airDateAlerts)
                    .font(.appFont(15))
                    .accessibilityHint("Local alert at 9 AM on the scheduled air date; stream availability is unknown")
                    .onAppear { airDateAlerts = env.episodeNotifier.airDateAlertsEnabled(tmdbID: tmdbID) }
                    .onChange(of: airDateAlerts) { _, enabled in
                        Task { await env.episodeNotifier.setAirDateAlerts(for: item, enabled: enabled) }
                    }
            }
            #endif
            if (novaStatus == "hold" || novaStatus == "dropped") && !item.contentID.stableKey.hasPrefix("unknown:") {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Private reason (optional)", text: $holdReason, axis: .vertical)
                        .lineLimit(1...3)
                        .onChange(of: holdReason) { _, _ in saveHoldAnnotation() }
                        .disabled(annotationIdentity != currentAnnotationIdentity)
                    Text("Since \(holdSince.formatted(date: .abbreviated, time: .omitted)) · Stored on this device")
                        .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    #if os(iOS)
                    if !holdReason.isEmpty, annotationIdentity == currentAnnotationIdentity {
                        ShareLink("Export private reason", item: "\(item.title) · \(holdSince.formatted(date: .numeric, time: .omitted))\n\(holdReason)")
                    }
                    #endif
                    Button("Delete private reason") {
                        holdReason = ""
                        if annotationIdentity == currentAnnotationIdentity, let annotationIdentity {
                            LocalTrackerAnnotation.remove(annotationIdentity)
                        }
                    }
                    .disabled(holdReason.isEmpty || annotationIdentity != currentAnnotationIdentity)
                }
                .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, Theme.Spacing.edge)
        .task(id: profiles.activeProfileID) { await loadNovaState() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await loadNovaState() } }
        }
    }

    @ViewBuilder
    private var trackingActions: some View {
        Menu {
            ForEach(Self.novaStatuses, id: \.0) { value, label in
                Button(label) { setNovaStatus(value) }
            }
            if novaStatus != nil {
                Divider()
                Button("Remove from list", role: .destructive) { setNovaStatus("none") }
            }
        } label: {
            novaChip(icon: "list.bullet",
                     text: Self.novaStatuses.first(where: { $0.0 == novaStatus })?.1 ?? "Add to list",
                     active: novaStatus != nil)
        }
        Menu {
            if novaCustomLists.isEmpty {
                Text("Create a custom list in Settings")
            } else {
                ForEach(novaCustomLists) { list in
                    Button(list.name) { addToNovaList(list) }
                }
            }
        } label: {
            novaChip(icon: "text.badge.plus", text: "Custom list", active: false)
        }
        Menu {
            ForEach(Array((1...10).reversed()), id: \.self) { r in
                Button("\(r)/10") { rateNova(r) }
            }
            if novaRating != nil {
                Divider()
                Button("Clear rating", role: .destructive) { rateNova(0) }
            }
        } label: {
            novaChip(icon: "star.fill",
                     text: novaRating.map { "\($0)/10" } ?? "Rate",
                     active: novaRating != nil)
        }
    }

    private var sourceAuthorityPanel: some View {
        let copies = env.library.items.filter {
            $0.contentID?.stableKey == item.contentID.stableKey &&
            !item.contentID.stableKey.hasPrefix("unknown:")
        }
        let labels = Array(Set(copies.flatMap {
            [$0.sourceType.displayName] + $0.alternateSources.map { $0.sourceType.displayName }
        })).sorted()
        return VStack(alignment: .leading, spacing: 5) {
            Text("Sources and progress")
                .font(.appFont(18, weight: .bold))
            Text(labels.isEmpty ? "No saved playable source is known on this device" : "Saved source types: \(labels.joined(separator: ", "))")
            if let latest = copies.compactMap(\.lastPlayedDate).max() {
                Text("Library progress updated \(latest.formatted(date: .abbreviated, time: .shortened)); may include applied iCloud progress")
            }
            Text("Tracker status and rating are separate from local playback progress. Choosing a stream does not replace either record.")
            if !item.isSeries {
                ForEach(copies) { copy in
                    let locations = [MediaSourceLocation(sourceType: copy.sourceType, playbackURL: copy.playbackURL,
                                                         mediaServerID: copy.metadata.mediaServerID,
                                                         mediaServerItemID: copy.metadata.mediaServerItemID)] + copy.alternateSources
                    ForEach(locations, id: \.identity) { location in
                        Button("Choose \(location.sourceType.displayName) copy") {
                            chooseLocalCopy(copy, location: location)
                        }
                        .accessibilityHint("This saved source may need to reconnect before playback")
                        if location.identity != LibraryMutationPolicy.location(copy).identity,
                           location.playbackURL.scheme != "nova" {
                            Button("Prefer \(location.sourceType.displayName) copy") {
                                preferLocalCopy(copy, location: location)
                            }
                            .accessibilityHint("Changes the preferred saved source and keeps the other copy")
                        }
                    }
                }
            }
            if item.isSeries {
                Text("Select an episode below to choose its stream.")
            } else {
                Button("Choose a stream") {
                    streamTarget = StreamTarget(catalog: item, episode: nil, forceManual: true)
                }
                .buttonStyle(.bordered)
            }
        }
        .font(.appFont(14))
        .foregroundStyle(Theme.Colors.textSecondary)
        .padding(.horizontal, Theme.Spacing.edge)
    }

    private func chooseLocalCopy(_ copy: MediaItem, location: MediaSourceLocation) {
        var chosen = copy
        chosen.sourceType = location.sourceType
        chosen.playbackURL = location.playbackURL
        chosen.metadata.mediaServerID = location.mediaServerID
        chosen.metadata.mediaServerItemID = location.mediaServerItemID
        if chosen.isDirectPlay {
            selectedLocalCopy = chosen
        } else {
            let episode = copy.episode.flatMap { ref in
                item.allEpisodes.first { $0.season == ref.season && $0.number == ref.number }
            }
            streamTarget = StreamTarget(catalog: item, episode: episode, forceManual: true)
        }
    }

    private func preferLocalCopy(_ copy: MediaItem, location: MediaSourceLocation) {
        var preferred = copy
        let former = LibraryMutationPolicy.location(copy)
        preferred.sourceType = location.sourceType
        preferred.playbackURL = location.playbackURL
        preferred.metadata.mediaServerID = location.mediaServerID
        preferred.metadata.mediaServerItemID = location.mediaServerItemID
        preferred.alternateSources.removeAll { $0.identity == location.identity }
        if !preferred.alternateSources.contains(where: { $0.identity == former.identity }) {
            preferred.alternateSources.insert(former, at: 0)
        }
        env.library.update(preferred)
    }

    private func novaChip(icon: String, text: String, active: Bool) -> some View {
        #if os(tvOS)
        Label(text, systemImage: icon)
            .font(.system(size: 21, weight: .semibold))
            .padding(.horizontal, 8).frame(minHeight: 44)
            .accessibilityValue(active ? "Selected" : "")
        #else
        HStack(spacing: 6) {
            Image(systemName: icon).font(.appFont(13, weight: .semibold))
            Text(text).font(.appFont(15, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(.horizontal, 8)
        .frame(minHeight: Theme.minTouchTarget)
        .accessibilityValue(active ? "Selected" : "")
        #endif
    }

    private func loadNovaState() async {
        let identity = currentAnnotationIdentity
        novaTrackLoaded = true
        if let state = await env.novaTracker.itemState(item.contentID) {
            guard identity == currentAnnotationIdentity else { return }
            novaStatus = state.status
            novaRating = state.rating
        }
        novaCustomLists = await env.novaTracker.customLists()
        guard identity == currentAnnotationIdentity else { return }
        annotationIdentity = identity
        if let token = AppConfig.shared.value(for: .novaTrackerToken), !token.isEmpty {
            LocalTrackerAnnotation.migrateLegacyScope(for: token)
        }
        let annotation = identity.flatMap { LocalTrackerAnnotation.load($0) }
        holdReason = annotation?.reason ?? ""
        holdSince = annotation?.date ?? Date()
    }
    private func setNovaStatus(_ value: String) {
        novaStatus = (value == "none") ? nil : value
        if value == "hold" || value == "dropped" {
            if let identity = currentAnnotationIdentity,
               LocalTrackerAnnotation.load(identity) == nil {
                holdSince = Date()
                saveHoldAnnotation()
            }
        }
        Haptics.selection()
        Task { await env.novaTracker.setStatus(value, for: item) }
    }

    private func saveHoldAnnotation() {
        guard annotationIdentity == currentAnnotationIdentity,
              let annotationIdentity else { return }
        LocalTrackerAnnotation.save(.init(reason: String(holdReason.prefix(200)), date: holdSince),
                                    for: annotationIdentity)
    }
    private func rateNova(_ r: Int) {
        novaRating = r > 0 ? r : nil
        Haptics.selection()
        Task { await env.novaTracker.rate(r, contentID: item.contentID) }
    }
    private func addToNovaList(_ list: NovaTrackerList) {
        Haptics.selection()
        Task {
            if await env.novaTracker.add(item, toCustomList: list.id) {
                ToastCenter.shared.show("Added to \(list.name)", systemImage: "checkmark.circle")
            }
        }
    }

    /// "TV Show · Comedy · Animation" style line.
    private var metaLine: String {
        var parts: [String] = []
        if let year = item.year { parts.append(String(year)) }
        parts.append(item.contentID.type == .series ? "Series" : "Movie")
        parts.append(contentsOf: item.genres.prefix(3))
        if let rating = item.rating, rating > 0 {
            parts.append("★ " + rating.formatted(.number.precision(.fractionLength(1))))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Collection picker

    @ViewBuilder
    private var collectionPickerSheet: some View {
        NavigationStack {
            List {
                if env.library.collections.isEmpty {
                    Text("No collections yet. Create one below.")
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
                ForEach(env.library.collections) { collection in
                    let probe = catalogAsMediaItem()
                    let inIt = env.library.isInCollection(collection.id, item: probe)
                    Button {
                        if inIt {
                            env.library.removeFromCollection(collection.id, contentKey: probe.contentKey)
                        } else {
                            env.library.addToCollection(collection.id, item: probe)
                            // Ensure the item exists in the library so it resolves later.
                            if !env.library.items.contains(where: { $0.contentKey == probe.contentKey }) {
                                env.library.add(probe)
                            }
                        }
                    } label: {
                        HStack {
                            Image(systemName: collection.systemImage)
                            Text(collection.name)
                            Spacer()
                            if inIt { Image(systemName: "checkmark").foregroundStyle(Theme.Colors.accent) }
                        }
                    }
                }
                Section("New Collection") {
                    HStack {
                        TextField("Name", text: $newCollectionName)
                        Button("Create") {
                            let trimmed = newCollectionName.trimmingCharacters(in: .whitespaces)
                            guard !trimmed.isEmpty else { return }
                            guard let c = env.library.createCollection(name: trimmed) else {
                                ToastCenter.shared.show(env.library.lastPersistenceError ?? "Could not save collection")
                                return
                            }
                            env.library.addToCollection(c.id, item: catalogAsMediaItem())
                            newCollectionName = ""
                        }
                        .disabled(newCollectionName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .navigationTitle("Add to Collection")
            .toolbar {
                Button("Done") { showCollectionPicker = false }
            }
        }
    }

    // MARK: - Favorites

    /// Whether this title is currently in the library as a favorite.
    private var isFavorited: Bool {
        _ = favoriteRefresh   // dependency so toggling re-evaluates
        let key = catalogAsMediaItem().contentKey
        return env.library.items.first(where: { $0.contentKey == key })?.isFavorite ?? false
    }

    /// Whether this title has been fully watched.
    private var isWatched: Bool {
        _ = favoriteRefresh
        let key = catalogAsMediaItem().contentKey
        return env.library.items.first(where: { $0.contentKey == key })?.isWatched ?? false
    }

    private func toggleWatched() {
        let probe = catalogAsMediaItem()
        if let existing = env.library.items.first(where: { $0.contentKey == probe.contentKey }) {
            if existing.isWatched { env.library.markUnwatched(existing) }
            else { env.library.markWatched(existing) }
        } else {
            let item = probe
            env.library.add(item)
            if let added = env.library.items.first(where: { $0.contentKey == item.contentKey }) {
                env.library.markWatched(added)
            }
        }
        favoriteRefresh.toggle()
    }

    private func toggleFavorite() {
        let probe = catalogAsMediaItem()
        if let existing = env.library.items.first(where: { $0.contentKey == probe.contentKey }) {
            env.library.toggleFavorite(existing)
        } else {
            // Not in the library yet: add it as a favorite.
            var item = probe
            item.isFavorite = true
            env.library.add(item)
        }
        favoriteRefresh.toggle()
    }

    /// A MediaItem standing in for this catalog title, used for library membership.
    /// It carries no playback URL (favoriting isn't playback); contentKey identifies it.
    private func catalogAsMediaItem() -> MediaItem {
        MediaItem(
            title: item.title,
            sourceType: item.isSeries ? .addon : .addon,
            playbackURL: item.contentID.catalogPlaceholderURL,
            posterURL: item.posterURL,
            backdropURL: item.backdropURL,
            legalAccessConfirmed: true,
            metadata: MediaMetadata(year: item.year),
            contentID: item.contentID,
            seriesTitle: item.isSeries ? item.title : nil
        )
    }

    /// First episode (in season/number order) that hasn't been watched yet. If the
    /// user is mid-episode somewhere, that in-progress episode is preferred.
    private func nextUnwatchedEpisode() -> EpisodeInfo? {
        let seasons = item.seasons
            .filter { $0.number > 0 }
            .sorted { $0.number < $1.number }
        let ordered = seasons.flatMap { $0.episodes.sorted { $0.number < $1.number } }
        // Prefer an in-progress episode.
        if let inProgress = ordered.first(where: {
            env.library.isEpisodeInProgress(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                            season: $0.season, number: $0.number)
        }) { return inProgress }
        if let latest = env.library.latestPlayedEpisode(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb),
           let index = ordered.firstIndex(where: { $0.season == latest.season && $0.number == latest.number }) {
            let watched = env.library.isEpisodeWatched(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                       season: latest.season, number: latest.number)
            return watched ? ordered.dropFirst(index + 1).first : ordered[index]
        }
        // No tracked progress means the user chooses an episode; never silently S1E1.
        return nil
    }

    private func resumeButtonTitle(_ ep: EpisodeInfo) -> String {
        let inProgress = env.library.isEpisodeInProgress(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                         season: ep.season, number: ep.number)
        return "\(inProgress ? "Resume" : "Play") \(ep.label)"
    }

    /// The primary movie button reads "Play" when auto-select is on (it goes straight
    /// to playback), or "Find Streams" when the user picks manually by default.
    private var playButtonTitle: String {
        env.settings.autoSelectStream ? "Play" : "Find Streams"
    }

    // MARK: - Movie

    private var movieBody: some View {
        EmptyView()
    }

    // MARK: - Series

    @ViewBuilder
    private var seriesBody: some View {
        if item.seasons.isEmpty {
            if !isHydrating {
                Text(env.tmdb.hasKey
                     ? "Couldn't load episodes for this title. It may not have episode data on TMDB, or the lookup failed — pull to refresh to try again."
                     : "No episode information available. Add a TMDB key in Settings for full series data.")
                    .font(.appFont(20))
                    .foregroundStyle(Theme.Colors.textTertiary)
            }
        } else {
            // Season selector.
            let seasons = item.seasons.filter { $0.number > 0 }.isEmpty
                ? item.seasons : item.seasons.filter { $0.number > 0 }
            let activeSeason = selectedSeason ?? seasons.first?.number ?? 1

            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                #if os(tvOS)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(seasons) { season in
                            Button { selectedSeason = season.number } label: {
                                HStack(spacing: 8) {
                                    Text(season.displayName)
                                    if season.number == activeSeason { Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)) }
                                }
                                .font(.system(size: 25, weight: .semibold))
                                .padding(.horizontal, 20).frame(height: 56)
                            }
                            .buttonStyle(TVReferenceButtonStyle(selected: season.number == activeSeason))
                            .accessibilityAddTraits(season.number == activeSeason ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.edge).padding(.vertical, 10)
                }
                #else
                // Season picker as a menu (tap to choose), matching the reference's
                // "Season 1 ⌄" control.
                Menu {
                    ForEach(seasons) { season in
                        Button {
                            selectedSeason = season.number
                        } label: {
                            if season.number == activeSeason {
                                Label(season.displayName, systemImage: "checkmark")
                            } else {
                                Text(season.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: Theme.Spacing.xs) {
                        Text(seasons.first(where: { $0.number == activeSeason })?.displayName ?? "Season \(activeSeason)")
                        Image(systemName: "chevron.down")
                    }
                    .font(.appFont(18, weight: .bold))
                    .padding(.horizontal, Theme.Spacing.md)
                    .frame(minHeight: Theme.minTouchTarget)
                }
                .buttonStyle(NovaChipButtonStyle(selected: true, providesSurface: true))
                .accessibilityLabel("Season")
                .accessibilityValue(seasons.first(where: { $0.number == activeSeason })?.displayName ?? "Season \(activeSeason)")
                .padding(.horizontal, Theme.Spacing.edge)

                NovaEpisodeCalendarButton(catalog: item, tmdb: env.tmdb)
                    .padding(.horizontal, Theme.Spacing.edge)

                #endif
                // Episode rail: wide 16:9 cards with the episode info overlaid on the
                // still (title, number, synopsis), matching the reference.
                if let season = seasons.first(where: { $0.number == activeSeason }) {
                    let episodeCopies = env.library.items.filter {
                        $0.contentID?.stableKey == item.contentID.stableKey && $0.episode?.season == season.number
                    }
                    let watchedCount = season.episodes.filter {
                        env.library.isEpisodeWatched(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                     season: $0.season, number: $0.number)
                    }.count
                    Text("\(watchedCount) of \(season.episodes.count) known episodes watched on this device")
                        .font(.appFont(15))
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .padding(.horizontal, Theme.Spacing.edge)
                    if !episodeCopies.isEmpty {
                        Menu("Choose a saved episode copy") {
                            ForEach(episodeCopies) { copy in
                                let locations = [MediaSourceLocation(sourceType: copy.sourceType, playbackURL: copy.playbackURL,
                                                                     mediaServerID: copy.metadata.mediaServerID,
                                                                     mediaServerItemID: copy.metadata.mediaServerItemID)] + copy.alternateSources
                                ForEach(locations, id: \.identity) { location in
                                    Button("\(copy.episode?.label ?? "Episode") · \(location.sourceType.displayName)") {
                                        chooseLocalCopy(copy, location: location)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, Theme.Spacing.edge)
                    }
                    if let resume = season.episodes.first(where: {
                        env.library.isEpisodeInProgress(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                        season: $0.season, number: $0.number)
                    }) {
                        Text("Resume \(resume.label) when you choose a stream")
                            .font(.appFont(15, weight: .semibold))
                            .padding(.horizontal, Theme.Spacing.edge)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: Theme.Spacing.md) {
                            ForEach(season.episodes) { ep in
                                episodeCard(ep)
                            }
                        }
                        .padding(.horizontal, Theme.Spacing.edge)
                        .padding(.vertical, Theme.Spacing.xs)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func seasonChip(_ season: SeasonInfo, isActive: Bool) -> some View {
        Button { selectedSeason = season.number } label: {
            Text(season.displayName)
                .font(.appFont(20, weight: .semibold))
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.vertical, Theme.Spacing.sm)
                .contentShape(Capsule())
        }
        .buttonStyle(NovaChipButtonStyle(selected: isActive, providesSurface: true))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// A wide episode card: the still fills it with the episode number, title, and
    /// synopsis overlaid on a gradient at the bottom, matching the reference layout.
    private func episodeCard(_ ep: EpisodeInfo) -> some View {
        #if os(tvOS)
        televisionEpisodeCard(ep)
        #else
        let watched = env.library.isEpisodeWatched(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                   season: ep.season, number: ep.number)
        let inProgress = env.library.isEpisodeInProgress(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                         season: ep.season, number: ep.number)
        let cardWidth = Theme.scaled(330, min: 280)
        return Button { streamTarget = StreamTarget(catalog: item, episode: ep) } label: {
            ZStack(alignment: .bottomLeading) {
                CachedAsyncImage(url: EpisodeSpoilerPolicy.stillURL(ep, in: item, library: env.library) ?? item.backdropURL ?? item.posterURL, maxPixel: 780) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle().fill(Theme.Colors.card).shimmering()
                }
                .frame(width: cardWidth, height: cardWidth * 9.0 / 16.0 + 104)
                .clipped()

                LinearGradient(colors: [.clear, .black.opacity(0.55), .black.opacity(0.92)],
                               startPoint: .center, endPoint: .bottom)

                VStack(alignment: .leading, spacing: 4) {
                    Text("EPISODE \(ep.number)")
                        .font(.appFont(13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(EpisodeSpoilerPolicy.displayTitle(ep, in: item, library: env.library))
                        .font(.appFont(19, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let overview = EpisodeSpoilerPolicy.overview(ep, in: item, library: env.library), !overview.isEmpty {
                        Text(overview)
                            .font(.appFont(15))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    HStack {
                        Image(systemName: inProgress ? "play.circle" : "play.fill")
                            .font(.appFont(18))
                            .foregroundStyle(.white)
                        Spacer()
                        Menu {
                            Button {
                                _ = env.library.setEpisodeWatched(!watched,
                                                                  imdb: item.contentID.imdb,
                                                                  tmdb: item.contentID.tmdb,
                                                                  season: ep.season, number: ep.number)
                                favoriteRefresh.toggle()
                            } label: {
                                Label(watched ? "Mark as Unwatched" : "Mark as Watched",
                                      systemImage: watched ? "checkmark.circle.badge.xmark" : "checkmark.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.appFont(18, weight: .bold))
                                .foregroundStyle(.white)
                                .accessibilityLabel("More Actions")
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(Theme.Spacing.md)

                if watched {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.appFont(22))
                        .foregroundStyle(.white, Theme.Colors.accent)
                        .padding(Theme.Spacing.sm)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
            .frame(width: cardWidth)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(NovaListRowStyle())
        .contextMenu {
            episodeActions(ep, watched: watched)
        }
        #endif
    }

    private func episodeRow(_ ep: EpisodeInfo) -> some View {
        let watched = env.library.isEpisodeWatched(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                               season: ep.season, number: ep.number)
        let inProgress = env.library.isEpisodeInProgress(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb,
                                                     season: ep.season, number: ep.number)
        return Button { streamTarget = StreamTarget(catalog: item, episode: ep) } label: {
            HStack(spacing: Theme.Spacing.md) {
                // Episode still art in proper 16:9 shape (falls back to the show poster
                // cropped to 16:9 when a still isn't available), so nothing stretches.
                EpisodeStill(stillURL: EpisodeSpoilerPolicy.stillURL(ep, in: item, library: env.library), fallbackURL: item.backdropURL ?? item.posterURL,
                             width: Theme.scaled(150, min: 116))
                    .opacity(watched ? 0.55 : 1)
                    .overlay(alignment: .bottomLeading) {
                        if watched {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.appFont(20))
                                .foregroundStyle(.white, Theme.Colors.accent)
                                .padding(6)
                        } else if inProgress {
                            Image(systemName: "play.circle.fill")
                                .font(.appFont(20))
                                .foregroundStyle(.white, Theme.Colors.accentSecondary)
                                .padding(6)
                        }
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text("\(ep.label) · \(EpisodeSpoilerPolicy.displayTitle(ep, in: item, library: env.library))")
                        .font(.appFont(22, weight: .semibold))
                        .foregroundStyle(watched ? Theme.Colors.textSecondary : Theme.Colors.textPrimary)
                        .lineLimit(1)
                    // Runtime + air date line.
                    if let meta = episodeMetaLine(ep) {
                        Text(meta)
                            .font(.appFont(15))
                            .foregroundStyle(Theme.Colors.textTertiary)
                    }
                    if let overview = EpisodeSpoilerPolicy.overview(ep, in: item, library: env.library), !overview.isEmpty {
                        Text(overview)
                            .font(.appFont(17))
                            .foregroundStyle(Theme.Colors.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Image(systemName: inProgress ? "play.circle" : "play.circle.fill")
                    .font(.appFont(30))
                    .foregroundStyle(Theme.Colors.accent)
            }
            .padding(.vertical, Theme.Spacing.xs)
            .contentShape(Rectangle())
        }
        .novaRowStyle()
        .contextMenu {
            episodeActions(ep, watched: watched)
        }
    }

    @ViewBuilder
    private func episodeActions(_ ep: EpisodeInfo, watched: Bool) -> some View {
        #if os(iOS)
        Button {
            ToastCenter.shared.show("Finding a stream to download…", systemImage: "arrow.down.circle")
            Task {
                let ok = await env.downloadToDevice(item, episode: ep)
                ToastCenter.shared.show(ok ? "Download started" : "No downloadable stream found",
                                        systemImage: ok ? "arrow.down.circle.fill" : "exclamationmark.triangle")
            }
        } label: {
            Label("Download Episode", systemImage: "arrow.down.circle")
        }
        #endif

        // Episodes that have never been played may not have a library record yet;
        // setEpisodeWatched safely leaves those unchanged.
        Button {
            _ = env.library.setEpisodeWatched(!watched,
                                              imdb: item.contentID.imdb,
                                              tmdb: item.contentID.tmdb,
                                              season: ep.season, number: ep.number)
            favoriteRefresh.toggle()
        } label: {
            Label(watched ? "Mark as Unwatched" : "Mark as Watched",
                  systemImage: watched ? "checkmark.circle.badge.xmark" : "checkmark.circle")
        }
    }

    /// Builds a "42 min · Aired Jan 3, 2024" style line from available episode data.
    private func episodeMetaLine(_ ep: EpisodeInfo) -> String? {
        var parts: [String] = []
        if let runtime = ep.runtime, runtime > 0 {
            let minutes = Int((runtime / 60).rounded())
            parts.append("\(minutes) min")
        }
        if let air = ep.airDate {
            parts.append("Aired \(air.mediumDateText)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    #if os(tvOS)
    private func televisionEpisodeCard(_ ep: EpisodeInfo) -> some View {
        let watched = env.library.isEpisodeWatched(imdb: item.contentID.imdb, tmdb: item.contentID.tmdb, season: ep.season, number: ep.number)
        return Button { streamTarget = StreamTarget(catalog: item, episode: ep) } label: {
            VStack(alignment: .leading, spacing: 10) {
                CachedAsyncImage(url: EpisodeSpoilerPolicy.stillURL(ep, in: item, library: env.library) ?? item.backdropURL ?? item.posterURL, maxPixel: 780) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Rectangle().fill(Theme.Colors.card) }
                .frame(width: 350, height: 197).clipped()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if watched { Image(systemName: "checkmark.circle.fill").font(.system(size: 25)).padding(12).shadow(radius: 4) }
                }
                Text("EPISODE \(ep.number)").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                Text(EpisodeSpoilerPolicy.displayTitle(ep, in: item, library: env.library)).font(.system(size: 22, weight: .semibold)).lineLimit(2)
                    .frame(height: 54, alignment: .topLeading)
                Text(EpisodeSpoilerPolicy.overview(ep, in: item, library: env.library) ?? "").font(.system(size: 20)).foregroundStyle(.white.opacity(0.78)).lineLimit(3)
                    .frame(height: 74, alignment: .topLeading)
            }
            .foregroundStyle(.white).multilineTextAlignment(.leading).frame(width: 350, alignment: .leading)
        }
        .buttonStyle(TVArtworkButtonStyle())
        .contextMenu { episodeActions(ep, watched: watched) }
    }
    #endif

    // MARK: - Hydration

    /// Looks up a trailer URL from TMDB when the item has a TMDB id. Best-effort;
    /// failures leave the button hidden.
    private func fetchTrailer() async {
        guard env.tmdb.hasKey, let tmdb = item.contentID.tmdb else { return }
        let isMovie = item.contentID.type == .movie
        if let url = try? await env.tmdb.trailerURL(tmdbID: tmdb, isMovie: isMovie) {
            trailerURL = url
        }
    }

    /// Loads IMDb / Rotten Tomatoes / Metacritic scores from OMDb (needs the IMDb id,
    /// which hydration fills in). No-op without an OMDb key.
    private func fetchRatings() async {
        guard env.omdb.hasKey, let imdb = item.contentID.imdb else { return }
        let r = await env.omdb.ratings(forIMDB: imdb)
        if !r.isEmpty { ratings = r }
    }

    private func ratingBadge(text: String, label: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.appFont(13, weight: .bold))
                .foregroundStyle(color)
            Text(text)
                .font(.appFont(16, weight: .semibold))
                .foregroundStyle(Theme.Colors.textPrimary)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, 6)
        .background(
            Capsule().fill(Theme.Colors.card)
        )
        .overlay(
            Capsule().strokeBorder(color.opacity(0.4), lineWidth: 1)
        )
    }

    /// Buttons to open this title on external sites. IMDb and Rotten Tomatoes have no
    /// public API, so these are search/deep links rather than embedded data.
    @ViewBuilder private var sourceLinks: some View {
        let title = item.title
        let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
        let isMovie = item.contentID.type == .movie
        WrapFlowLayout(spacing: Theme.Spacing.sm, lineSpacing: Theme.Spacing.sm) {
            if let imdb = item.contentID.imdb,
               let url = URL(string: "https://www.imdb.com/title/\(imdb)/") {
                sourceLinkButton("IMDb", url: url)
            } else if let url = URL(string: "https://www.imdb.com/find/?q=\(encoded)") {
                sourceLinkButton("IMDb", url: url)
            }
            if let url = URL(string: "https://www.rottentomatoes.com/search?search=\(encoded)") {
                sourceLinkButton("RT", url: url)
            }
            if let tmdb = item.contentID.tmdb,
               let url = URL(string: "https://www.themoviedb.org/\(isMovie ? "movie" : "tv")/\(tmdb)") {
                sourceLinkButton("TMDB", url: url)
            }
        }
    }

    private func sourceLinkButton(_ label: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.right.square")
                Text(label).lineLimit(1)
            }
            .font(.appFont(15, weight: .medium))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(Theme.Colors.accent)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, 8)
            .background(Capsule().fill(Theme.Colors.card))
        }
        .buttonStyle(.plain)
    }

    private func hydrate() async {
        // Hydrate when we're missing anything the detail screen needs: the IMDb id
        // (for stream lookup), a series' seasons, OR the overview/description. A
        // catalog item can arrive with an IMDb id but no overview (common for movies
        // coming from a lightweight shelf), which previously skipped hydration and
        // left the description blank. Fetching when overview is empty fixes that for
        // both movies and shows.
        let needsOverview = (item.overview?.isEmpty ?? true)
        let needsSeasons = item.isSeries && item.seasons.isEmpty
        guard item.contentID.imdb == nil || needsSeasons || needsOverview else { return }
        isHydrating = true
        if item.isSeries {
            for await hydrated in env.catalog.hydrateProgressively(item) {
                item = hydrated
                if selectedSeason == nil {
                    selectedSeason = env.library.latestPlayedEpisode(imdb: hydrated.contentID.imdb,
                                                                     tmdb: hydrated.contentID.tmdb)?.season
                        ?? hydrated.seasons.filter { $0.number > 0 }.max(by: { $0.number < $1.number })?.number
                        ?? hydrated.seasons.max(by: { $0.number < $1.number })?.number
                }
            }
        } else {
            item = await env.catalog.hydrate(item)
        }
        isHydrating = false
    }
}

// MARK: - Trailers / Related / Cast

/// Presentation and fetch logic for the Related, Cast, and trailer extras,
/// extracted from the main view body to keep ContentDetailView navigable.
private extension ContentDetailView {

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            sectionHeader("Related", chevron: true)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.md) {
                    ForEach(related) { rel in
                        NavigationLink(value: rel) {
                            VStack(alignment: .leading, spacing: 6) {
                                PosterImage(url: rel.posterURL,
                                            width: Theme.scaled(150, min: 120),
                                            height: Theme.scaled(225, min: 180))
                                Text(rel.title)
                                    .font(.appFont(15, weight: .medium))
                                    .foregroundStyle(Theme.Colors.textPrimary)
                                    .lineLimit(1)
                                    .frame(width: Theme.scaled(150, min: 120), alignment: .leading)
                            }
                        }
                        .buttonStyle(NovaListRowStyle())
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
                .padding(.vertical, Theme.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var castSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            sectionHeader("Cast")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.md) {
                    ForEach(cast) { member in
                        NavigationLink(value: member) {
                        VStack(spacing: 6) {
                            CachedAsyncImage(url: member.profileURL, maxPixel: 300) { image in
                                image.resizable().aspectRatio(contentMode: .fill)
                            } placeholder: {
                                Circle().fill(Theme.Colors.card)
                                    .overlay(Image(systemName: "person.fill")
                                        .font(.appFont(28)).foregroundStyle(Theme.Colors.textTertiary))
                            }
                            .frame(width: Theme.scaled(88, min: 72), height: Theme.scaled(88, min: 72))
                            .clipShape(Circle())
                            Text(member.name)
                                .font(.appFont(14, weight: .medium))
                                .foregroundStyle(Theme.Colors.textPrimary)
                                .lineLimit(1)
                            if let character = member.character, !character.isEmpty {
                                Text(character)
                                    .font(.appFont(12))
                                    .foregroundStyle(Theme.Colors.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: Theme.scaled(100, min: 84))
                        .padding(.vertical, 8)
                        .cinematicGlass(radius: 16)
                        }
                        .buttonStyle(NovaListRowStyle())
                        .accessibilityHint("Shows movies, television, and other credited work")
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
                .padding(.vertical, Theme.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionHeader(_ title: String, chevron: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.appFont(24, weight: .bold))
                .foregroundStyle(Theme.Colors.textPrimary)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.appFont(18, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .padding(.horizontal, Theme.Spacing.edge)
    }

    var extrasSkeletonRow: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Theme.Colors.card)
                .frame(width: 140, height: 22)
                .shimmering()
                .padding(.horizontal, Theme.Spacing.edge)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.md) {
                    ForEach(0..<5, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                            .fill(Theme.Colors.card)
                            .frame(width: Theme.CardSize.posterWidth * 0.8,
                                   height: Theme.CardSize.posterWidth * 0.8 * 1.5)
                            .shimmering()
                    }
                }
                .padding(.horizontal, Theme.Spacing.edge)
            }
        }
    }

    private func fetchExtras() async {
        extrasLoading = true
        defer { extrasLoading = false }
        guard let tmdb = item.contentID.tmdb, env.tmdb.hasKey else { return }
        let isMovie = item.contentID.type == .movie
        async let castResult = try? env.tmdb.cast(tmdbID: tmdb, isMovie: isMovie)
        async let relatedResult = try? env.tmdb.related(tmdbID: tmdb, isMovie: isMovie)
        let (c, r) = await (castResult, relatedResult)
        if let c { cast = c }
        if let r { related = Array(r.prefix(20)) }
    }
}

// MARK: - Poster helper

/// A simple async poster/still image with a placeholder.
/// A 16:9 episode thumbnail using the episode still (or a show-art fallback), sized to
/// a fixed width and cropped to fill so it never stretches.
struct EpisodeStill: View {
    let stillURL: URL?
    let fallbackURL: URL?
    var width: CGFloat

    private var height: CGFloat { width * 9.0 / 16.0 }

    var body: some View {
        CachedAsyncImage(url: stillURL ?? fallbackURL, maxPixel: 780) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(Theme.Colors.card)
                .overlay(
                    Image(systemName: "play.tv")
                        .font(.appFont(28))
                        .foregroundStyle(Theme.Colors.textTertiary)
                )
                .shimmering()
        }
        .frame(width: width, height: height)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct PosterImage: View {
    let url: URL?
    var width: CGFloat
    var height: CGFloat
    /// 0...100 watch progress; when set, a thin bar overlays the bottom of the art.
    var progressPercent: Double? = nil
    /// When set, missing artwork renders the app's generated title poster instead
    /// of a generic film glyph — one fallback path shared with MediaCard.
    var title: String? = nil
    var year: Int? = nil

    var body: some View {
        Group {
            if url == nil, let title {
                GeneratedPoster(title: title, year: year)
            } else {
                CachedAsyncImage(url: url, maxPixel: 900) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    placeholder.shimmering()
                }
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(alignment: .bottom) {
            if let progressPercent {
                WatchProgressBar(percent: progressPercent)
                    .padding(.horizontal, 6).padding(.bottom, 6)
            }
        }
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .fill(Theme.Colors.card)
            .overlay(
                Image(systemName: "film")
                    .font(.appFont(40))
                    .foregroundStyle(Theme.Colors.textTertiary)
            )
    }
}

// MARK: - Watch progress bar (boxd vibe)
// Thin playback progress strip for posters / stills (0...100). Amber fill on a faint
// track, using the shared Theme progress tokens.
struct WatchProgressBar: View {
    var percent: Double?
    var height: CGFloat = 3
    /// Continue Watching: keep the track visible even when percent is unknown.
    var showsEmptyTrack: Bool = false

    private var clamped: Double? {
        guard let percent, percent > 1 else { return nil }
        return min(100, max(0, percent))
    }
    private var shouldDraw: Bool { showsEmptyTrack || clamped != nil }

    var body: some View {
        if shouldDraw {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous).fill(Theme.Colors.progressTrack)
                    if let clamped {
                        Capsule(style: .continuous).fill(Theme.Colors.progressFill)
                            .frame(width: max(height, geo.size.width * clamped / 100))
                    }
                }
            }
            .frame(height: height)
            .allowsHitTesting(false)
            .accessibilityLabel(clamped != nil ? "Watched \(Int((clamped ?? 0).rounded())) percent" : "In progress")
        }
    }
}
