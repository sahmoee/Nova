//
//  AddonsView.swift
//  Nova
//
//  Manage Stremio-protocol addons: install by manifest URL, quick-add presets for
//  AIOStreams and Comet, enable/disable, and remove. Nova ships no addons itself;
//  everything here is user-supplied.
//

import SwiftUI
#if os(iOS) || os(macOS)
import UniformTypeIdentifiers
#endif
#if os(iOS)
import ZIPFoundation
#endif
#if os(iOS)
import UIKit
#endif

/// Signals that an addon install exceeded the client-side ceiling.
private enum AddonInstallTimeout: Error { case timedOut }

struct AddonsView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var showAdd = false
    @State private var showOnlineDirectory = false
    @State private var showMediaTools = false
    @State private var health: [UUID: AddonStore.Health] = [:]
    @State private var isChecking = false
    @State private var searchText = ""
    @State private var selectedCategory: String?
    @State private var editingAddon: InstalledAddon?
    @State private var pendingRemoval: InstalledAddon?
    @State private var pendingCredentialRevocation: InstalledAddon?
    #if os(iOS) || os(macOS)
    @State private var showAddonImporter = false
    @State private var importingProtectedBackup = false
    @State private var protectedBackup: ProtectedBackupSheet.Mode?
    #endif
    #if os(iOS)
    @State private var showExporter = false
    @State private var exportDoc: AddonExportDocument?
    @State private var isRefreshingManifests = false
    @State private var qrAddon: InstalledAddon?
    #endif

    private var store: AddonStore { env.addonStore }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                header

                filterBar

                if let error = store.lastPersistenceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.appFont(15))
                        .foregroundStyle(Theme.Colors.error)
                        .softCard()
                }

                if store.addons.isEmpty {
                    EmptyStateView(
                        systemImage: "puzzlepiece.extension",
                        title: "No addons yet",
                        message: "Add a Stremio-compatible addon by its manifest URL to find streams. AIOStreams and Comet are supported.",
                        actionTitle: "Add Addon",
                        action: { showAdd = true }
                    )
                    .frame(minHeight: 360)
                } else {
                    ForEach(filteredAddons) { addon in
                        reorderable(addonRow(addon), addon: addon)
                            .contextMenu {
                                Button { store.move(id: addon.id, offset: -1) } label: {
                                    Label("Move Earlier", systemImage: "arrow.up")
                                }
                                Button { store.move(id: addon.id, offset: 1) } label: {
                                    Label("Move Later", systemImage: "arrow.down")
                                }
                                if let catalog = addon.catalogs.first {
                                    NavigationLink {
                                        AddonCatalogBrowserView(addon: addon, catalog: catalog)
                                    } label: {
                                        Label("Browse Catalog", systemImage: "rectangle.stack")
                                    }
                                }
                                Button {
                                    testAddon(addon)
                                } label: {
                                    Label("Test Addon", systemImage: "bolt.heart")
                                }
                                #if os(iOS)
                                if !addon.requiresConfiguredURL {
                                    Button {
                                        qrAddon = addon
                                    } label: {
                                        Label("Share as QR", systemImage: "qrcode")
                                    }
                                }
                                #endif
                                if addon.requiresConfiguredURL && store.configuredEndpointForProtectedExport(addon) != nil {
                                    Button(role: .destructive) {
                                        pendingCredentialRevocation = addon
                                    } label: { Label("Revoke Nova Access", systemImage: "key.slash") }
                                }
                                Button {
                                    editingAddon = addon
                                } label: {
                                    Label("Edit Category & Tags", systemImage: "tag")
                                }
                                if store.availableUpdates[addon.id] != nil {
                                    Button {
                                        store.applyUpdate(for: addon)
                                    } label: {
                                        Label("Install Update", systemImage: "arrow.down.circle")
                                    }
                                }
                                // Assign this addon to a category (or clear it). New
                                // categories are created by picking any suggestion or
                                // reusing one already in use.
                                Menu {
                                    ForEach(categorySuggestions(for: addon), id: \.self) { name in
                                        Button {
                                            store.setCategory(name, for: addon)
                                        } label: {
                                            if addon.category == name {
                                                Label(name, systemImage: "checkmark")
                                            } else {
                                                Text(name)
                                            }
                                        }
                                    }
                                    if addon.category != nil {
                                        Divider()
                                        Button(role: .destructive) {
                                            store.setCategory(nil, for: addon)
                                        } label: { Label("Clear Category", systemImage: "xmark") }
                                    }
                                } label: {
                                    Label(addon.category.map { "Category: \($0)" } ?? "Set Category",
                                          systemImage: "folder")
                                }
                                if let category = addon.category {
                                    Button {
                                        store.setEnabledForCategory(category, true)
                                    } label: { Label("Enable All in \(category)", systemImage: "checkmark.circle") }
                                    Button {
                                        store.setEnabledForCategory(category, false)
                                    } label: { Label("Disable All in \(category)", systemImage: "circle.slash") }
                                }
                            }
                    }
                }

                presetSection
            }
            .padding(Theme.Spacing.edge)
            .frame(maxWidth: Theme.contentMaxWidth(1200), alignment: .leading)
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        #if os(iOS)
        .sheet(item: $qrAddon) { addon in
            QRCodeSheet(title: addon.name, payload: addon.manifestURL.absoluteString)
        }
        #endif
        .sheet(isPresented: $showAdd) {
            AddAddonView()
        }
        .sheet(isPresented: $showOnlineDirectory) {
            OnlineAddonDirectoryView {
                showOnlineDirectory = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    showAdd = true
                }
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showMediaTools) {
            MediaIntegrationsView()
        }
        #endif
        .sheet(item: $editingAddon) { addon in
            AddonMetadataEditor(addon: addon)
        }
        .confirmationDialog(
            pendingCredentialRevocation != nil
                ? "Revoke Nova access?"
                : pendingRemoval.map { "Remove \($0.name)?" } ?? "Remove Add-on?",
            isPresented: Binding(
                get: { pendingRemoval != nil || pendingCredentialRevocation != nil },
                set: { if !$0 { clearAddonConfirmation() } }
            ),
            titleVisibility: .visible
        ) {
            if pendingCredentialRevocation != nil {
                Button("Revoke Nova Access", role: .destructive) {
                    if let addon = pendingCredentialRevocation {
                        do {
                            try store.revokeConfiguredCredential(for: addon)
                            ToastCenter.shared.show("Nova access revoked")
                        } catch {
                            ToastCenter.shared.show("Couldn't complete revocation", systemImage: "exclamationmark.triangle.fill", isError: true)
                        }
                    }
                    clearAddonConfirmation()
                }
            } else {
                Button("Remove Add-on", role: .destructive) {
                    if let addon = pendingRemoval { store.remove(addon) }
                    clearAddonConfirmation()
                }
            }
            Button("Cancel", role: .cancel) { clearAddonConfirmation() }
        } message: {
            if pendingCredentialRevocation != nil {
                Text("This invalidates Nova's saved connection, not the provider key. Change the key at the provider to stop access from backup copies or active provider sessions.")
            } else {
                Text("You can undo immediately after removal.")
            }
        }
        #if os(iOS) || os(macOS)
        .sheet(item: $protectedBackup) { mode in
            ProtectedBackupSheet(mode: mode, store: store)
        }
        .fileImporter(isPresented: $showAddonImporter, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result {
                let isProtected = importingProtectedBackup
                Task { @MainActor in
                    do {
                        let data = try await Task.detached(priority: .userInitiated) {
                            let accessed = url.startAccessingSecurityScopedResource()
                            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                            let properties = try url.resourceValues(forKeys: [.isRegularFileKey])
                            guard properties.isRegularFile == true else { throw ProtectedAddonBackup.Failure.malformed }
                            let handle = try FileHandle(forReadingFrom: url)
                            defer { try? handle.close() }
                            let data = try handle.read(upToCount: ProtectedAddonBackup.maximumFileBytes + 1) ?? Data()
                            guard data.count <= ProtectedAddonBackup.maximumFileBytes else { throw ProtectedAddonBackup.Failure.malformed }
                            return data
                        }.value
                        if isProtected {
                            protectedBackup = .restore(data)
                        } else {
                            _ = await store.importData(data)
                        }
                    } catch {
                        ToastCenter.shared.show("Couldn't open the add-on backup", systemImage: "exclamationmark.triangle.fill", isError: true)
                    }
                }
            }
        }
        #endif
        .safeAreaInset(edge: .bottom) {
            if let removed = store.lastRemoved {
                HStack {
                    Text("Removed \(removed.name)")
                        .font(.appFont(16, weight: .semibold))
                    Spacer()
                    Button("Undo") { store.undoLastRemoval() }
                        .font(.appFont(16, weight: .bold))
                        .foregroundStyle(Theme.Colors.accent)
                }
                .padding(Theme.Spacing.md)
                .background(.ultraThinMaterial)
            }
        }
        #if os(iOS)
        .fileExporter(isPresented: $showExporter,
                      document: exportDoc,
                      contentType: .json,
                      defaultFilename: "Nova-Addons") { _ in }
        #endif
    }

    private func clearAddonConfirmation() {
        pendingRemoval = nil
        pendingCredentialRevocation = nil
    }

    @ViewBuilder
    private func reorderable<Content: View>(_ content: Content, addon: InstalledAddon) -> some View {
        #if os(iOS)
        content
            .draggable(addon.id.uuidString)
            .dropDestination(for: String.self) { ids, _ in
                guard let text = ids.first, let sourceID = UUID(uuidString: text) else { return false }
                store.move(id: sourceID, before: addon.id)
                return true
            }
        #else
        content
        #endif
    }

    private var filteredAddons: [InstalledAddon] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.addons.filter { addon in
            if let selectedCategory, addon.category != selectedCategory { return false }
            guard !query.isEmpty else { return true }
            return addon.name.lowercased().contains(query)
                || (addon.description?.lowercased().contains(query) == true)
                || (addon.category?.lowercased().contains(query) == true)
                || addon.tags.contains(where: { $0.lowercased().contains(query) })
        }
    }

    private var filterBar: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.Colors.textTertiary)
            TextField("Search addons, categories, or tags", text: $searchText)
                .font(.appFont(17))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            Menu {
                Button("All Categories") { selectedCategory = nil }
                ForEach(store.categories, id: \.self) { category in
                    Button(category) { selectedCategory = category }
                }
            } label: {
                Label(selectedCategory ?? "All", systemImage: "line.3.horizontal.decrease.circle")
                    .font(.appFont(16, weight: .semibold))
                    .foregroundStyle(Theme.Colors.accent)
            }
        }
        .padding(Theme.Spacing.sm)
        .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.button))
    }

    private var header: some View {
        ScreenHeader(title: "Addons", subtitle: "Stream sources you've installed") {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.sm) { headerActions }
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) { headerActions }
            }
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        #if os(iOS)
        FocusableButton(title: "Media Tools", systemImage: "rectangle.connected.to.line.below") {
            showMediaTools = true
        }
        .frame(maxWidth: Theme.isCompact ? .infinity : 180)
        #endif

        FocusableButton(title: "Browse Online", systemImage: "globe") {
            showOnlineDirectory = true
        }
        .frame(maxWidth: Theme.isCompact ? .infinity : 240)

        FocusableButton(title: "Add URL", systemImage: "plus", prominent: true) {
            showAdd = true
        }
        .frame(maxWidth: Theme.isCompact ? .infinity : 200)

        if !store.addons.isEmpty || Self.supportsAddonFiles {
            Menu {
                if !store.addons.isEmpty {
                    Button { runHealthCheck() } label: {
                        Label(isChecking ? "Checking Health…" : "Check Health", systemImage: "stethoscope")
                    }
                }
                #if os(iOS) || os(macOS)
                Button { protectedBackup = .export } label: {
                    Label("Export Protected Family Backup", systemImage: "lock.doc")
                }
                .disabled(store.addons.isEmpty)
                Button {
                    importingProtectedBackup = true
                    showAddonImporter = true
                } label: {
                    Label("Import Protected Family Backup", systemImage: "lock.open")
                }
                #endif
                #if os(iOS)
                        Button {
                            if let data = try? store.exportData() {
                                exportDoc = AddonExportDocument(data: data)
                                showExporter = true
                            }
                        } label: { Label("Export Addons Without Credentials", systemImage: "square.and.arrow.up") }
                        .disabled(store.addons.isEmpty)
                        Button {
                            importingProtectedBackup = false
                            showAddonImporter = true
                        } label: { Label("Import Addons", systemImage: "square.and.arrow.down") }
                        Divider()
                        Button {
                            checkForUpdates()
                        } label: {
                            Label(isRefreshingManifests ? "Checking…" : "Check for Updates",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(isRefreshingManifests)
                #endif
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.appFont(22))
                    .foregroundStyle(Theme.Colors.accent)
                    .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            }
            .accessibilityLabel("Addon tools")
        }
    }


    private static var supportsAddonFiles: Bool {
        #if os(iOS) || os(macOS)
        true
        #else
        false
        #endif
    }

    /// Category options offered in the context menu: any categories already in use
    /// plus a few sensible defaults, deduplicated and sorted.
    private func categorySuggestions(for addon: InstalledAddon) -> [String] {
        var set = Set(store.categories)
        for base in ["Movies", "TV Shows", "Live TV", "Anime"] { set.insert(base) }
        if let current = addon.category { set.insert(current) }
        return set.sorted()
    }

    /// One-tap probe for a single addon: fetches its manifest, times it, and
    /// reports the result as a toast.
    private func testAddon(_ addon: InstalledAddon) {
        Task {
            let start = Date()
            do {
                _ = try await env.addonClient.probe(addon: store.resolved(addon))
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                ToastCenter.shared.show("\(addon.name): OK · \(ms) ms")
            } catch {
                ToastCenter.shared.show("Couldn't reach \(addon.name). Check its setup and try again.",
                                        systemImage: "exclamationmark.triangle.fill", isError: true)
            }
        }
    }

    #if os(iOS)
    /// Background manifest refresh: updates catalogs and flags newer versions.
    /// iOS-only: the "Check for Updates" toolbar entry that drives this and the
    /// isRefreshingManifests state both live behind #if os(iOS).
    private func checkForUpdates() {
        isRefreshingManifests = true
        Task {
            let found = await store.refreshManifests()
            isRefreshingManifests = false
            ToastCenter.shared.show(found == 0
                ? "All addons are up to date"
                : "\(found) addon update\(found == 1 ? "" : "s") available")
        }
    }
    #endif

    private func runHealthCheck() {
        isChecking = true
        Task {
            let result = await store.checkHealth()
            await MainActor.run {
                health = result
                isChecking = false
            }
        }
    }

    private func addonRow(_ addon: InstalledAddon) -> some View {
        Group {
            if Theme.isCompact {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                        addonIcon(addon)
                        addonDetails(addon)
                    }
                    Divider().overlay(Theme.Colors.separator)
                    HStack(spacing: Theme.Spacing.md) {
                        Toggle("Enabled", isOn: enabledBinding(for: addon))
                            .font(.appFont(16, weight: .semibold))
                            .tint(Theme.Colors.accent)
                        Spacer(minLength: Theme.Spacing.sm)
                        Button(role: .destructive) { pendingRemoval = addon } label: {
                            Label("Remove", systemImage: "trash")
                                .font(.appFont(16, weight: .semibold))
                        }
                    }
                }
            } else {
                HStack(spacing: Theme.Spacing.md) {
                    addonIcon(addon)
                    addonDetails(addon)
                    Spacer()
                    Toggle("", isOn: enabledBinding(for: addon))
                        .labelsHidden()
                        .accessibilityLabel("\(addon.name) enabled")
                    FocusableButton(title: "Remove", systemImage: "trash") {
                        pendingRemoval = addon
                    }
                    .frame(maxWidth: 200)
                }
            }
        }
        .softCard()
    }

    private func enabledBinding(for addon: InstalledAddon) -> Binding<Bool> {
        Binding(get: { addon.isEnabled }, set: { store.setEnabled(addon, $0) })
    }

    private func addonIcon(_ addon: InstalledAddon) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.appFont(28))
                .foregroundStyle(addon.isEnabled ? Theme.Colors.accent : Theme.Colors.textTertiary)
            if let h = health[addon.id] {
                Circle()
                    .fill(healthColor(h))
                    .frame(width: 12, height: 12)
                    .overlay(Circle().strokeBorder(Theme.Colors.appBackground, lineWidth: 2))
                    .offset(x: 4, y: 2)
            }
        }
        .frame(width: 46)
    }

    private func addonDetails(_ addon: InstalledAddon) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let lastUse = store.lastConfiguredUse(for: addon) {
                HStack(spacing: 5) {
                    Image(systemName: "key")
                    Text("Credential last used on this device:")
                    Text(lastUse, style: .relative)
                }
                .font(.appFont(13))
                .foregroundStyle(Theme.Colors.textSecondary)
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: Theme.Spacing.sm) {
                Text(addon.name)
                    .font(.appFont(21, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                if let category = addon.category {
                    Text(category)
                        .font(.appFont(12, weight: .semibold))
                        .foregroundStyle(Theme.Colors.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .overlay(Capsule().strokeBorder(Theme.Colors.accent.opacity(0.5), lineWidth: 1))
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.sm) { addonBadges(addon) }
                VStack(alignment: .leading, spacing: 3) { addonBadges(addon) }
            }
            if let desc = addon.description, !desc.isEmpty {
                Text(desc)
                    .font(.appFont(15))
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func addonBadges(_ addon: InstalledAddon) -> some View {
        Text(capabilityText(for: addon))
            .font(.appFont(15))
            .foregroundStyle(Theme.Colors.textTertiary)
            .lineLimit(2)
        if let version = addon.version {
            Text("v\(version)")
                .font(.appFont(13, weight: .semibold))
                .foregroundStyle(Theme.Colors.textTertiary)
        }
        if let ms = store.lastPingMS[addon.id] {
            Text("\(ms) ms")
                .font(.appFont(12, weight: .bold))
                .foregroundStyle(ms < 800 ? Theme.Colors.success : Theme.Colors.warning)
        }
        if store.availableUpdates[addon.id] != nil {
            Text("UPDATE")
                .font(.appFont(11, weight: .bold))
                .foregroundStyle(Theme.Colors.warning)
        }
    }

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text("Quick Add")
                .font(Theme.Font.sectionTitle())
                .foregroundStyle(Theme.Colors.textPrimary)
            Text("Popular options. Nova validates every manifest before it is installed.")
                .font(.appFont(18))
                .foregroundStyle(Theme.Colors.textSecondary)

            ForEach(AddonPreset.allCases) { preset in
                NavigationLink {
                    AddAddonView(preset: preset)
                } label: {
                    HStack(spacing: Theme.Spacing.md) {
                        Image(systemName: preset.systemImage)
                            .font(.appFont(26))
                            .foregroundStyle(Theme.Colors.accentSecondary)
                            .frame(width: 56)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(preset.displayName)
                                .font(.appFont(22, weight: .semibold))
                                .foregroundStyle(Theme.Colors.textPrimary)
                            Text(preset.blurb)
                                .font(.appFont(16))
                                .foregroundStyle(Theme.Colors.textSecondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(Theme.Colors.textTertiary)
                    }
                    .padding(.vertical, Theme.Spacing.xs)
                    .contentShape(Rectangle())
                }
                .novaRowStyle()
            }
        }
        .padding(.top, Theme.Spacing.md)
    }

    /// Translates an addon's technical resource list into a plain-language summary of
    /// what it does for the user, e.g. "Provides catalogs, streams, and subtitles".
    private func capabilityText(for addon: InstalledAddon) -> String {
        var parts: [String] = []
        if addon.resources.contains("catalog") { parts.append("catalogs") }
        if addon.resources.contains("stream")  { parts.append("streams") }
        if addon.resources.contains("meta")    { parts.append("info") }
        if addon.resources.contains("subtitles") { parts.append("subtitles") }
        guard !parts.isEmpty else { return "No content types reported" }
        let list: String
        switch parts.count {
        case 1: list = parts[0]
        case 2: list = "\(parts[0]) and \(parts[1])"
        default:
            list = parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
        }
        return "Provides " + list
    }
}

// Legacy package-browser source is intentionally excluded. Nova retains only
// portable, runtime-independent media tools.
#if false
private struct KodiCompatibilityView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var sourceText = ""
    @State private var index: KodiRepositoryIndex?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var showPackageImporter = false
    @State private var showAdvanced = false
    @State private var inspectingID: String?
    @AppStorage("kodi.lastRepositoryURL") private var lastRepositoryURL = ""

    private var filteredPackages: [KodiAddonPackage] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return index?.packages ?? [] }
        return (index?.packages ?? []).filter {
            $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query)
                || ($0.summary?.lowercased().contains(query) == true)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    ScreenHeader(title: "Kodi Compatibility",
                                 subtitle: "Browse repositories and safely inspect packages")

                    Text("Nova reads Kodi repository metadata and portable M3U playlists. Python and binary add-ons remain in Kodi because they require Kodi's runtime; Nova never executes code from a package.")
                        .font(.appFont(16))
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .softCard()

                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        Text("Repository or addon.xml URL")
                            .font(.appFont(18, weight: .semibold))
                        TextField("https://…/addons.xml", text: $sourceText)
                            .textFieldStyle(.plain)
                            .font(.appFont(17))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(Theme.Spacing.md)
                            .background(Theme.Colors.card,
                                        in: RoundedRectangle(cornerRadius: Theme.Radius.button))
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Theme.Spacing.sm) { loadActions }
                            VStack(alignment: .leading, spacing: Theme.Spacing.sm) { loadActions }
                        }
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.Colors.error)
                            .softCard()
                    }

                    if let index {
                        HStack {
                            Text("\(index.packages.count) packages")
                                .font(Theme.Font.sectionTitle())
                            Spacer()
                            TextField("Filter packages", text: $searchText)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 280)
                        }
                        ForEach(filteredPackages) { package in
                            packageRow(package)
                        }
                    }
                }
                .padding(Theme.Spacing.edge)
                .frame(maxWidth: Theme.contentMaxWidth(1000), alignment: .leading)
            }
            .background(Theme.Colors.appBackground.ignoresSafeArea())
            .navigationTitle("Kodi")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showAdvanced = true } label: { Label("Integrations", systemImage: "network") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { if sourceText.isEmpty { sourceText = lastRepositoryURL } }
        .fileImporter(isPresented: $showPackageImporter,
                      allowedContentTypes: [.xml, .zip], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            inspectLocalFile(url)
        }
        .sheet(isPresented: $showAdvanced) { KodiAdvancedView() }
    }

    @ViewBuilder
    private var loadActions: some View {
        FocusableButton(title: isLoading ? "Loading…" : "Load Repository",
                        systemImage: "shippingbox", prominent: true) { loadRepository() }
            .disabled(isLoading || normalizedURL == nil)
        FocusableButton(title: "Import XML or ZIP", systemImage: "doc.badge.plus") {
            showPackageImporter = true
        }
    }

    private func packageRow(_ package: KodiAddonPackage) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            CachedAsyncImage(url: package.iconURL, maxPixel: 144) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                Image(systemName: "puzzlepiece.extension.fill")
                    .foregroundStyle(Theme.Colors.accent)
            }
            .frame(width: 48, height: 48)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(package.name)
                    .font(.appFont(19, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text("\(package.id) · v\(package.version)")
                    .font(.appFont(13))
                    .foregroundStyle(Theme.Colors.textTertiary)
                if let summary = package.summary, !summary.isEmpty {
                    Text(summary).font(.appFont(15)).foregroundStyle(Theme.Colors.textSecondary)
                        .lineLimit(2)
                }
                Label(package.compatibility.title,
                      systemImage: package.compatibility == .kodiRuntimeRequired
                        ? "lock.app.dashed" : "checkmark.shield")
                    .font(.appFont(13, weight: .semibold))
                    .foregroundStyle(package.compatibility == .kodiRuntimeRequired
                                     ? Theme.Colors.textTertiary : Theme.Colors.success)
            }
            Spacer(minLength: Theme.Spacing.sm)
            if package.compatibility == .repository, let url = package.repositoryInfoURL {
                Button("Open") { sourceText = url.absoluteString; loadRepository() }
            } else if let packageURL = package.packageURL {
                Button(inspectingID == package.id ? "Inspecting…" : "Inspect") {
                    inspectRemotePackage(packageURL, package: package)
                }
                .disabled(inspectingID != nil)
                Button { openURL(packageURL) } label: { Image(systemName: "safari") }
                    .accessibilityLabel("Open package URL")
            }
        }
        .softCard()
    }

    private var normalizedURL: URL? {
        var value = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.lowercased().hasPrefix("http") { value = "https://" + value }
        return URL(string: value)
    }

    private func loadRepository() {
        guard let url = normalizedURL else { return }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let loaded = try await KodiRepositoryClient.load(from: url)
                await MainActor.run {
                    index = loaded
                    lastRepositoryURL = url.absoluteString
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func inspectLocalFile(_ url: URL) {
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                if url.pathExtension.lowercased() == "zip" {
                    let result = try inspectKodiArchive(url)
                    await applyArchiveResult(result)
                } else {
                    let data = try Data(contentsOf: url)
                    let loaded = try KodiRepositoryClient.parse(data: data, sourceURL: url)
                    await MainActor.run { index = loaded; errorMessage = nil }
                }
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
            }
        }
    }

    private func inspectRemotePackage(_ url: URL, package: KodiAddonPackage) {
        inspectingID = package.id
        errorMessage = nil
        Task {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("zip")
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                let (data, response) = try await AppNetworking.shared.data(from: url)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode), data.count <= 100_000_000 else {
                    throw KodiRepositoryError.invalidResponse
                }
                try data.write(to: temp, options: .atomic)
                let result = try inspectKodiArchive(temp)
                await applyArchiveResult(result)
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
            }
            await MainActor.run { inspectingID = nil }
        }
    }

    private func applyArchiveResult(_ result: KodiArchiveInspection) async {
        var imported = 0
        for playlist in result.playlists {
            if (try? env.liveTVSources.importKodiPlaylist(data: playlist.data,
                                                          name: playlist.name)) != nil {
                imported += 1
            }
        }
        await MainActor.run {
            if let package = result.package {
                index = KodiRepositoryIndex(sourceURL: result.sourceURL, packages: [package])
            }
            errorMessage = nil
            ToastCenter.shared.show(imported > 0
                ? "Imported \(imported) Kodi playlist\(imported == 1 ? "" : "s") into Live TV"
                : "Package inspected safely; its executable add-on still requires Kodi")
        }
    }

    private func inspectKodiArchive(_ url: URL) throws -> KodiArchiveInspection {
        let archive = try Archive(url: url, accessMode: .read)
        var addonXML: Data?
        var playlists: [KodiArchiveInspection.Playlist] = []
        for entry in archive {
            let lower = entry.path.lowercased()
            guard entry.uncompressedSize <= 25_000_000 else { continue }
            if lower.hasSuffix("addon.xml") && addonXML == nil {
                var data = Data(); _ = try archive.extract(entry) { data.append($0) }; addonXML = data
            } else if lower.hasSuffix(".m3u") || lower.hasSuffix(".m3u8") {
                var data = Data(); _ = try archive.extract(entry) { data.append($0) }
                if String(decoding: data.prefix(16), as: UTF8.self).contains("#EXTM3U") {
                    playlists.append(.init(name: URL(fileURLWithPath: entry.path).deletingPathExtension().lastPathComponent,
                                           data: data))
                }
            }
        }
        let package = try addonXML.flatMap {
            try KodiRepositoryClient.parse(data: $0, sourceURL: url).packages.first
        }
        guard package != nil || !playlists.isEmpty else { throw KodiRepositoryError.noAddons }
        return KodiArchiveInspection(sourceURL: url, package: package, playlists: playlists)
    }
}

private struct KodiArchiveInspection {
    struct Playlist { var name: String; var data: Data }
    var sourceURL: URL
    var package: KodiAddonPackage?
    var playlists: [Playlist]
}
#endif

// MARK: - Add addon

struct AddAddonView: View {
    var preset: AddonPreset?

    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var urlText = ""
    @State private var isInstalling = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text(preset?.displayName ?? "Add Addon")
                    .font(Theme.Font.screenTitle())
                    .screenTitleStyle()
                    .foregroundStyle(Theme.Colors.textPrimary)

                if let preset {
                    Text(preset.blurb)
                        .font(.appFont(20))
                        .foregroundStyle(Theme.Colors.textSecondary)
                } else {
                    Text("Paste the addon's manifest URL (ends in /manifest.json).")
                        .font(.appFont(20))
                        .foregroundStyle(Theme.Colors.textSecondary)

                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        Label("Find an addon online", systemImage: "globe")
                            .font(.appFont(19, weight: .semibold))
                            .foregroundStyle(Theme.Colors.textPrimary)
                        Text("Open a directory, copy the addon's manifest URL, then return and tap Paste.")
                            .font(.appFont(15))
                            .foregroundStyle(Theme.Colors.textSecondary)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Theme.Spacing.sm) { directoryButtons }
                            VStack(alignment: .leading, spacing: Theme.Spacing.sm) { directoryButtons }
                        }
                    }
                    .softCard()
                }

                // Setup steps for this preset.
                if let preset {
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        ForEach(Array(preset.steps.enumerated()), id: \.offset) { idx, step in
                            HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                                Text("\(idx + 1)")
                                    .font(.appFont(15, weight: .bold))
                                    .foregroundStyle(Theme.Colors.onAccent)
                                    .frame(width: 26, height: 26)
                                    .background(Theme.Colors.accent, in: Circle())
                                Text(step)
                                    .font(.appFont(18))
                                    .foregroundStyle(Theme.Colors.textSecondary)
                            }
                        }
                    }
                    .softCard()

                    // One-tap install when this preset has a public instance.
                    if let direct = preset.directURL, let directURL = URL(string: direct) {
                        FocusableButton(title: isInstalling ? "Installing…" : "Quick Add \(preset.displayName)",
                                        systemImage: "bolt.fill", prominent: true) {
                            install(directURL)
                        }
                        .frame(maxWidth: Theme.isCompact ? .infinity : 320)
                        .disabled(isInstalling)

                        Text("Or paste a custom URL below.")
                            .font(.appFont(15))
                            .foregroundStyle(Theme.Colors.textTertiary)
                    }
                }

                HStack(spacing: Theme.Spacing.sm) {
                    TextField(preset?.placeholderURL ?? "https://…/manifest.json", text: $urlText)
                        .textFieldStyle(.plain)
                        .font(.appFont(22))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .textSelection(.enabled)
                        #endif
                        .padding(Theme.Spacing.md)
                        .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
                        )
                    #if os(iOS)
                    PasteButton(text: $urlText)
                    #endif
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.appFont(18))
                        .foregroundStyle(Theme.Colors.error)
                }

                FocusableButton(title: isInstalling ? "Installing…" : "Install",
                                systemImage: "square.and.arrow.down",
                                prominent: preset?.directURL == nil) {
                    install()
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 320)
                .disabled(isInstalling || normalizedURL == nil)
            }
            .padding(Theme.Spacing.edge)
            .frame(maxWidth: Theme.contentMaxWidth(1000), alignment: .leading)
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
    }

    @ViewBuilder
    private var directoryButtons: some View {
        Button("Official Catalog") { openDirectory("https://addons.stremio.com/") }
        Button("Community Directory") { openDirectory("https://stremio-addons.net/") }
    }

    private func openDirectory(_ address: String) {
        guard let url = URL(string: address) else { return }
        openURL(url)
    }

    private var normalizedURL: URL? {
        var text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Some aggregators (AIOStreams, Comet) hand the user only an opaque config
        // id from their configure page. If the field holds a bare token and this
        // preset has a known host, expand it into a real manifest URL so the install
        // doesn't hang resolving the token as a hostname.
        let looksBare = !text.lowercased().hasPrefix("http") && !text.contains("/") && !text.contains(".")
        if looksBare, let host = preset?.hostForBareConfig {
            text = "\(host)/\(text)/manifest.json"
        } else {
            if !text.lowercased().hasPrefix("http") { text = "https://" + text }
            text = text.replacingOccurrences(of: "stremio://", with: "https://")
            if !text.lowercased().hasSuffix("manifest.json") {
                if !text.hasSuffix("/") { text += "/" }
                text += "manifest.json"
            }
        }
        return URL(string: text)
    }

    private func install(_ explicitURL: URL? = nil) {
        guard let url = explicitURL ?? normalizedURL else { return }
        isInstalling = true
        errorMessage = nil
        Task {
            do {
                // Race the install against a hard 25s ceiling so the button can never
                // stick on Installing if the network stalls beyond the request timeout.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { _ = try await env.addonStore.install(manifestURL: url) }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 25_000_000_000)
                        throw AddonInstallTimeout.timedOut
                    }
                    try await group.next()
                    group.cancelAll()
                }
                await MainActor.run { isInstalling = false; dismiss() }
            } catch is CancellationError {
                await MainActor.run { isInstalling = false }
            } catch AddonInstallTimeout.timedOut {
                await MainActor.run {
                    isInstalling = false
                    errorMessage = "That took too long. Check the URL is a full manifest link and the instance is reachable."
                }
            } catch {
                await MainActor.run {
                    isInstalling = false
                    errorMessage = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't install that addon. Check the URL."
                }
            }
        }
    }
}

// MARK: - Online discovery

private struct OnlineAddonDirectoryView: View {
    let addManifest: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    ScreenHeader(title: "Find Addons Online",
                                 subtitle: "Choose a directory, copy a manifest URL, then install it in Nova.")

                    directoryCard(title: "Official Addon Catalog",
                                  detail: "Stremio's maintained catalog of official addons.",
                                  address: "https://addons.stremio.com/",
                                  icon: "checkmark.seal.fill")
                    directoryCard(title: "Community Directory",
                                  detail: "An independent directory of community-published addons. Review each provider before installing.",
                                  address: "https://stremio-addons.net/",
                                  icon: "person.3.fill")

                    FocusableButton(title: "Paste Manifest URL",
                                    systemImage: "doc.on.clipboard",
                                    prominent: true) {
                        addManifest()
                    }
                    .frame(maxWidth: Theme.isCompact ? .infinity : 340)

                    Text("Nova does not host or endorse third-party content. Only install addons you trust and use sources you are authorized to access.")
                        .font(.appFont(14))
                        .foregroundStyle(Theme.Colors.textTertiary)
                }
                .padding(Theme.Spacing.edge)
                .frame(maxWidth: Theme.contentMaxWidth(900), alignment: .leading)
            }
            .background(Theme.Colors.appBackground.ignoresSafeArea())
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func directoryCard(title: String,
                               detail: String,
                               address: String,
                               icon: String) -> some View {
        Button {
            if let url = URL(string: address) { openURL(url) }
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: icon)
                    .font(.appFont(26, weight: .semibold))
                    .foregroundStyle(Theme.Colors.accent)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.appFont(20, weight: .semibold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text(detail)
                        .font(.appFont(15))
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "arrow.up.right.square")
                    .foregroundStyle(Theme.Colors.accent)
            }
            .softCard()
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Addon health color + export document

extension AddonsView {
    func healthColor(_ h: AddonStore.Health) -> Color {
        switch h {
        case .reachable:      return Theme.Colors.success
        case .broken:         return Theme.Colors.error
        case .checking:       return Theme.Colors.warning
        case .unknown:        return Theme.Colors.textTertiary
        }
    }
}

#if os(iOS) || os(macOS)
/// A tiny JSON document used by the file exporter to save the addon config.
struct AddonExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}


private struct ProtectedBackupSheet: View {
    enum Mode: Identifiable {
        case export
        case restore(Data)

        var id: Int {
            switch self {
            case .export: 0
            case .restore: 1
            }
        }

        var isExport: Bool {
            if case .export = self { return true }
            return false
        }
    }

    let mode: Mode
    @ObservedObject var store: AddonStore
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var preview: [ProtectedAddonBackup.Entry]?
    @State private var errorText: String?
    @State private var isWorking = false
    @State private var includeCredentials = false
    @State private var showSave = false
    @State private var document: AddonExportDocument?

    var body: some View {
        NavigationStack {
            Form {
                if let preview {
                    Section("Review Before Import") {
                        Text("Add-ons: \(preview.count)")
                        Text("Saved credentials: \(preview.filter { $0.endpoint != nil }.count)")
                        Text("Only proceed if you trust the sender. Nova has not contacted the add-on servers. Already configured entries are not overwritten. New entries start disabled.")
                        Button("Import Add-ons") { restore(preview) }
                    }
                } else {
                    Section {
                        SecureField("Backup passphrase", text: $passphrase)
                            .privacySensitive()
                        if mode.isExport {
                            SecureField("Confirm passphrase", text: $confirmation)
                                .privacySensitive()
                            Toggle("Include saved add-on credentials", isOn: $includeCredentials)
                        }
                        Button(mode.isExport ? "Encrypt Backup" : "Unlock and Review") { prepare() }
                            .disabled(isWorking || !ProtectedAddonBackup.acceptsPassphrase(passphrase)
                                      || (mode.isExport && passphrase != confirmation))
                        if isWorking { ProgressView().accessibilityLabel("Working on backup") }
                    } footer: {
                        if mode.isExport {
                            Text("Use five random words or a unique password of at least 20 characters. Send it separately from the file. Only include credentials for family you trust. Nova cannot revoke a copied credential; change it at the provider if needed.")
                        } else {
                            Text("Enter the passphrase provided by the sender. Unlocking will not import or activate anything.")
                        }
                    }
                }

                if let errorText {
                    Text(errorText)
                        .foregroundStyle(Theme.Colors.error)
                }
            }
            .navigationTitle(mode.isExport ? "Protected Family Backup" : "Restore Family Backup")
            .toolbar {
                Button("Cancel") { dismiss() }.disabled(isWorking)
            }
            .interactiveDismissDisabled(isWorking)
            .fileExporter(isPresented: $showSave, document: document, contentType: .json,
                          defaultFilename: "Nova-Protected-Addons") { result in
                document = nil
                if case .success = result {
                    dismiss()
                } else {
                    errorText = "The encrypted backup could not be saved."
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 350)
        #endif
    }

    private func prepare() {
        let secret = passphrase
        passphrase = ""
        confirmation = ""
        errorText = nil
        isWorking = true

        switch mode {
        case .export:
            let entries = store.addons.map { addon in
                ProtectedAddonBackup.Entry(addon: addon.storageRecord,
                    endpoint: includeCredentials && addon.requiresConfiguredURL
                        ? store.configuredEndpointForProtectedExport(addon) : nil)
            }
            Task {
                defer { isWorking = false }
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try ProtectedAddonBackup.seal(entries, passphrase: secret)
                    }.value
                    document = AddonExportDocument(data: data)
                    showSave = true
                } catch {
                    errorText = "Couldn't encrypt the backup. Nothing was exported."
                }
            }
        case .restore(let data):
            Task {
                defer { isWorking = false }
                do {
                    let entries = try await Task.detached(priority: .userInitiated) {
                        try ProtectedAddonBackup.open(data, passphrase: secret)
                    }.value
                    try store.validateProtectedAddons(entries.map { ($0.addon, $0.endpoint) })
                    preview = entries
                } catch let error as ProtectedAddonBackup.Failure {
                    errorText = error.errorDescription
                } catch {
                    errorText = "The backup contains add-ons that cannot be imported safely. Nothing was changed."
                }
            }
        }
    }

    private func restore(_ entries: [ProtectedAddonBackup.Entry]) {
        do {
            try store.restoreProtectedAddons(entries.map { entry in
                var addon = entry.addon
                addon.isEnabled = false
                return (addon, entry.endpoint)
            })
            preview = nil
            ToastCenter.shared.show("Protected import finished")
            dismiss()
        } catch {
            errorText = "Couldn't import the protected add-ons."
        }
    }
}
#endif


#if os(iOS)
import CoreImage.CIFilterBuiltins

/// A simple sheet rendering a QR code for an addon manifest URL, so another
/// device can install the same addon by scanning it (Settings has a QR scanner).
struct QRCodeSheet: View {
    let title: String
    let payload: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Text(title)
                .font(.appFont(24, weight: .bold))
                .foregroundStyle(Theme.Colors.textPrimary)
            if let image = Self.qrImage(for: payload) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320)
                    .padding(Theme.Spacing.md)
                    .background(.white, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
            } else {
                Text("Couldn't generate a QR code for this URL.")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            Text("Scan from another device to install this addon.")
                .font(.appFont(16))
                .foregroundStyle(Theme.Colors.textSecondary)
            Button("Done") { dismiss() }
                .font(.appFont(18, weight: .semibold))
                .foregroundStyle(Theme.Colors.accent)
        }
        .padding(Theme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.appBackground.ignoresSafeArea())
    }

    private static func qrImage(for string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
#endif
