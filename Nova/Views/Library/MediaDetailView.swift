//
//  MediaDetailView.swift
//  Nova
//
//  Detail sheet for a library item: backdrop, metadata, and actions
//  (Play / Resume, Start Over, Favorite, Remove).
//

import SwiftUI

struct MediaDetailView: View {
    let item: MediaItem
    let onPlay: () -> Void

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var progress: PlaybackProgressStore
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicAccent) private var accent

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                Theme.Colors.appBackground.ignoresSafeArea()
                backdrop(in: geo.size)

                ScrollView {
                    cinematicContent(in: geo.size)
                }
            }
        }
        .task(id: item.id) { await backfillArtIfNeeded() }
        // Sheets are attached once at the body level so each presentation binding has
        // exactly one owner. Duplicating them per layout branch caused "only
        // presenting a single sheet is supported" warnings and dropped presentations.
        .sheet(item: $bingeSeries) { series in
            BingeSettingsView(seriesTitle: series.value)
        }
        .sheet(isPresented: $showMetadataEditor) {
            NavigationStack { LibraryMetadataEditor(item: currentItem) }
        }
        .sheet(isPresented: $showFixMatch) {
            FixMatchView(item: item)
                .environmentObject(env)
                .environmentObject(library)
        }
    }

    // MARK: - Cinematic layout (glass card + tile grid)

    private func cinematicContent(in size: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: size.height * 0.30)

            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                Text(currentItem.title)
                    .font(Theme.Font.screenTitle())
                    .screenTitleStyle()
                    .foregroundStyle(Theme.Colors.textPrimary)

                // Year / episode line plus a source badge capsule.
                HStack(spacing: Theme.Spacing.sm) {
                    if !item.subtitleLine.isEmpty {
                        Text(item.subtitleLine)
                            .font(.appFont(20))
                            .foregroundStyle(Theme.Colors.textSecondary)
                        Text("•")
                            .foregroundStyle(Theme.Colors.textTertiary)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: item.sourceType.systemImage)
                        Text(item.sourceType.displayName)
                    }
                    .font(.appFont(16, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, Theme.Spacing.sm)
                    .padding(.vertical, 6)
                    .overlay(Capsule().strokeBorder(accent.opacity(0.5), lineWidth: 1))
                }

                metadataChips

                playbackMemoryNote

                // Full-width primary Play / Resume.
                FocusableButton(
                    title: item.hasResumePoint ? "Resume" : "Play",
                    systemImage: "play.fill",
                    prominent: true,
                    action: onPlay
                )
                .frame(maxWidth: .infinity)
                .padding(.top, Theme.Spacing.xs)

                if item.hasResumePoint {
                    FocusableButton(title: "Start Over", systemImage: "gobackward") {
                        progress.reset(for: item.id)
                        onPlay()
                    }
                    .frame(maxWidth: .infinity)
                }

                // Compact horizontal rail of secondary actions (small buttons, not
                // stacked). Scrolls if they exceed the width.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.sm) {
                        compactAction(currentItem.isFavorite ? "Unfavorite" : "Favorite",
                                      systemImage: currentItem.isFavorite ? "star.slash" : "star") {
                            library.toggleFavorite(item)
                        }
                        compactAction(library.isQueued(item) ? "In Queue" : "Queue",
                                      systemImage: library.isQueued(item) ? "text.badge.checkmark" : "text.badge.plus") {
                            library.isQueued(item) ? library.removeFromQueue(item) : library.addToQueue(item)
                        }
                        compactAction(currentItem.isHidden ? "Unhide" : "Hide",
                                      systemImage: currentItem.isHidden ? "eye" : "eye.slash") {
                            library.toggleHidden(item)
                        }
                        if let series = item.seriesTitle ?? (item.episode != nil ? item.title : nil) {
                            compactAction("Binge", systemImage: "slider.horizontal.3") {
                                bingeSeries = SeriesWrapper(value: series)
                            }
                        }
                        compactAction("Edit Details", systemImage: "pencil") {
                            showMetadataEditor = true
                        }
                        compactAction("Fix Match", systemImage: "wand.and.stars") {
                            showFixMatch = true
                        }
                        if env.downloads.isEligible(item) {
                            compactAction("Download", systemImage: "arrow.down.circle") {
                                _ = env.downloads.enqueue(item)
                                ToastCenter.shared.show("Download started")
                            }
                        }
                        compactAction("Remove", systemImage: "trash", destructive: true) {
                            library.remove(item)
                            dismiss()
                        }
                    }
                    .padding(.vertical, Theme.Spacing.xs)
                }
            }
            .padding(Theme.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.card * 1.5, style: .continuous)
                    .fill(.ultraThinMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card * 1.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.bottom, Theme.Spacing.lg)
        }
        .frame(minHeight: size.height, alignment: .bottom)
    }

    /// A compact horizontal action button: icon over a short label in a small pill.
    private func compactAction(_ title: String, systemImage: String,
                               destructive: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.appFont(20, weight: .semibold))
                Text(title)
                    .font(.appFont(14, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(destructive ? Theme.Colors.error : Theme.Colors.textPrimary)
            .frame(minWidth: 78)
            .padding(.vertical, Theme.Spacing.sm)
            .padding(.horizontal, Theme.Spacing.md)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(destructive ? AnyShapeStyle(Theme.Colors.error.opacity(0.12)) : AnyShapeStyle(Theme.Colors.cardGradient))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(destructive ? Theme.Colors.error.opacity(0.35) : Color.white.opacity(0.07), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(NovaListRowStyle())
    }

    /// A secondary action tile: accent icon, bold title, muted subtitle.
    private func actionTile(_ title: String, subtitle: String, systemImage: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: systemImage)
                    .font(.appFont(24, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.appFont(18, weight: .bold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(subtitle)
                        .font(.appFont(14))
                        .foregroundStyle(Theme.Colors.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
            .refinedCardBackground()
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(NovaListRowStyle())
    }

    /// Older library items (added before episodes used show art) may have an episode
    /// still as their poster, or no art at all. When such an item is opened, fetch the
    /// show's proper poster/backdrop from TMDB once and update it in the library so the
    /// grid and detail screens show clean artwork.
    private func backfillArtIfNeeded() async {
        let it = currentItem
        // Only episodes, only when we can identify the show on TMDB and have a key.
        guard it.episode != nil, let tmdb = it.contentID?.tmdb, env.tmdb.hasKey else { return }
        // Fetch the show's canonical poster/backdrop and adopt them if they differ from
        // what's stored (older items may hold an episode still instead of show art).
        guard let art = try? await env.tmdb.artwork(tmdbID: tmdb, isMovie: false) else { return }
        guard var updated = library.item(id: it.id), updated.contentID == it.contentID else { return }
        var changed = false
        if let poster = art.poster, updated.posterURL != poster, updated.editedFields?.contains(.poster) != true { updated.posterURL = poster; changed = true }
        if let backdrop = art.backdrop, updated.backdropURL != backdrop, updated.editedFields?.contains(.backdrop) != true { updated.backdropURL = backdrop; changed = true }
        if changed { library.update(updated) }
    }

    @ViewBuilder
    private var actionButtons: some View {
        let resume = item.hasResumePoint
        VStack(spacing: Theme.Spacing.sm) {
            FocusableButton(
                title: resume ? "Resume" : "Play",
                systemImage: "play.fill",
                prominent: true,
                action: onPlay
            )
            .frame(maxWidth: Theme.isCompact ? .infinity : 520)

            // Secondary actions as a compact horizontal rail of small buttons.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    if resume {
                        compactAction("Start Over", systemImage: "gobackward") {
                            progress.reset(for: item.id); onPlay()
                        }
                    }
                    compactAction(library.isQueued(item) ? "In Queue" : "Queue",
                                  systemImage: library.isQueued(item) ? "text.badge.checkmark" : "text.badge.plus") {
                        library.isQueued(item) ? library.removeFromQueue(item) : library.addToQueue(item)
                    }
                    compactAction(currentItem.isFavorite ? "Unfavorite" : "Favorite",
                                  systemImage: currentItem.isFavorite ? "star.slash" : "star") {
                        library.toggleFavorite(item)
                    }
                    compactAction(currentItem.isHidden ? "Unhide" : "Hide",
                                  systemImage: currentItem.isHidden ? "eye" : "eye.slash") {
                        library.toggleHidden(item)
                    }
                    if let series = item.seriesTitle ?? (item.episode != nil ? item.title : nil) {
                        compactAction("Binge", systemImage: "slider.horizontal.3") {
                            bingeSeries = SeriesWrapper(value: series)
                        }
                    }
                    compactAction("Fix Match", systemImage: "wand.and.stars") {
                        showFixMatch = true
                    }
                    if env.downloads.isEligible(item) {
                        compactAction("Download", systemImage: "arrow.down.circle") {
                            _ = env.downloads.enqueue(item)
                            ToastCenter.shared.show("Download started")
                        }
                    }
                    compactAction("Remove", systemImage: "trash", destructive: true) {
                        library.remove(item); dismiss()
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
            }
        }
        .frame(maxWidth: Theme.isCompact ? .infinity : 520)
    }

    @State private var bingeSeries: SeriesWrapper?
    @State private var showFixMatch = false
    @State private var showMetadataEditor = false

    // Re-read from store so favorite toggles reflect live.
    private var currentItem: MediaItem {
        library.item(id: item.id) ?? item
    }

    private func backdrop(in size: CGSize) -> some View {
        // Use the show's backdrop (16:9, fills the wide hero well) or its poster as a
        // fallback. Episode stills are deliberately avoided - they're cropped frames
        // that look wrong zoomed to fill the screen.
        let heroURL = currentItem.backdropURL ?? currentItem.posterURL
        return Group {
            if let url = heroURL {
                CachedAsyncImage(url: url, maxPixel: 1600) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Theme.Colors.card.shimmering()
                }
            } else {
                Theme.Colors.heroGradient
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .overlay(
            LinearGradient(
                colors: [.clear, Theme.Colors.background.opacity(0.6), Theme.Colors.background],
                startPoint: .top, endPoint: .bottom
            )
        )
        .ignoresSafeArea()
    }

    private var metadataChips: some View {
        HStack(spacing: Theme.Spacing.sm) {
            chip(item.sourceType.displayName, systemImage: item.sourceType.systemImage)
            if let res = item.metadata.resolution { chip(res) }
            if let codec = item.metadata.codec { chip(codec) }
            if let size = item.metadata.fileSize {
                chip(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
        }
    }

    /// Shows which engine last played this title successfully, so the user knows what
    /// to expect (and can choose the right engine up front rather than after a failure).
    @ViewBuilder
    private var playbackMemoryNote: some View {
        if let engine = PlayerMemory.engine(for: item) {
            let name = engine == .vlc ? "VLC" : "Apple Player"
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.Colors.success)
                Text("Last played successfully with \(name)")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .font(.appFont(16))
        }
    }

    private func chip(_ text: String, systemImage: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.appFont(18, weight: .medium))
        .foregroundStyle(Theme.Colors.textSecondary)
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

/// Wraps a series title so it can drive a sheet(item:) presentation.
private struct SeriesWrapper: Identifiable, Equatable {
    let value: String
    var id: String { value }
}


/// Edits Nova's library metadata while retaining playback progress and source identity.
struct LibraryMetadataEditor: View {
    let item: MediaItem
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var poster = ""
    @State private var backdrop = ""
    @State private var savedSubtitles: [SubtitleTrack] = []
    @State private var foundSubtitles: [SubtitleTrack] = []
    @State private var subtitleURL = ""
    @State private var lookingUpSubtitles = false
    @State private var lookingUpArtwork = false
    @State private var artworkMatches: [CatalogItem] = []
    @State private var original: MediaItem?
    @State private var suggesting = false
    @State private var message: String?

    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                TextField("Title", text: $title)
                Button("Suggest Title", systemImage: "sparkles") { Task { await suggestTitle() } }
                    .disabled(suggesting || original == nil)
                if suggesting { ProgressView("Finding a title…") }
                TextField("Poster URL", text: $poster)
                if !poster.isEmpty {
                    Button("Remove Poster", systemImage: "trash") { poster = "" }
                }
                TextField("Backdrop URL", text: $backdrop)
                if !backdrop.isEmpty {
                    Button("Remove Backdrop", systemImage: "trash") { backdrop = "" }
                }
                if env.tmdb.hasKey {
                    Button("Find Artwork", systemImage: "photo.on.rectangle") {
                        Task { await findArtwork() }
                    }
                    .disabled(lookingUpArtwork || cleanTitle.isEmpty)
                    if lookingUpArtwork { ProgressView("Searching for artwork…") }
                    ForEach(artworkMatches) { match in
                        Button("Use artwork from \(match.title)", systemImage: "photo") {
                            if let url = match.posterURL { poster = url.absoluteString }
                            if let url = match.backdropURL { backdrop = url.absoluteString }
                            artworkMatches = []
                        }
                    }
                }
                subtitleActions
                if let message { Text(message).foregroundStyle(Theme.Colors.textSecondary) }
                Button("Save", systemImage: "checkmark") { save() }
                    .disabled(cleanTitle.isEmpty || original == nil || suggesting)
                Button("Cancel", role: .cancel) { dismiss() }
            }
            .padding(Theme.Spacing.edge)
        }
        .navigationTitle("Edit Details")
        .onAppear {
            guard original == nil else { return }
            let item = library.item(id: item.id) ?? item
            original = item
            title = item.title
            poster = item.posterURL?.absoluteString ?? ""
            backdrop = item.backdropURL?.absoluteString ?? ""
            savedSubtitles = item.subtitles
        }
    }

    private var subtitleActions: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("Subtitles").font(.headline)
            ForEach(savedSubtitles.filter { !$0.isEmbedded }) { track in
                Button("Remove \(track.languageDisplay) (\(track.source))", systemImage: "minus.circle") {
                    savedSubtitles.removeAll { $0.id == track.id }
                }
            }
            #if !os(tvOS)
            TextField("Subtitle URL in the preferred language", text: $subtitleURL)
            Button("Add Subtitle URL", systemImage: "plus") { addSubtitleURL() }
                .disabled(subtitleURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #endif
            if let contentID = item.contentID {
                Button("Find Subtitles", systemImage: "magnifyingglass") {
                    Task { await findSubtitles(for: contentID) }
                }
                .disabled(lookingUpSubtitles)
            }
            if lookingUpSubtitles { ProgressView("Searching subtitle add-ons…") }
            ForEach(foundSubtitles.filter { track in
                !savedSubtitles.contains { $0.id == track.id || ($0.url != nil && $0.url == track.url) }
            }) { track in
                Button("Add \(track.languageDisplay) (\(track.source))", systemImage: "plus.circle") {
                    savedSubtitles.append(track)
                }
            }
        }
    }

    @MainActor
    private func findArtwork() async {
        guard !lookingUpArtwork else { return }
        lookingUpArtwork = true
        message = nil
        artworkMatches = []
        defer { lookingUpArtwork = false }
        do {
            let matches = try await env.tmdb.search(item.seriesTitle ?? cleanTitle)
            artworkMatches = Array(matches.filter { $0.posterURL != nil || $0.backdropURL != nil }.prefix(5))
            if artworkMatches.isEmpty { message = "No artwork matches found." }
        } catch {
            message = "Couldn't look up artwork."
        }
    }

    private func addSubtitleURL() {
        guard let url = webURL(subtitleURL) else {
            message = "Enter a valid HTTP or HTTPS subtitle URL."
            return
        }
        guard !savedSubtitles.contains(where: { $0.url == url }) else {
            message = "This subtitle is already listed."
            return
        }
        let language = settings.subtitleLanguage
        savedSubtitles.append(SubtitleTrack(language: language, languageDisplay: LanguageNames.display(for: language),
                                           url: url, source: "My Subtitles"))
        subtitleURL = ""
        message = nil
    }

    @MainActor
    private func findSubtitles(for contentID: ContentID) async {
        guard !lookingUpSubtitles else { return }
        lookingUpSubtitles = true
        message = nil
        defer { lookingUpSubtitles = false }
        foundSubtitles = await env.catalog.subtitles(for: contentID, episode: item.episode)
        if foundSubtitles.isEmpty { message = "No subtitle provider returned a match." }
    }

    @MainActor
    private func suggestTitle() async {
        suggesting = true
        message = nil
        defer { suggesting = false }
        let originalDraft = title
        let source = item.metadata.filename ?? item.title
        var candidate = MetadataParser.cleanTitle(from: source)
        if !SafeMode.isOn && AISearchService.isConfigured {
            let prompt = "Return only the clean movie or show title, without a year or release tags: \(source)"
            if let result = try? await AISearchService.rawTitles(for: prompt).first {
                candidate = result.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard title == originalDraft else { return }
        guard !candidate.isEmpty else { message = "No title suggestion found."; return }
        title = candidate
    }

    private func webURL(_ input: String, original: URL? = nil) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == original?.absoluteString { return original }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func save() {
        guard let item = original else { return }
        let newPoster = webURL(poster, original: item.posterURL)
        let newBackdrop = webURL(backdrop, original: item.backdropURL)
        guard poster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newPoster != nil,
              backdrop.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newBackdrop != nil else {
            message = "Enter a valid HTTP or HTTPS artwork URL."
            return
        }
        guard var current = library.item(id: item.id) else {
            message = "This item is no longer in the library."
            return
        }
        var edited = current.editedFields ?? []
        if cleanTitle != item.title {
            current.title = cleanTitle
            edited.insert(.title)
        }
        if poster != (item.posterURL?.absoluteString ?? "") {
            current.posterURL = newPoster
            edited.insert(.poster)
        }
        if backdrop != (item.backdropURL?.absoluteString ?? "") {
            current.backdropURL = newBackdrop
            edited.insert(.backdrop)
        }
        if savedSubtitles != item.subtitles {
            let originalIDs = Set(item.subtitles.map(\.id))
            let keptIDs = Set(savedSubtitles.map(\.id))
            let removedIDs = originalIDs.subtracting(keptIDs)
            current.subtitles.removeAll { removedIDs.contains($0.id) }
            for track in savedSubtitles where !originalIDs.contains(track.id) {
                if !current.subtitles.contains(where: { $0.id == track.id || ($0.url != nil && $0.url == track.url) }) {
                    current.subtitles.append(track)
                }
            }
            edited.insert(.subtitles)
        }
        current.editedFields = edited.isEmpty ? nil : edited
        library.update(current)
        guard library.item(id: item.id) == current else {
            message = library.lastPersistenceError ?? "Couldn't save these changes."
            return
        }
        dismiss()
    }
}
