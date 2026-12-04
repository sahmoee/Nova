//
//  AccountsView.swift
//  Nova
//
//  Native settings-style hub for external service accounts and API keys. Account
//  sign-ins are routed through each service's own authorization screen; manual keys
//  live in a separate group so setup does not feel like a credentials form first.
//

import SwiftUI
#if os(iOS)
import UIKit
import UserNotifications
import UniformTypeIdentifiers
import ZIPFoundation
#endif

struct AccountsView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.openURL) private var openURL

    @State private var tmdbKey = ""
    @State private var openSubtitlesKey = ""
    @State private var omdbKey = ""
    @State private var savedFlash = false
    @State private var importingNova = false

    private let config = AppConfig.shared

    var body: some View {
        SettingsScreen(title: "Accounts") {
            SettingsGroup(
                header: "Services",
                footer: "Sign in through the service's own authorization page. Nova stores account tokens in the device Keychain.",
                rows: serviceRows
            )

            SettingsGroup(
                header: "API Keys",
                footer: "Keys are stored securely in the device Keychain. Leave a field blank to keep its current value.",
                rows: apiKeyRows
            )
        }
        .dismissKeyboardOnTap()
    }

    private var serviceRows: [AnyView] {
        [
            AnyView(
                NavigationLink { SimklConnectView() } label: {
                    SettingsRow(
                        icon: "checkmark.seal",
                        color: Theme.Colors.iconRed,
                        title: "SIMKL",
                        detail: "Optional tracker",
                        showsChevron: true
                    )
                }
                .buttonStyle(.plain)
            ),
            AnyView(
                NavigationLink { TMDBAccountConnectView() } label: {
                    SettingsRow(
                        icon: "person.crop.circle",
                        color: Theme.Colors.iconRed,
                        title: "TMDB Account",
                        detail: "Watchlist tracker",
                        showsChevron: true
                    )
                }
                .buttonStyle(.plain)
            ),
            AnyView(
                NavigationLink { NovaTrackerDashboardView() } label: {
                    SettingsRow(
                        icon: "sparkles.tv.fill",
                        color: Theme.Colors.iconRed,
                        title: "Nova Tracker",
                        detail: "Stats, activity, lists and backup",
                        showsChevron: true
                    )
                }
                .buttonStyle(.plain)
            ),
            AnyView(
                Button {
                    guard !importingNova else { return }
                    importingNova = true
                    let others = env.trackers.providers.filter { $0.trackerID != .nova }
                    Task {
                        let n = await env.novaTracker.importEverything(from: others)
                        await MainActor.run {
                            importingNova = false
                            ToastCenter.shared.show("Imported \(n) into Nova Tracker", systemImage: "square.and.arrow.down")
                        }
                    }
                } label: {
                    SettingsRow(
                        icon: importingNova ? "hourglass" : "square.and.arrow.down",
                        color: Theme.Colors.iconRed,
                        title: importingNova ? "Importing…" : "Import to Nova Tracker",
                        detail: "Import watchlist, watched history and ratings into Nova",
                        showsChevron: false
                    )
                }
                .buttonStyle(.plain)
                .disabled(importingNova)
            ),
            AnyView(
                NavigationLink { RealDebridView() } label: {
                    SettingsRow(
                        icon: "arrow.down.circle.fill",
                        color: Theme.Colors.iconRed,
                        title: "Real-Debrid",
                        detail: realDebridDetail,
                        status: realDebridStatusColor
                    )
                }
                .buttonStyle(.plain)
            )
        ]
    }

    private var apiKeyRows: [AnyView] {
        var rows: [AnyView] = [
            AnyView(
                credentialRow(
                    icon: "photo.on.rectangle",
                    color: Theme.Colors.iconGraphite,
                    title: "TMDB",
                    subtitle: "Posters, search, descriptions, seasons, and episodes.",
                    text: $tmdbKey,
                    isPresent: config.isPresent(.tmdbAPIKey),
                    externalURL: "https://www.themoviedb.org/settings/api"
                )
            ),
            AnyView(
                credentialRow(
                    icon: "captions.bubble.fill",
                    color: Theme.Colors.iconSilver,
                    title: "OpenSubtitles",
                    subtitle: "Optional subtitle search provider.",
                    text: $openSubtitlesKey,
                    isPresent: config.isPresent(.openSubtitlesAPIKey),
                    externalURL: "https://www.opensubtitles.com/consumers"
                )
            ),
            AnyView(
                credentialRow(
                    icon: "star.bubble.fill",
                    color: Theme.Colors.iconSilver,
                    title: "OMDb",
                    subtitle: "Optional IMDb, Rotten Tomatoes, and Metacritic ratings.",
                    text: $omdbKey,
                    isPresent: config.isPresent(.omdbAPIKey),
                    externalURL: "https://www.omdbapi.com/apikey.aspx"
                )
            )
        ]

        rows.append(AnyView(saveRow))
        return rows
    }

    private var realDebridDetail: String {
        switch KeychainStore.shared.getResult(KeychainStore.realDebridTokenAccount) {
        case .success: return "Connected · Log out"
        case .failure(.itemNotFound): return "Log in"
        case .failure: return "Keychain access unavailable"
        }
    }

    private var realDebridStatusColor: Color {
        switch KeychainStore.shared.getResult(KeychainStore.realDebridTokenAccount) {
        case .success: return Theme.Colors.success
        case .failure: return Theme.Colors.textTertiary
        }
    }

    private func credentialRow(icon: String,
                               color: Color,
                               title: String,
                               subtitle: String,
                               text: Binding<String>,
                               isPresent: Bool,
                               externalURL: String) -> some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            HStack(alignment: .top, spacing: SettingsMetrics.rowSpacing) {
                SettingsIconTile(systemImage: icon, color: color)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.appFont(SettingsMetrics.title, weight: .semibold))
                            .foregroundStyle(Theme.Colors.textPrimary)
                        if isPresent {
                            Label("Set", systemImage: "checkmark.circle.fill")
                                .font(.appFont(SettingsMetrics.header, weight: .semibold))
                                .foregroundStyle(Theme.Colors.success)
                        }
                    }
                    Text(subtitle)
                        .font(.appFont(SettingsMetrics.header))
                        .foregroundStyle(Theme.Colors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button {
                    if let url = URL(string: externalURL) { openURL(url) }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.appFont(SettingsMetrics.chevron, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Colors.accent)
                .accessibilityLabel("Open \(title) key page")
            }

            SecureField(isPresent ? "Stored" : "Paste key", text: text)
                .textFieldStyle(.plain)
                .font(.appFont(SettingsMetrics.detail))
                .foregroundStyle(Theme.Colors.textPrimary)
                .padding(.horizontal, SettingsMetrics.rowSpacing)
                .padding(.vertical, SettingsMetrics.rowVPad)
                .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: SettingsMetrics.tileRadius, style: .continuous))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .textSelection(.enabled)
                #endif
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing + 2)
        .padding(.vertical, SettingsMetrics.rowVPad)
    }

    private var saveRow: some View {
        Button {
            save()
        } label: {
            SettingsRow(
                icon: savedFlash ? "checkmark.circle.fill" : "key.fill",
                color: savedFlash ? .green : .gray,
                title: savedFlash ? "Saved" : "Save API Keys",
                detail: hasInput ? nil : "No changes",
                showsChevron: false,
                tint: hasInput ? nil : Theme.Colors.textTertiary
            )
        }
        .buttonStyle(.plain)
        .disabled(!hasInput)
        .opacity(hasInput ? 1 : 0.65)
    }

    private var hasInput: Bool {
        ![tmdbKey, openSubtitlesKey, omdbKey]
            .allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func save() {
        let tmdb = tmdbKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let openSubtitles = openSubtitlesKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let omdb = omdbKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if !tmdb.isEmpty { config.set(tmdb, for: .tmdbAPIKey) }
        if !openSubtitles.isEmpty { config.set(openSubtitles, for: .openSubtitlesAPIKey) }
        if !omdb.isEmpty { config.set(omdb, for: .omdbAPIKey) }

        tmdbKey = ""
        openSubtitlesKey = ""
        omdbKey = ""
        ToastCenter.shared.show("API keys saved", systemImage: "key.fill")
        savedFlash = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { savedFlash = false }
        }
    }
}

struct NovaTrackerDashboardView: View {
    var isTabRoot = false
    @EnvironmentObject private var nav: NavigationCoordinator
    @EnvironmentObject private var env: AppEnvironment
    @State private var stats: NovaTrackerStats?
    @State private var syncHealth: NovaTrackerSyncHealth?
    @State private var activity: [NovaTrackerActivity] = []
    @State private var lists: [NovaTrackerList] = []
    @State private var newListName = ""
    @State private var loading = true
    @State private var listsUnavailable = false
    @State private var choosingTrackerBackup = false
    @State private var pendingTrackerRestore: Data?
    @State private var pendingTrackerSummary = ""
    @State private var confirmingTrackerRestore = false
    @State private var restoringTrackerBackup = false
    #if os(iOS)
    @State private var exportDocument: NovaTrackerBackupDocument?
    @State private var exporting = false
    @State private var choosingTraktArchive = false
    @State private var traktPreview: TraktArchivePreview?
    @State private var importingTraktArchive = false
    #endif

    var body: some View {
        SettingsScreen(title: dashboardTitle) {
            #if os(tvOS)
            if isTabRoot {
                Text("Nova Tracker")
                    .font(Theme.Font.sectionTitle())
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            #endif
            if isTabRoot {
                SettingsGroup(header: "Watch & Plan", rows: planningRows)
            }
            SettingsGroup(header: "Overview", footer: "Synced privately across your Nova devices.", rows: [AnyView(overview)])
            SettingsGroup(header: "Sync", footer: "Pending edits stay on this device until Tracker acknowledges them.", rows: [AnyView(syncStatus), AnyView(syncRetry)])
            SettingsGroup(header: "Tracker Tools", footer: "History is paged; Nova never treats the first page as your complete watch record.", rows: [
                AnyView(NavigationLink { NovaTrackerNextUpView() } label: {
                    SettingsRow(icon: "play.square.stack", color: Theme.Colors.iconRed,
                                title: "Next Up", detail: "One aired episode per series", showsChevron: true)
                }.buttonStyle(.plain)),
                AnyView(NavigationLink { NovaTrackerAvailabilityView() } label: {
                    SettingsRow(icon: "checkmark.circle", color: Theme.Colors.iconSilver,
                                title: "Watchlist Sources", detail: "Filter by known local availability", showsChevron: true)
                }.buttonStyle(.plain)),
                AnyView(NavigationLink { NovaTrackerRatingsView() } label: {
                    SettingsRow(icon: "star.square", color: Theme.Colors.iconRed,
                                title: "Rating Distribution", detail: "Current ratings and dated changes", showsChevron: true)
                }.buttonStyle(.plain)),
                AnyView(NavigationLink { NovaTrackerHistoryView() } label: {
                    SettingsRow(icon: "clock.arrow.circlepath", color: Theme.Colors.iconRed,
                                title: "Rewatch Timeline", detail: "Review and correct individual plays", showsChevron: true)
                }.buttonStyle(.plain)),
                AnyView(NavigationLink { NovaTrackerContinueView() } label: {
                    SettingsRow(icon: "play.rectangle.on.rectangle", color: Theme.Colors.iconRed,
                                title: "Continue Watching", detail: "Remote progress with source disclosure", showsChevron: true)
                }.buttonStyle(.plain))
            ])
            SettingsGroup(header: "Custom Lists", footer: "Make focused queues without changing watch status.", rows: listRows)
            SettingsGroup(header: "Recent Activity", footer: "The latest status, rating and playback changes.", rows: activityRows)
            #if os(iOS)
            SettingsGroup(header: "Import", footer: "One-way, local migration. Nova does not connect to Trakt or retain Trakt credentials.", rows: [AnyView(traktArchiveButton)])
            #endif
            #if os(iOS)
            SettingsGroup(header: "Portable Backup", footer: "Import merges a validated backup; it never replaces your Tracker data.", rows: [AnyView(backupButton), AnyView(restoreButton)])
            #else
            SettingsGroup(header: "Portable Backup", footer: "Export and merge backups on iPhone or iPad.", rows: [AnyView(backupButton)])
            #endif
        }
        .navigationDestination(for: PlanRoute.self, destination: planDestination)
        .task { await reload() }
        #if os(iOS)
        // Pull-to-refresh needs a drag gesture the Siri Remote doesn't have.
        .refreshable { await reload() }
        #endif
        #if os(iOS)
        .fileExporter(isPresented: $exporting,
                      document: exportDocument,
                      contentType: .json,
                      defaultFilename: "Nova-Tracker-Backup") { result in
            if case .failure = result { ToastCenter.shared.show("Backup could not be saved", systemImage: "exclamationmark.triangle") }
        }
        .fileImporter(isPresented: $choosingTraktArchive,
                      allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await prepareTraktArchive(url) }
        }
        .fileImporter(isPresented: $choosingTrackerBackup,
                      allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  bytes > 0, bytes <= 24 * 1024 * 1024,
                  let data = try? Data(contentsOf: url), data.count == bytes else {
                ToastCenter.shared.show("Choose a Nova Tracker backup under 24 MB", systemImage: "exclamationmark.triangle")
                return
            }
            guard let summary = NovaTrackerBackupPreview.summary(data) else {
                ToastCenter.shared.show("Invalid or unsupported Tracker backup; nothing was sent", systemImage: "exclamationmark.triangle")
                return
            }
            pendingTrackerRestore = data
            pendingTrackerSummary = summary
            confirmingTrackerRestore = true
        }
        .alert("Merge Tracker backup?", isPresented: $confirmingTrackerRestore) {
            Button("Merge Backup") { Task { await restoreTrackerBackup() } }
            Button("Cancel", role: .cancel) { pendingTrackerRestore = nil }
        } message: {
            Text("\(pendingTrackerSummary) Nova validates every section before one atomic merge. Newer Tracker values are preserved.")
        }
        .sheet(item: $traktPreview) { preview in
            TraktArchivePreviewView(preview: preview,
                                    importing: importingTraktArchive,
                                    cancel: { traktPreview = nil },
                                    importAction: { Task { await importTraktArchive(preview) } })
        }
        #endif
    }

    private var dashboardTitle: String {
        #if os(tvOS)
        if isTabRoot { return "" }
        #endif
        return "Nova Tracker"
    }

    private enum PlanRoute: Hashable {
        case watchlist, calendar
        #if os(iOS)
        case reminders
        #endif
    }

    @ViewBuilder private func planDestination(_ route: PlanRoute) -> some View {
        switch route {
        case .watchlist: TrackerWatchlistView()
        case .calendar: AiringCalendarView()
        #if os(iOS)
        case .reminders: TrackerRemindersView()
        #endif
        }
    }

    private var planningRows: [AnyView] {
        var rows: [AnyView] = [
            AnyView(Button { nav.handle(.tab(.discover)) } label: {
                SettingsRow(icon: "plus.circle", color: Theme.Colors.iconRed,
                            title: "Find a Title", detail: "Search movies and shows",
                            showsChevron: true)
            }.buttonStyle(.plain)),
            AnyView(NavigationLink(value: PlanRoute.watchlist) {
                SettingsRow(icon: "bookmark", color: Theme.Colors.iconSilver,
                            title: "Watchlist", detail: "Edit status and ratings",
                            showsChevron: true)
            }.buttonStyle(.plain)),
            AnyView(NavigationLink(value: PlanRoute.calendar) {
                SettingsRow(icon: "calendar", color: Theme.Colors.iconSilver,
                            title: "Release Calendar", detail: "Episodes and upcoming watchlist movies",
                            showsChevron: true)
            }.buttonStyle(.plain))
        ]
        #if os(iOS)
        rows.append(AnyView(NavigationLink(value: PlanRoute.reminders) {
            SettingsRow(icon: "bell", color: Theme.Colors.iconSilver,
                        title: "Reminders", detail: "Set or edit alerts",
                        showsChevron: true)
        }.buttonStyle(.plain)))
        #endif
        return rows
    }

    private var overview: some View {
        Group {
            if let stats {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 12) {
                    trackerMetric("Watching", stats.watching)
                    trackerMetric("Watchlist", stats.watchlist)
                    trackerMetric("Completed", stats.completed)
                    trackerMetric("Rated", stats.rated)
                    trackerMetric("Collection", stats.collected ?? 0)
                    trackerMetric("Favorites", stats.favorites ?? 0)
                    trackerMetric("Plays", stats.plays ?? 0)
                    trackerMetric("Hours", (stats.minutesWatched ?? 0) / 60)
                }
                .padding(.vertical, 8)
            } else {
                HStack {
                    if loading { ProgressView() }
                    Text(loading ? "Connecting…" : "Tracker unavailable")
                }
                .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing)
    }

    private var syncStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(syncHealth?.lastSuccess.map { "Last complete sync: \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "No complete sync recorded")
            Text("Pending edits: \(syncHealth?.pending ?? 0)")
            if let issue = syncHealth?.issue { Text(issue).foregroundStyle(Theme.Colors.textSecondary) }
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing)
        .padding(.vertical, 8)
    }

    private var syncRetry: some View {
        Button { Task { await env.novaTracker.sync(); await reload() } } label: {
            SettingsRow(icon: "arrow.clockwise", color: Theme.Colors.iconRed,
                        title: "Retry Tracker Sync", detail: "Send pending edits and load changes", showsChevron: false)
        }
        .buttonStyle(.plain)
    }

    private func trackerMetric(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(value)").font(.appFont(24, weight: .bold)).foregroundStyle(Theme.Colors.accent)
            Text(title).font(.appFont(SettingsMetrics.header)).foregroundStyle(Theme.Colors.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var listRows: [AnyView] {
        var rows = lists.map { list in
            AnyView(NavigationLink {
                NovaTrackerListView(list: list) { await reloadLists() }
            } label: {
                SettingsRow(icon: "list.bullet", color: Theme.Colors.iconSilver,
                            title: list.name, detail: "\(list.itemCount) titles", showsChevron: true)
            }.buttonStyle(.plain))
        }
        if listsUnavailable {
            rows.append(AnyView(Button("Lists unavailable. Retry") { Task { await reloadLists() } }))
        }
        rows.append(AnyView(HStack {
            TextField("New list name", text: $newListName)
                .textFieldStyle(.plain)
            Button("Create") { Task { await createList() } }
                .buttonStyle(FocusableButtonStyle(prominent: true))
                .disabled(newListName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.padding(.horizontal, SettingsMetrics.rowSpacing).padding(.vertical, 8)))
        return rows
    }

    private var activityRows: [AnyView] {
        if activity.isEmpty {
            return [AnyView(SettingsRow(icon: "clock", color: Theme.Colors.iconSilver,
                                       title: "No activity yet", detail: "Play, rate or track a title to begin", showsChevron: false))]
        }
        return activity.prefix(20).map { item in
            AnyView(SettingsRow(icon: activityIcon(item.kind), color: Theme.Colors.iconSilver,
                                title: item.title ?? "Tracked title",
                                detail: item.kind.replacingOccurrences(of: "_", with: " ").capitalized,
                                showsChevron: false))
        }
    }

    private var backupButton: some View {
        Button {
            Task {
                guard let data = await env.novaTracker.portableBackup() else {
                    ToastCenter.shared.show("Backup unavailable", systemImage: "exclamationmark.triangle")
                    return
                }
                #if os(iOS)
                exportDocument = NovaTrackerBackupDocument(data: data)
                exporting = true
                #else
                ToastCenter.shared.show("Backup ready on iPhone or iPad", systemImage: "checkmark.circle")
                #endif
            }
        } label: {
            SettingsRow(icon: "square.and.arrow.up", color: Theme.Colors.iconRed,
                        title: "Export Tracker Backup", detail: "Statuses, ratings, playback and lists", showsChevron: false)
        }
        .buttonStyle(.plain)
    }

    private var restoreButton: some View {
        Button { choosingTrackerBackup = true } label: {
            SettingsRow(icon: "square.and.arrow.down", color: Theme.Colors.iconRed,
                        title: restoringTrackerBackup ? "Merging Backup…" : "Merge Tracker Backup",
                        detail: "Validate first; newer values stay", showsChevron: false)
        }
        .buttonStyle(.plain)
        .disabled(restoringTrackerBackup)
    }

    private func restoreTrackerBackup() async {
        guard let data = pendingTrackerRestore, !restoringTrackerBackup else { return }
        restoringTrackerBackup = true
        let result = await env.novaTracker.restorePortableBackup(data)
        restoringTrackerBackup = false
        pendingTrackerRestore = nil
        switch result {
        case .applied:
            await env.novaTracker.sync()
            await reload()
            ToastCenter.shared.show("Tracker backup merged", systemImage: "checkmark.circle.fill")
        case .rejected:
            ToastCenter.shared.show("Backup was rejected before changes", systemImage: "exclamationmark.triangle")
        case .uncertain:
            ToastCenter.shared.show("Restore outcome uncertain. Retry is safe.", systemImage: "questionmark.circle")
        }
    }

    #if os(iOS)
    private var traktArchiveButton: some View {
        Button {
            choosingTraktArchive = true
        } label: {
            SettingsRow(icon: "archivebox.fill", color: Theme.Colors.iconRed,
                        title: "Import Trakt Data ZIP",
                        detail: "Preview and merge history, watchlist, collection and ratings",
                        showsChevron: false)
        }
        .buttonStyle(.plain)
        .disabled(importingTraktArchive)
    }

    private func prepareTraktArchive(_ url: URL) async {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let preview = try await Task.detached(priority: .userInitiated) {
                try TraktArchiveParser.parse(url: url)
            }.value
            guard !preview.items.isEmpty else {
                ToastCenter.shared.show("No supported Trakt records found", systemImage: "exclamationmark.triangle")
                return
            }
            traktPreview = preview
        } catch {
            ToastCenter.shared.show("Archive could not be read", systemImage: "exclamationmark.triangle")
        }
    }

    private func importTraktArchive(_ preview: TraktArchivePreview) async {
        guard !importingTraktArchive else { return }
        importingTraktArchive = true
        let result = await env.novaTracker.importArchive(preview.items)
        importingTraktArchive = false
        traktPreview = nil
        await reload()
        let message = result.failed == 0
            ? "Imported \(result.imported) into Nova Tracker"
            : "Imported \(result.imported); \(result.failed) could not be saved"
        ToastCenter.shared.show(message, systemImage: result.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle")
    }
    #endif

    private func reload() async {
        loading = true
        syncHealth = await env.novaTracker.syncHealth()
        async let loadedStats = env.novaTracker.trackerStats()
        async let loadedActivity = env.novaTracker.recentActivity()
        async let loadedLists: Void = reloadLists()
        let result = await (loadedStats, loadedActivity, loadedLists)
        stats = result.0; activity = result.1; loading = false
    }

    private func reloadLists() async {
        do {
            lists = try await env.novaTracker.loadCustomLists()
            listsUnavailable = false
        } catch {
            listsUnavailable = true
        }
    }

    private func createList() async {
        let name = newListName
        guard await env.novaTracker.createCustomList(named: name) else {
            ToastCenter.shared.show("List could not be created", systemImage: "exclamationmark.triangle")
            return
        }
        newListName = ""
        await reloadLists()
    }

    private func activityIcon(_ kind: String) -> String {
        if kind == "rating" { return "star.fill" }
        if kind.hasPrefix("scrobble") { return "play.circle.fill" }
        return "checkmark.circle.fill"
    }
}

private struct TrackerWatchlistView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var items: [CatalogItem] = []
    @State private var loading = true

    var body: some View {
        List {
            if loading && items.isEmpty {
                ProgressView("Loading watchlist…")
            } else if items.isEmpty {
                Text("No titles loaded. Use Find a Movie or Show to add a title, or try reloading.")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            ForEach(items) { item in
                NavigationLink { ContentDetailView(item: item) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                        Text(item.isSeries ? "Show" : "Movie")
                            .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
            }
            Button("Reload Watchlist") { Task { await load() } }
                .disabled(loading)
        }
        .navigationTitle("Watchlist")
        .task { await load() }
        #if os(iOS)
        .refreshable { await load() }
        #endif
    }

    private func load() async {
        loading = true
        items = await env.trackers.watchlist()
        loading = false
    }
}

#if os(iOS)
private struct TrackerRemindersView: View {
    @EnvironmentObject private var env: AppEnvironment
    private static let prefix = "novaTracker.watchReminder."
    private struct Reminder: Identifiable {
        let id: String
        let title: String
        let date: Date
    }

    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var reminders: [Reminder] = []
    @State private var draft: Reminder?
    @State private var title = ""
    @State private var date = Date()
    @State private var showingEditor = false
    @State private var saving = false
    @State private var message: String?
    @State private var permissionDenied = false
    @State private var airTime = Date()
    @State private var streamAlerts = true
    @State private var airTimeSaving = false

    var body: some View {
        List {
            Section {
                Button("Add Reminder", systemImage: "plus") { edit(nil) }
                if permissionDenied {
                    Button("Open Notification Settings", systemImage: "gear") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                if reminders.isEmpty {
                    Text("No upcoming watch reminders").foregroundStyle(Theme.Colors.textSecondary)
                }
                ForEach(reminders) { reminder in
                    Button { edit(reminder) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(reminder.title)
                            Text(reminder.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        }
                    }
                }
            } header: {
                Text("Watch Reminders")
            } footer: {
                Text("Set a date and time for any movie or show. These one-time reminders are stored on this device.")
            }
            Section {
                DatePicker("Air Date Alert Time", selection: $airTime, displayedComponents: .hourAndMinute)
                Button(airTimeSaving ? "Saving…" : "Save Alert Time") {
                    Task {
                        airTimeSaving = true
                        defer { airTimeSaving = false }
                        let time = Calendar.current.dateComponents([.hour, .minute], from: airTime)
                        await env.episodeNotifier.setAirDateMinute((time.hour ?? 9) * 60 + (time.minute ?? 0))
                        ToastCenter.shared.show("Alert time saved", systemImage: "checkmark")
                    }
                }
                .disabled(airTimeSaving)
                Toggle("Notify When an Episode Is Streamable", isOn: $streamAlerts)
                    .onChange(of: streamAlerts) { _, enabled in env.episodeNotifier.setStreamAlerts(enabled) }
            } header: {
                Text("Episode Alerts")
            } footer: {
                Text("Turn on air date alerts from a show’s details. Streamable alerts are separate and depend on sources Nova can verify.")
            }
        }
        .navigationTitle("Reminders")
        .task {
            let minute = env.episodeNotifier.airDateMinute
            airTime = Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
            streamAlerts = env.episodeNotifier.streamAlertsEnabled
        }
        .task(id: phase) { if phase == .active { await reload() } }
        .sheet(isPresented: $showingEditor) {
            NavigationStack {
                Form {
                    TextField("Movie or show title", text: $title)
                    DatePicker("Notify me", selection: $date, in: Date()...,
                               displayedComponents: [.date, .hourAndMinute])
                    if let message {
                        Text(message).foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently)
                    }
                    if let draft {
                        Button("Remove Reminder", role: .destructive) {
                            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [draft.id])
                            reminders.removeAll { $0.id == draft.id }
                            showingEditor = false
                        }
                        .disabled(saving)
                    }
                }
                .navigationTitle(draft == nil ? "Add Reminder" : "Edit Reminder")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingEditor = false }.disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { Task { await save() } }
                            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
                    }
                }
            }
            .interactiveDismissDisabled(saving)
        }
    }

    private func edit(_ reminder: Reminder?) {
        draft = reminder
        title = reminder?.title ?? ""
        date = max(reminder?.date ?? Date().addingTimeInterval(3_600), Date())
        message = nil
        showingEditor = true
    }

    private func reload() async {
        let center = UNUserNotificationCenter.current()
        permissionDenied = await center.notificationSettings().authorizationStatus == .denied
        let requests = await center.pendingNotificationRequests()
        reminders = requests.compactMap { request in
            guard request.identifier.hasPrefix(Self.prefix),
                  let trigger = request.trigger as? UNCalendarNotificationTrigger,
                  let date = trigger.nextTriggerDate() else { return nil }
            return Reminder(id: request.identifier, title: request.content.body, date: date)
        }.sorted { $0.date < $1.date }
    }

    private func save() async {
        guard !saving else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= 200 else {
            message = "Enter a title with 200 characters or fewer."; return
        }
        saving = true
        defer { saving = false }
        let center = UNUserNotificationCenter.current()
        do {
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            }
            let authorization = await center.notificationSettings().authorizationStatus
            guard authorization == .authorized || authorization == .provisional || authorization == .ephemeral else {
                permissionDenied = true
                message = "Allow notifications in Settings to save this reminder."; return
            }
            if draft == nil {
                let pending = await center.pendingNotificationRequests()
                guard pending.count < 60 else {
                    message = "Too many pending notifications. Remove a reminder before adding another."; return
                }
            }
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            guard let next = trigger.nextTriggerDate(), next > Date() else {
                message = "Choose a future date and time."; return
            }
            let content = UNMutableNotificationContent()
            content.title = "Time to watch"
            content.body = cleanTitle
            content.sound = .default
            let id = draft?.id ?? Self.prefix + UUID().uuidString
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            await reload()
            showingEditor = false
        } catch {
            message = "Nova couldn’t save this reminder. Try again."
        }
    }
}
#endif

private struct NovaTrackerRatingsView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var ratings: [(value: Int, updatedAt: Date)] = []
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        List {
            Section("Current ratings") {
                if loading { ProgressView("Loading ratings…") }
                if failed { Text("Ratings unavailable. Try again later.") }
                ForEach((1...10).reversed(), id: \.self) { value in
                    LabeledContent("\(value)/10", value: "\(ratings.filter { $0.value == value }.count)")
                }
            }
            Section("Dated changes") {
                LabeledContent("Updated this month", value: "\(countForMonth(0))")
                LabeledContent("Updated last month", value: "\(countForMonth(-1))")
                Text("Counts use each current rating's last update date, not a full rating-change diary. Cleared ratings are excluded. Scope: portable Tracker backup; \(TimeZone.current.identifier) time zone.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .navigationTitle("Ratings")
        .task { await load() }
    }

    private func countForMonth(_ offset: Int) -> Int {
        let calendar = Calendar.current
        guard let month = calendar.date(byAdding: .month, value: offset, to: Date()),
              let range = calendar.dateInterval(of: .month, for: month) else { return 0 }
        return ratings.filter { range.contains($0.updatedAt) }.count
    }

    private func load() async {
        guard let data = await env.novaTracker.portableBackup(),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = root["ratings"] as? [[String: Any]] else {
            failed = true; loading = false; return
        }
        ratings = rows.compactMap { row in
            guard let value = row["rating"] as? Int, (1...10).contains(value),
                  let stamp = row["updated_at"] as? Double else { return nil }
            return (value, Date(timeIntervalSince1970: stamp / 1000))
        }
        loading = false
    }
}

private struct NovaTrackerAvailabilityView: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject private var smbShares = SMBSharesModel.shared
    @State private var titles: [CatalogItem] = []
    @State private var onlyKnown = false
    @State private var loading = true

    private func localSources(_ title: CatalogItem) -> [String] {
        TrackerSourceAvailability.labels(for: title, items: env.library.items,
                                         smbShareIDs: Set(smbShares.shares.map(\.id)),
                                         serverIDs: Set(env.mediaServers.connections.map(\.id)))
    }

    var body: some View {
        List {
            Section("Configured sources") {
                Toggle("Show only titles found in my library", isOn: $onlyKnown)
                Text("This checks saved library sources only. Unknown means Nova has not verified availability; no source is probed here.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
            Section("Watchlist") {
                if loading { ProgressView("Loading watchlist…") }
                ForEach(titles.filter { !onlyKnown || !localSources($0).isEmpty }) { title in
                    NavigationLink { ContentDetailView(item: title) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title.title)
                            Text(localSources(title).isEmpty ? "Availability unknown" : "Saved source: " + localSources(title).joined(separator: ", ") + " · connection unverified")
                                .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        }
                    }
                }
                if !loading && titles.isEmpty { Text("No watchlist titles loaded") }
            }
        }
        .navigationTitle("Watchlist Sources")
        .task {
            titles = (try? await env.novaTracker.watchlist()) ?? []
            loading = false
        }
    }
}

private struct NovaTrackerNextUpView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var queue: [(series: CatalogItem, episode: EpisodeInfo)] = []
    @State private var loading = true

    var body: some View {
        List {
            Section("Next Up") {
                Text("One known aired episode per series, based on this device's episode progress. Opening a title never starts playback.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                if loading { ProgressView("Finding next episodes…") }
                ForEach(queue, id: \.series.contentID.stableKey) { row in
                    NavigationLink { ContentDetailView(item: row.series) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.series.title)
                            Text("\(row.episode.label) · \(EpisodeSpoilerPolicy.displayTitle(row.episode, in: row.series, library: env.library))")
                                .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        }
                    }
                }
                if !loading && queue.isEmpty { Text("No eligible next episodes found") }
            }
        }
        .navigationTitle("Next Up")
        .task { await load() }
    }

    private func load() async {
        var seen = Set<String>()
        var result: [(series: CatalogItem, episode: EpisodeInfo)] = []
        for local in env.library.items where local.isSeries {
            let series = local.asCatalogItem()
            guard !series.contentID.stableKey.hasPrefix("unknown:"),
                  seen.insert(series.contentID.stableKey).inserted,
                  let latest = env.library.latestPlayedEpisode(imdb: series.contentID.imdb, tmdb: series.contentID.tmdb),
                  let hydrated = try? await env.tmdb.hydrateSeries(series) else { continue }
            let candidate: EpisodeInfo?
            if env.library.isEpisodeInProgress(imdb: series.contentID.imdb, tmdb: series.contentID.tmdb,
                                               season: latest.season, number: latest.number) {
                candidate = hydrated.allEpisodes.first { $0.season == latest.season && $0.number == latest.number }
            } else if env.library.isEpisodeWatched(imdb: series.contentID.imdb, tmdb: series.contentID.tmdb,
                                                    season: latest.season, number: latest.number) {
                candidate = env.catalog.nextEpisode(after: latest, in: hydrated)
            } else { candidate = nil }
            if let candidate, candidate.season > 0,
               let airDate = candidate.airDate, airDate <= Date() {
                result.append((hydrated, candidate))
            }
        }
        queue = result.sorted { $0.series.title.localizedStandardCompare($1.series.title) == .orderedAscending }
        loading = false
    }
}

private struct NovaTrackerHistoryView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var plays: [NovaTrackerHistoryItem] = []
    @State private var cursor: String?
    @State private var complete = false
    @State private var loading = true
    @State private var selected: NovaTrackerHistoryItem?
    @State private var period = 0

    var body: some View {
        List {
            Section("Period statistics") {
                Picker("Period", selection: $period) {
                    Text("Week").tag(0); Text("Month").tag(1); Text("Year").tag(2)
                }
                LabeledContent("Plays", value: "\(periodPlays.count)")
                LabeledContent("Hours watched", value: String(format: "%.1f", periodPlays.compactMap(\.duration).reduce(0, +) / 3600))
                Text("\(complete ? "All Tracker plays loaded" : "Loaded pages only") · \(TimeZone.current.identifier) time zone. Durations exclude plays without a known duration.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
            Section("Watch history") {
                Text(complete ? "All available Tracker history is loaded." : "More history is available. Load it before using totals as complete.")
                    .foregroundStyle(Theme.Colors.textSecondary)
                ForEach(plays) { play in
                    Button { selected = play } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(play.title ?? "Tracked title")
                            Text(play.season >= 0 ? "S\(play.season) E\(play.episode) · \(Date(timeIntervalSince1970: play.watchedAt / 1000).formatted(date: .abbreviated, time: .shortened))" : Date(timeIntervalSince1970: play.watchedAt / 1000).formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        }
                    }.buttonStyle(.plain)
                }
                if !complete { Button(loading ? "Loading…" : "Load more") { Task { await load() } }.disabled(loading) }
            }
        }
        .navigationTitle("Rewatch Timeline")
        .task { await load() }
        .alert("Remove this play?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            Button("Remove Play", role: .destructive) { Task { await removeSelected() } }
            Button("Cancel", role: .cancel) { selected = nil }
        } message: { Text("Only this selected play is removed. A retry is safe if the connection fails.") }
    }

    private var periodPlays: [NovaTrackerHistoryItem] {
        let calendar = Calendar.current
        let component: Calendar.Component = period == 0 ? .weekOfYear : period == 1 ? .month : .year
        guard let interval = calendar.dateInterval(of: component, for: Date()) else { return [] }
        return plays.filter { interval.contains(Date(timeIntervalSince1970: $0.watchedAt / 1000)) }
    }

    private func load() async {
        guard !loading || plays.isEmpty else { return }; loading = true
        defer { loading = false }
        guard let page = await env.novaTracker.watchHistoryPage(cursor: cursor) else { return }
        plays.append(contentsOf: page.items); cursor = page.nextCursor; complete = page.complete
    }
    private func removeSelected() async {
        guard let play = selected else { return }; selected = nil
        if await env.novaTracker.deleteHistoryPlay(play.id) { plays.removeAll { $0.id == play.id } }
        else { ToastCenter.shared.show("Play was not removed", systemImage: "exclamationmark.triangle") }
    }
}

private struct NovaTrackerContinueView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var items: [ContinueEntry] = []
    @State private var conflicts: [String: (library: ContinueEntry, tracker: ContinueEntry)] = [:]
    @State private var loading = true
    private struct ContinueEntry: Identifiable {
        let id: String
        let title: String
        let episode: String?
        let percent: Int
        let source: String
        let updatedAt: Date
        let catalog: CatalogItem?
    }
    var body: some View {
        List {
            Section("Merged progress") {
                Text("One most recently watched episode per show, and one position per movie. Library includes iCloud checkpoints already applied on this device; Tracker returns up to 200 recent positions. Tracker-only titles have no promised play source.")
                    .foregroundStyle(Theme.Colors.textSecondary)
                if loading { ProgressView("Loading progress…") }
                ForEach(items) { item in
                    HStack {
                        NavigationLink {
                            if let catalog = item.catalog { ContentDetailView(item: catalog) }
                            else { Text("This Tracker title has no stable catalog identity on this device.") }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                Text("\(item.episode.map { "\($0) · " } ?? "")\(item.percent)% · \(item.source)")
                                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                            }
                        }
                        if conflicts[item.id] != nil {
                            Menu("Progress source") {
                                Button("Use library position") { chooseAuthority("library", for: item.id) }
                                Button("Use Tracker position") { chooseAuthority("tracker", for: item.id) }
                            }
                        }
                    }
                }
                if !loading && items.isEmpty { Text("No progress yet") }
            }
        }.navigationTitle("Continue Watching")
            .task { await load() }
    }

    private func load() async {
        var merged: [String: ContinueEntry] = [:]
        var choices: [String: (library: ContinueEntry, tracker: ContinueEntry)] = [:]
        for local in env.library.items where local.hasResumePoint && !local.isHidden {
            let key = local.contentKey
            let percent = local.duration.flatMap { $0 > 0 ? Int(100 * local.lastPlayedPosition / $0) : nil } ?? 0
            merged[key] = ContinueEntry(id: key, title: local.seriesTitle ?? local.title,
                                        episode: local.episode?.label, percent: min(99, max(0, percent)),
                                        source: "Library (including applied iCloud)",
                                        updatedAt: local.lastPlayedDate ?? .distantPast,
                                        catalog: local.asCatalogItem())
        }
        for remote in await env.novaTracker.continueWatching() {
            let type: ContentType = remote.mediaType == "show" ? .series : .movie
            let cid = ContentID(imdb: remote.imdb, tmdb: remote.tmdb, type: type)
            guard !cid.stableKey.hasPrefix("unknown:") else { continue }
            let key = cid.stableKey + (remote.season >= 0 ? "|s\(remote.season)e\(remote.episode)" : "")
            let date = Date(timeIntervalSince1970: remote.updatedAt / 1000)
            let catalog = CatalogItem(contentID: cid, title: remote.title ?? "Tracked title", year: remote.year)
            let tracker = ContinueEntry(id: key, title: remote.title ?? "Tracked title",
                                        episode: remote.season >= 0 ? "S\(remote.season)E\(remote.episode)" : nil,
                                        percent: min(99, max(0, Int(remote.position))), source: "Nova Tracker",
                                        updatedAt: date, catalog: catalog)
            if let current = merged[key], current.source.hasPrefix("Library") {
                choices[key] = (current, tracker)
                let preferred = UserDefaults.standard.string(forKey: "nova.continueAuthority.\(key)")
                merged[key] = preferred == "library" ? current : preferred == "tracker" ? tracker
                    : (current.updatedAt >= tracker.updatedAt ? current : tracker)
            } else { merged[key] = tracker }
        }
        conflicts = choices
        let ranked = merged.values.sorted {
            let lhs = choices[$0.id].map { max($0.library.updatedAt, $0.tracker.updatedAt) } ?? $0.updatedAt
            let rhs = choices[$1.id].map { max($0.library.updatedAt, $0.tracker.updatedAt) } ?? $1.updatedAt
            if lhs != rhs { return lhs > rhs }
            return $0.id < $1.id
        }
        items = ContinueWatchingPolicy.titleGroups(contentIDs: ranked.map { $0.catalog?.contentID },
                                                   fallbackKeys: ranked.map(\.id))
            .compactMap { $0.first.map { ranked[$0] } }
        loading = false
    }

    private func chooseAuthority(_ source: String, for key: String) {
        guard let pair = conflicts[key], let index = items.firstIndex(where: { $0.id == key }) else { return }
        UserDefaults.standard.set(source, forKey: "nova.continueAuthority.\(key)")
        items[index] = source == "library" ? pair.library : pair.tracker
    }
}

private struct NovaTrackerListView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    let list: NovaTrackerList
    let onChanged: @MainActor () async -> Void

    @State private var name: String
    @State private var savedName: String
    @State private var items: [CatalogItem] = []
    @State private var loading = true
    @State private var working = false
    @State private var error: String?
    @State private var confirmingDelete = false
    @State private var titleSearch = ""
    @State private var titleOrder = 0
    @State private var seriesOnly = false

    init(list: NovaTrackerList, onChanged: @escaping @MainActor () async -> Void) {
        self.list = list
        self.onChanged = onChanged
        _name = State(initialValue: list.name)
        _savedName = State(initialValue: list.name)
    }

    var body: some View {
        SettingsScreen(title: savedName) {
            SettingsGroup(header: "List", rows: [AnyView(nameRow), AnyView(deleteButton)])
            SettingsGroup(header: "Find and order", rows: [AnyView(listControls)])
            SettingsGroup(header: "Titles", rows: titleRows)
        }
        .task { await reload() }
        .alert("Delete this list?", isPresented: $confirmingDelete) {
            Button("Delete List", role: .destructive) { Task { await deleteList() } }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The titles remain in Nova. This list will be removed from Nova Tracker.")
        }
    }

    private var nameRow: some View {
        HStack {
            TextField("List name", text: $name)
                .accessibilityLabel("List name")
            Button("Rename") { Task { await rename() } }
                .disabled(working || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == savedName)
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing)
        .padding(.vertical, 8)
    }

    private var deleteButton: some View {
        Button(role: .destructive) { confirmingDelete = true } label: {
            SettingsRow(icon: "trash", color: Theme.Colors.iconRed,
                        title: "Delete List", detail: "Titles stay in Nova", showsChevron: false)
        }
        .disabled(working)
    }

    private var listControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Filter titles", text: $titleSearch)
                .accessibilityLabel("Filter list titles")
            Picker("Sort", selection: $titleOrder) {
                Text("Title A to Z").tag(0)
                Text("Title Z to A").tag(1)
                Text("Newest year").tag(2)
                Text("Oldest year").tag(3)
            }
            Toggle("Series only", isOn: $seriesOnly)
        }
        .padding(.horizontal, SettingsMetrics.rowSpacing)
        .padding(.vertical, 8)
    }

    private var visibleItems: [CatalogItem] {
        let filtered = items.filter {
            (!seriesOnly || $0.isSeries) &&
            (titleSearch.isEmpty || $0.title.localizedStandardContains(titleSearch))
        }
        return filtered.sorted { a, b in
            switch titleOrder {
            case 1: return a.title.localizedStandardCompare(b.title) == .orderedDescending ||
                (a.title == b.title && String(describing: a.id) > String(describing: b.id))
            case 2: return (a.year ?? 0, a.title, String(describing: a.id)) > (b.year ?? 0, b.title, String(describing: b.id))
            case 3: return (a.year ?? 9999, a.title, String(describing: a.id)) < (b.year ?? 9999, b.title, String(describing: b.id))
            default: return a.title.localizedStandardCompare(b.title) == .orderedAscending ||
                (a.title == b.title && String(describing: a.id) < String(describing: b.id))
            }
        }
    }

    private var titleRows: [AnyView] {
        var rows: [AnyView] = []
        if loading { rows.append(AnyView(ProgressView("Loading titles…"))) }
        if let error {
            rows.append(AnyView(HStack {
                Text(error)
                Button("Retry") { Task { await reload() } }
            }.padding(.horizontal, SettingsMetrics.rowSpacing)))
        } else if !loading && visibleItems.isEmpty {
            rows.append(AnyView(Text(items.isEmpty ? "No titles in this list" : "No titles match these filters").padding(.horizontal, SettingsMetrics.rowSpacing)))
        }
        rows.append(contentsOf: visibleItems.map { item in
            AnyView(HStack {
                NavigationLink { ContentDetailView(item: item) } label: {
                    SettingsRow(icon: "film", color: Theme.Colors.iconSilver,
                                title: item.title, detail: item.year.map(String.init), showsChevron: true)
                }
                .buttonStyle(.plain)
                Button { Task { await remove(item) } } label: {
                    Image(systemName: "minus.circle")
                }
                .accessibilityLabel("Remove \(item.title) from \(savedName)")
                .disabled(working)
                .padding(.trailing, SettingsMetrics.rowSpacing)
            })
        })
        return rows
    }

    private func reload() async {
        loading = true
        do {
            items = try await env.novaTracker.customListItems(list.id)
            error = nil
        } catch {
            self.error = "List could not be loaded."
        }
        loading = false
    }

    private func rename() async {
        working = true
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if await env.novaTracker.renameCustomList(list.id, name: cleaned) {
            name = cleaned
            savedName = cleaned
            error = nil
            await onChanged()
        } else {
            error = "List could not be renamed. Check the name and try again."
        }
        working = false
    }

    private func deleteList() async {
        working = true
        if await env.novaTracker.deleteCustomList(list.id) {
            await onChanged()
            dismiss()
        } else {
            error = "List could not be deleted. Try again."
        }
        working = false
    }

    private func remove(_ item: CatalogItem) async {
        working = true
        if await env.novaTracker.remove(item, fromCustomList: list.id) {
            items.removeAll { $0.id == item.id }
            error = nil
            await onChanged()
        } else {
            error = "Title could not be removed. Try again."
        }
        working = false
    }
}

#if os(iOS)
private struct NovaTrackerBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct TraktArchivePreview: Identifiable, Sendable {
    let id = UUID()
    let items: [NovaTrackerArchiveItem]
    let filesRead: Int
    var completed: Int { items.filter { $0.status == "completed" }.count }
    var watchlist: Int { items.filter { $0.status == "plantowatch" }.count }
    var rated: Int { items.filter { $0.rating != nil }.count }
}

private struct TraktArchivePreviewView: View {
    let preview: TraktArchivePreview
    let importing: Bool
    let cancel: () -> Void
    let importAction: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("Archive Summary") {
                    LabeledContent("Supported titles", value: "\(preview.items.count)")
                    LabeledContent("Completed/history", value: "\(preview.completed)")
                    LabeledContent("Watchlist/collection", value: "\(preview.watchlist)")
                    LabeledContent("Ratings", value: "\(preview.rated)")
                    LabeledContent("Data files read", value: "\(preview.filesRead)")
                }
                Section {
                    Text("Duplicates are merged by IMDb or TMDB ID. Existing Nova Tracker records are updated, not duplicated. The ZIP stays on your device and is not uploaded.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Import Trakt Archive")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel).disabled(importing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importing ? "Importing…" : "Import", action: importAction)
                        .disabled(importing)
                }
            }
            .overlay { if importing { ProgressView().controlSize(.large) } }
        }
    }
}

private enum TraktArchiveParser {
    enum ParseError: Error { case invalidArchive }

    static func parse(url: URL) throws -> TraktArchivePreview {
        let archive = try Archive(url: url, accessMode: .read)
        var merged: [String: NovaTrackerArchiveItem] = [:]
        var filesRead = 0
        for entry in archive {
            let lower = entry.path.lowercased()
            guard lower.hasSuffix(".json") || lower.hasSuffix(".csv"),
                  entry.uncompressedSize <= 50_000_000 else { continue }
            var data = Data()
            _ = try archive.extract(entry) { data.append($0) }
            let rows = lower.hasSuffix(".json")
                ? parseJSON(data, path: lower)
                : parseCSV(data, path: lower)
            for row in rows { merge(row, into: &merged) }
            filesRead += 1
        }
        return TraktArchivePreview(items: merged.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending },
                                   filesRead: filesRead)
    }

    private static func parseJSON(_ data: Data, path: String) -> [NovaTrackerArchiveItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var rows: [NovaTrackerArchiveItem] = []
        walk(root, path: path, rows: &rows)
        return rows
    }

    private static func walk(_ value: Any, path: String, rows: inout [NovaTrackerArchiveItem]) {
        if let array = value as? [Any] {
            for child in array { walk(child, path: path, rows: &rows) }
            return
        }
        guard let object = value as? [String: Any] else { return }
        if let item = item(from: object, path: path) { rows.append(item) }
        for (key, child) in object where child is [Any] {
            walk(child, path: path + "/" + key.lowercased(), rows: &rows)
        }
    }

    private static func item(from wrapper: [String: Any], path: String) -> NovaTrackerArchiveItem? {
        let entity: [String: Any]
        let type: ContentType
        if let movie = wrapper["movie"] as? [String: Any] { entity = movie; type = .movie }
        else if let show = wrapper["show"] as? [String: Any] { entity = show; type = .series }
        else if let episode = wrapper["episode"] as? [String: Any] { entity = episode; type = .series }
        else {
            entity = wrapper
            let raw = string(wrapper["type"] ?? wrapper["media_type"])?.lowercased() ?? ""
            type = raw.contains("movie") ? .movie : .series
        }
        guard let title = string(entity["title"] ?? wrapper["title"]), !title.isEmpty else { return nil }
        let ids = (entity["ids"] as? [String: Any]) ?? (wrapper["ids"] as? [String: Any]) ?? [:]
        let imdb = string(ids["imdb"] ?? entity["imdb"] ?? wrapper["imdb"])
        let tmdb = integer(ids["tmdb"] ?? entity["tmdb"] ?? wrapper["tmdb"])
        guard imdb != nil || tmdb != nil else { return nil }
        let lower = path.lowercased()
        let watched = lower.contains("history") || lower.contains("watched") || wrapper["watched_at"] != nil
        let isCollection = lower.contains("collection")
        let planned = lower.contains("watchlist") || wrapper["listed_at"] != nil
        let rating = integer(wrapper["rating"] ?? entity["rating"]).map { min(max($0, 1), 10) }
        return NovaTrackerArchiveItem(title: title,
                                      year: integer(entity["year"] ?? wrapper["year"]),
                                      type: type, imdb: imdb, tmdb: tmdb,
                                      status: watched ? "completed" : (planned ? "plantowatch" : nil),
                                      rating: rating, collected: isCollection)
    }

    private static func parseCSV(_ data: Data, path: String) -> [NovaTrackerArchiveItem] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        let records = csvRecords(text)
        guard let headers = records.first?.map({ $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }) else { return [] }
        return records.dropFirst().compactMap { values in
            var row: [String: String] = [:]
            for (index, header) in headers.enumerated() where index < values.count { row[header] = values[index] }
            guard let title = row["title"], !title.isEmpty else { return nil }
            let imdb = nonempty(row["imdb"] ?? row["imdb_id"])
            let tmdb = Int(row["tmdb"] ?? row["tmdb_id"] ?? "")
            guard imdb != nil || tmdb != nil else { return nil }
            let rawType = (row["type"] ?? row["media_type"] ?? "").lowercased()
            let lower = path.lowercased()
            let isCollection = lower.contains("collection")
            let status = (lower.contains("history") || lower.contains("watched")) ? "completed"
                : (lower.contains("watchlist") ? "plantowatch" : nil)
            return NovaTrackerArchiveItem(title: title, year: Int(row["year"] ?? ""),
                                          type: rawType.contains("movie") ? .movie : .series,
                                          imdb: imdb, tmdb: tmdb, status: status,
                                          rating: Int(row["rating"] ?? "").map { min(max($0, 1), 10) },
                                          collected: isCollection)
        }
    }

    private static func csvRecords(_ text: String) -> [[String]] {
        var records: [[String]] = [], record: [String] = [], field = "", quoted = false
        var index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            if c == "\"" {
                let next = text.index(after: index)
                if quoted, next < text.endIndex, text[next] == "\"" { field.append("\""); index = next }
                else { quoted.toggle() }
            } else if c == ",", !quoted { record.append(field); field = "" }
            else if (c == "\n" || c == "\r"), !quoted {
                if c == "\r" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\n" { index = next }
                }
                record.append(field); field = ""
                if record.contains(where: { !$0.isEmpty }) { records.append(record) }
                record = []
            } else { field.append(c) }
            index = text.index(after: index)
        }
        record.append(field)
        if record.contains(where: { !$0.isEmpty }) { records.append(record) }
        return records
    }

    private static func merge(_ item: NovaTrackerArchiveItem,
                              into merged: inout [String: NovaTrackerArchiveItem]) {
        let key = item.imdb.map { "imdb:\($0.lowercased())" }
            ?? item.tmdb.map { "tmdb:\($0):\(item.type == .movie ? "movie" : "show")" }
        guard let key else { return }
        if var old = merged[key] {
            if item.status == "completed" || old.status == nil { old.status = item.status }
            if let rating = item.rating { old.rating = rating }
            merged[key] = old
        } else { merged[key] = item }
    }

    private static func string(_ value: Any?) -> String? {
        if let string = value as? String { return nonempty(string) }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }
    private static func nonempty(_ value: String?) -> String? {
        let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned?.isEmpty == false ? cleaned : nil
    }
}
#endif
