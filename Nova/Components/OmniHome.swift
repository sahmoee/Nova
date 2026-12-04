//
//  OmniHome.swift
//  Nova
//
//  Omni-style Home building blocks: a logo-first featured hero fed by the Top Row
//  catalogs, and a landscape Continue Watching row. On tvOS the hero collapses
//  once focus moves into the rows and then previews the focused title ("content
//  below hero"); touch platforms keep a swipeable carousel.
//

import SwiftUI

// MARK: - Hero

struct OmniHeroView: View {
    let items: [CatalogItem]
    /// Title focused in a row below; previewed while the hero is collapsed.
    let previewItem: CatalogItem?
    let collapsed: Bool
    let height: CGFloat
    var localItem: MediaItem? = nil
    var safeHorizontalInset: CGFloat = 0
    var isResuming = false
    var onLocalPlay: ((MediaItem) -> Void)? = nil
    var onLocalOpen: ((MediaItem) -> Void)? = nil
    var isActive: Bool = true
    var onPlay: (CatalogItem) -> Void
    var onOpen: (CatalogItem) -> Void
    /// Reports when focus enters or leaves the hero's buttons (tvOS).
    var onFocusChange: ((Bool) -> Void)? = nil
    /// Reports the visible hero artwork for the companion tint behind Home.
    var onArtworkChange: ((URL?) -> Void)? = nil

    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var library: LibraryStore
    @StateObject private var profiles = ViewingProfileStore.shared
    @AppStorage(OmniLayoutKey.showHeroLogo) private var showLogo = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusedAction: HeroAction?
    @State private var index = 0
    @State private var logos: [String: URL] = [:]
    private var artworkMotionReduced: Bool {
        HomeArtworkMotionPolicy.reduced(system: reduceMotion, preferences: profiles.preferences)
    }

    private enum HeroAction: Hashable { case play, info, add }

    private var featured: CatalogItem? {
        items.isEmpty ? nil : items[min(index, items.count - 1)]
    }

    /// What the hero shows: the focused row title while collapsed, else the
    /// current featured title.
    private var shown: CatalogItem? { collapsed ? (previewItem ?? featured) : featured }
    private var visibleLocal: MediaItem? { collapsed ? nil : localItem }
    private var artworkURL: URL? {
        if let item = visibleLocal { return item.backdropURL ?? item.posterURL }
        return shown?.backdropURL ?? shown?.posterURL
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                if let item = visibleLocal {
                    backdrop(url: artworkURL, id: item.id.uuidString)
                    localCopy(item)
                        .frame(width: min(copyWidth, max(0, geometry.size.width - 2 * (OmniStyle.edge + safeHorizontalInset))), alignment: .leading)
                        .padding(.horizontal, OmniStyle.edge + safeHorizontalInset)
                        .padding(.bottom, bottomInset)
                } else if let shown {
                    backdrop(url: artworkURL, id: shown.id)
                    copy(for: shown)
                        .frame(width: min(copyWidth, max(0, geometry.size.width - 2 * (OmniStyle.edge + safeHorizontalInset))), alignment: .leading)
                        .padding(.horizontal, OmniStyle.edge + safeHorizontalInset)
                        .padding(.bottom, collapsed ? 28 : bottomInset)
                } else {
                    placeholder
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottomLeading)
            .overlay(alignment: .bottomTrailing) {
                if visibleLocal == nil && !collapsed && items.count > 1 { indicators }
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: PlatformCapabilities.platform == .appleTV ? 32 : 26))
        .animation(artworkMotionReduced ? nil : .easeInOut(duration: 0.35), value: shown?.id)
        .animation(artworkMotionReduced ? nil : .easeInOut(duration: 0.3), value: collapsed)
        .task(id: visibleLocal == nil ? shown?.id : nil) {
            if visibleLocal == nil { await loadLogo(for: shown) }
        }
        .task(id: rotationKey) { await rotate() }
        .onChange(of: items.map(\.id)) { _, _ in index = 0 }
        .onChange(of: artworkURL, initial: true) { _, url in onArtworkChange?(url) }
        .onChange(of: focusedAction) { old, new in
            if (old == nil) != (new == nil) { onFocusChange?(new != nil) }
        }
        #if os(iOS)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 25).onEnded(swipe))
        #endif
    }

    // MARK: Artwork

    private func backdrop(url: URL?, id: String) -> some View {
        ZStack {
            // Artwork must fill the proposed viewport without contributing its
            // intrinsic width to the hero or the overlaid screen toolbar.
            GeometryReader { geometry in
                CachedAsyncImage(url: url, maxPixel: 1920) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Theme.Colors.backgroundElevated
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .id(id)
                .transition(.opacity)
            }

            // Localized scrims protect status/menu controls and copy without dimming the whole frame.
            LinearGradient(stops: [.init(color: .black.opacity(0.74), location: 0),
                                   .init(color: .black.opacity(0.36), location: 0.12),
                                   .init(color: .clear, location: 0.32)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.85), .black.opacity(0.35), .clear],
                           startPoint: .leading, endPoint: .init(x: 0.7, y: 0.5))
            LinearGradient(stops: [.init(color: .clear, location: 0.35),
                                   .init(color: Theme.Colors.background.opacity(0.82), location: 0.80),
                                   .init(color: Theme.Colors.background, location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .accessibilityHidden(true)
    }

    // MARK: Copy

    private func localCopy(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.seriesTitle ?? item.title)
                .font(.appFont(titleSize, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)

            if let subtitle = localSubtitle(item) {
                Text(subtitle)
                    .font(.appFont(metaSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(2)
            }

            HStack(spacing: 12) {
                Button { onLocalPlay?(item) } label: {
                    Label(isResuming ? "Resume" : "Play", systemImage: "play.fill")
                        .font(.appFont(buttonSize, weight: .bold))
                        .frame(maxWidth: PlatformCapabilities.platform == .iPhone ? .infinity : nil)
                }
                .buttonStyle(OmniHeroButtonStyle(prominent: true))
                .focused($focusedAction, equals: .play)
                .accessibilityLabel(isResuming ? "Resume \(item.seriesTitle ?? item.title)" : "Play \(item.seriesTitle ?? item.title)")

                Button { onLocalOpen?(item) } label: {
                    Image(systemName: "ellipsis")
                        .font(.appFont(buttonSize, weight: .bold))
                }
                .buttonStyle(OmniHeroButtonStyle(prominent: false))
                .focused($focusedAction, equals: .info)
                .accessibilityLabel("Title details")
            }
            .omniFocusSection()

            if isResuming && item.duration != nil {
                ProgressView(value: item.progressFraction)
                    .progressViewStyle(.linear)
                    .tint(.white)
                    .frame(maxWidth: 400)
                    .accessibilityLabel("Playback progress")
            }
        }
    }

    private func localSubtitle(_ item: MediaItem) -> String? {
        if !isResuming { return item.subtitleLine.isEmpty ? nil : item.subtitleLine }
        var parts: [String] = []
        if let episode = item.episode { parts.append(episode.label) }
        if let time = marqueeRemaining(item) { parts.append(time) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func copy(for item: CatalogItem) -> some View {
        VStack(alignment: .leading, spacing: collapsed || PlatformCapabilities.platform == .mac ? 10 : 16) {
            titleArt(for: item)
            Text(metadata(for: item))
                .font(.appFont(metaSize, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
            if !collapsed, let overview = item.overview, !overview.isEmpty {
                Text(overview)
                    .font(.appFont(metaSize))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(PlatformCapabilities.platform == .mac ? 2 : 3)
                    .frame(maxWidth: copyWidth, alignment: .leading)
            }
            if collapsed {
                #if os(tvOS)
                // A slim focus target lets Up from the rows return to the hero.
                Color.clear.frame(height: 1).focusable().focused($focusedAction, equals: .play)
                #endif
            } else {
                actions(for: item)
            }
        }
        .frame(maxWidth: copyWidth, alignment: .leading)
        .id(item.id)
        .transition(.opacity)
    }

    @ViewBuilder
    private func titleArt(for item: CatalogItem) -> some View {
        if showLogo, let logo = logos[item.id] {
            CachedAsyncImage(url: logo, maxPixel: 1200) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                titleText(item)
            }
            .frame(maxWidth: logoWidth, maxHeight: logoHeight, alignment: .bottomLeading)
            .accessibilityLabel(item.title)
        } else {
            titleText(item)
        }
    }

    private func titleText(_ item: CatalogItem) -> some View {
        Text(item.title)
            .font(.appFont(collapsed ? titleSize * 0.7 : titleSize, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .accessibilityAddTraits(.isHeader)
    }

    private func actions(for item: CatalogItem) -> some View {
        HStack(spacing: 18) {
            Button { onPlay(item) } label: {
                Label(item.isSeries ? "Watch" : "Play", systemImage: "play.fill")
                    .font(.appFont(buttonSize, weight: .bold))
                    .padding(.horizontal, 10)
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: true))
            .focused($focusedAction, equals: .play)

            Button { onOpen(item) } label: {
                Label("Details", systemImage: "info.circle")
                    .font(.appFont(buttonSize, weight: .semibold))
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: false))
            .focused($focusedAction, equals: .info)

            Button {
                library.add(item.asLibraryItem())
                ToastCenter.shared.show("Added to Library")
            } label: {
                Image(systemName: "plus")
                    .font(.appFont(buttonSize, weight: .bold))
            }
            .buttonStyle(OmniHeroButtonStyle(prominent: false))
            .focused($focusedAction, equals: .add)
            .accessibilityLabel("Add to Library")
        }
        .omniFocusSection()
    }

    private var indicators: some View {
        HStack(spacing: 8) {
            ForEach(items.indices, id: \.self) { i in
                Capsule()
                    .fill(.white.opacity(i == index ? 1 : 0.35))
                    .frame(width: i == index ? 22 : 8, height: 8)
            }
        }
        .padding(.trailing, OmniStyle.edge + safeHorizontalInset)
        #if os(macOS)
        .padding(.bottom, 8)
        #else
        .padding(.bottom, bottomInset)
        #endif
        .animation(artworkMotionReduced ? nil : .easeOut(duration: 0.2), value: index)
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        LinearGradient(colors: [Theme.Colors.card, Theme.Colors.background], startPoint: .top, endPoint: .bottom)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Nova")
                        .font(.appFont(titleSize, weight: .bold))
                    Text("Open Library to find something to watch, or connect a source in Settings.")
                        .font(.appFont(metaSize))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .foregroundStyle(.white)
                .padding(OmniStyle.edge)
            }
    }

    // MARK: Behavior

    private func metadata(for item: CatalogItem) -> String {
        var parts: [String] = []
        if let year = item.year { parts.append(String(year)) }
        parts.append(item.isSeries ? "Series" : "Movie")
        parts.append(contentsOf: item.genres.prefix(2))
        if let rating = item.rating, rating > 0 { parts.append("★ " + rating.formatted(.number.precision(.fractionLength(1)))) }
        return parts.joined(separator: " · ")
    }

    private func loadLogo(for item: CatalogItem?) async {
        guard showLogo, let item, logos[item.id] == nil else { return }
        guard let url = try? await env.tmdb.titleLogoURL(for: item.contentID), !Task.isCancelled else { return }
        logos[item.id] = url
    }

    private struct RotationKey: Hashable { let ids: [String]; let index: Int; let profileID: UUID; let canRotate: Bool }

    private var rotationKey: RotationKey {
        RotationKey(ids: items.map(\.id), index: index, profileID: profiles.activeProfileID,
                    canRotate: HomeArtworkMotionPolicy.rotates(system: reduceMotion, preferences: profiles.preferences)
                        && isActive && !collapsed && visibleLocal == nil && !voiceOver
                        && focusedAction == nil && scenePhase == .active)
    }

    private func rotate() async {
        guard rotationKey.canRotate, items.count > 1 else { return }
        // Warm the next backdrop so the crossfade lands on a decoded image.
        let next = items[(index + 1) % items.count]
        ImageLoader.shared.prefetch([next.backdropURL ?? next.posterURL].compactMap { $0 }, maxPixel: 1920)
        do { try await Task.sleep(for: .seconds(10)) } catch { return }
        guard !Task.isCancelled, rotationKey.canRotate else { return }
        index = (index + 1) % items.count
    }

    #if os(iOS)
    private func swipe(_ value: DragGesture.Value) {
        guard visibleLocal == nil, items.count > 1 else { return }
        if value.translation.width < -40 { index = (index + 1) % items.count }
        else if value.translation.width > 40 { index = (index - 1 + items.count) % items.count }
    }
    #endif

    // MARK: Metrics

    #if os(tvOS)
    private let titleSize: CGFloat = 76
    private let metaSize: CGFloat = 24
    private let buttonSize: CGFloat = 24
    private let copyWidth: CGFloat = 880
    private var logoWidth: CGFloat { collapsed ? 420 : 640 }
    private var logoHeight: CGFloat { collapsed ? 120 : 220 }
    private let bottomInset: CGFloat = 70
    #elseif os(macOS)
    private let titleSize: CGFloat = 40
    private let metaSize: CGFloat = 15
    private let buttonSize: CGFloat = 15
    private let copyWidth: CGFloat = 560
    private let logoWidth: CGFloat = 340
    private let logoHeight: CGFloat = 96
    private let bottomInset: CGFloat = 24
    #else
    private var titleSize: CGFloat { Theme.isPad ? 52 : 36 }
    private var metaSize: CGFloat { Theme.isPad ? 17 : 14 }
    private var buttonSize: CGFloat { Theme.isPad ? 17 : 15 }
    private var copyWidth: CGFloat { Theme.isPad ? 560 : 520 }
    private var logoWidth: CGFloat { Theme.isPad ? 420 : 260 }
    private var logoHeight: CGFloat { Theme.isPad ? 150 : 100 }
    private var bottomInset: CGFloat { Theme.isPad ? 36 : 22 }
    #endif
}

/// Hero buttons: white pill for the primary action, translucent for the rest.
/// On tvOS focus inverts secondary buttons to white like system controls.
struct OmniHeroButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        HeroButtonBody(configuration: configuration, prominent: prominent)
    }

    private struct HeroButtonBody: View {
        let configuration: Configuration
        let prominent: Bool
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var filled: Bool {
            #if os(tvOS)
            focused
            #else
            prominent
            #endif
        }

        var body: some View {
            configuration.label
                .foregroundStyle(filled ? Color.black : Color.white)
                .padding(.horizontal, padH)
                .frame(minHeight: height)
                .background { background }
                .scaleEffect(configuration.isPressed ? 0.96 : (focused && !reduceMotion ? 1.06 : 1))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: focused)
        }

        /// iPhone, iPad and Mac use Liquid Glass for secondary buttons like Omni's
        /// iOS app; the primary action stays solid white. tvOS keeps its focus fill.
        @ViewBuilder
        private var background: some View {
            #if os(tvOS)
            Capsule().fill(filled ? Color.white : Color.white.opacity(0.18))
            #else
            if filled {
                Capsule().fill(Color.white)
            } else if #available(iOS 26.0, macOS 26.0, *) {
                Capsule().fill(Color.clear).glassEffect(.regular.interactive(), in: Capsule())
            } else {
                Capsule().fill(Color.white.opacity(0.18))
            }
            #endif
        }

        #if os(tvOS)
        private let height: CGFloat = 66
        private let padH: CGFloat = 30
        #else
        private var height: CGFloat { 44 }
        private var padH: CGFloat { 18 }
        #endif
    }
}

// MARK: - Continue Watching

struct OmniContinueWatchingRow: View {
    let items: [MediaItem]
    var onPlay: (MediaItem) -> Void
    var onRestart: (MediaItem) -> Void
    var onRemove: (MediaItem) -> Void
    /// Called when a card gains focus (tvOS), so Home can collapse its hero.
    var onFocusCard: (() -> Void)? = nil

    @AppStorage(OmniLayoutKey.smallContinueWatching) private var small = false
    @AppStorage(OmniLayoutKey.posterSize) private var posterSizeRaw = OmniPosterSize.medium.rawValue

    private var width: CGFloat {
        let size = small ? .small : (OmniPosterSize(rawValue: posterSizeRaw) ?? .medium)
        return OmniStyle.landscapeWidth(size)
    }

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                OmniRowHeader(title: "Continue Watching")
                    .accessibilityIdentifier("home.continue-watching.heading")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: OmniStyle.cardSpacing) {
                        ForEach(items) { item in
                            let trackerOnly = item.playbackURL.scheme == "nova-tracker"
                            Button { onPlay(item) } label: { card(item) }
                                .buttonStyle(OmniCardButtonStyle())
                                .onFocusChange { if $0 { onFocusCard?() } }
                                .accessibilityIdentifier("home.continue-watching.\(item.id.uuidString)")
                                .contextMenu {
                                    Button { onPlay(item) } label: {
                                        Label(trackerOnly ? "Choose Source" : (item.hasResumePoint ? "Resume" : "Play"), systemImage: "play.fill")
                                    }
                                    if !trackerOnly {
                                        Button { onRestart(item) } label: { Label("Start Over", systemImage: "gobackward") }
                                        Button(role: .destructive) { onRemove(item) } label: {
                                            Label("Remove from Home", systemImage: "xmark.circle")
                                        }
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, OmniStyle.edge)
                    .padding(.top, 5)
                    .padding(.bottom, 11)
                }
                .scrollClipDisabled()
                .accessibilityIdentifier("home.continue-watching.rail")
            }
        }
    }

    private func card(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                ResumeStillView(item: item) {
                    artwork(for: item)
                }
                .frame(width: width, height: width * 9 / 16)
                .clipped()

                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
                if item.hasResumePoint, item.duration != nil {
                    GeometryReader { geo in
                        Capsule().fill(.white.opacity(0.3))
                            .overlay(alignment: .leading) {
                                Capsule().fill(Theme.Colors.progressFill)
                                    .frame(width: max(4, geo.size.width * item.progressFraction))
                            }
                    }
                    .frame(height: 5)
                    .padding(12)
                }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: OmniStyle.cardRadius, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.seriesTitle ?? item.title)
                    .font(.appFont(titleSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let caption = caption(item) {
                    Text(caption)
                        .font(.appFont(titleSize * 0.8))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                if item.playbackURL.scheme == "nova-tracker" {
                    Label("Find a source", systemImage: "magnifyingglass")
                        .font(.appFont(titleSize * 0.76, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.displayTitle, marqueeRemaining(item)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(item.playbackURL.scheme == "nova-tracker" ? "Opens title to find a source" : "Plays from where you left off")
    }

    private func artwork(for item: MediaItem) -> some View {
        CachedAsyncImage(url: item.backdropURL ?? item.posterURL, maxPixel: 960) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            Theme.Colors.card.overlay {
                Image(systemName: item.isSeries ? "tv" : "film")
                    .font(.system(size: width * 0.1, weight: .light))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    private func caption(_ item: MediaItem) -> String? {
        if let episode = item.episode { return episode.label + (marqueeRemaining(item).map { " · \($0)" } ?? "") }
        return marqueeRemaining(item)
    }

    private var titleSize: CGFloat {
        #if os(tvOS)
        22
        #else
        Theme.isPad ? 15 : 13
        #endif
    }
}

private func marqueeRemaining(_ item: MediaItem) -> String? {
    guard item.playbackURL.scheme != "nova-tracker",
          item.hasResumePoint, let duration = item.duration, duration.isFinite,
          duration > item.lastPlayedPosition else { return nil }
    let seconds = duration - item.lastPlayedPosition
    let formatter = DateComponentsFormatter()
    formatter.allowedUnits = seconds < 60 ? [.second] : [.hour, .minute]
    formatter.unitsStyle = .abbreviated
    formatter.maximumUnitCount = 2
    guard let time = formatter.string(from: max(1, seconds.rounded(.up))) else { return nil }
    return String(localized: "\(time) left")
}

// MARK: - Catalog group cards (iPhone)

/// Omni iOS shows catalog groups as cards under the hero. Nova's version is a
/// compact glass tile with a symbol and a two-poster peek from the group.
struct OmniGroupCard: View {
    let title: String
    let systemImage: String
    var artwork: [URL] = []
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                HStack(spacing: -18) {
                    ForEach(Array(artwork.prefix(2).enumerated()), id: \.offset) { index, url in
                        CachedAsyncImage(url: url, maxPixel: 200) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Theme.Colors.card
                        }
                        .frame(width: 46, height: 69)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .rotationEffect(.degrees(index == 0 ? -8 : 6))
                        .shadow(color: .black.opacity(0.4), radius: 6, y: 3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 8)
                .padding(.trailing, 14)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: systemImage)
                        .font(.system(size: 18, weight: .semibold))
                    Text(title)
                        .font(.appFont(15, weight: .bold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(12)
            }
            .frame(width: 150, height: 92)
            .background { cardBackground }
            .clipShape(RoundedRectangle(cornerRadius: OmniStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(OmniCardButtonStyle())
        .accessibilityLabel(title)
    }

    @ViewBuilder
    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: OmniStyle.cardRadius, style: .continuous)
        if #available(iOS 26.0, macOS 26.0, tvOS 26.0, *) {
            shape.fill(Color.white.opacity(0.04)).glassEffect(.regular, in: shape)
        } else {
            shape.fill(Theme.Colors.card)
        }
    }
}

// MARK: - Expandable description

/// Omni iOS-style synopsis: three lines with a More/Less toggle.
struct OmniExpandableText: View {
    let text: String
    var lineLimit = 3
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.appFont(15))
                .foregroundStyle(.white.opacity(0.82))
                .lineLimit(expanded ? nil : lineLimit)
                .fixedSize(horizontal: false, vertical: true)
            if text.count > 140 {
                Button(expanded ? "Less" : "More") {
                    withAnimation(Theme.isReduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() }
                }
                .font(.appFont(14, weight: .bold))
                .foregroundStyle(AccentManager.fallback)
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? "Shows less of the description" : "Shows the full description")
            }
        }
    }
}
