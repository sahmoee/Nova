//
//  BackupView.swift
//  Nova
//
//  UI for creating an iCloud snapshot of the user's whole setup and restoring it
//  on another device. Backs up preferences, sources, addons, and all logins/keys.
//

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
#if os(iOS)
import UniformTypeIdentifiers

private extension UTType {
    static let novaSnapshot = UTType(exportedAs: "com.nova.snapshot", conformingTo: .json)
}
#endif

struct BackupView: View {
    private let initialShareCode: String?
    init(initialShareCode: String? = nil) { self.initialShareCode = initialShareCode }
    @State private var incomingShareCode: String?
    @State private var reviewedIncomingLink = false
    @AppStorage(NovaPortableAISettings.preferenceKey) private var pendingSharedAI = ""
    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var backup = BackupManager.shared

    @State private var restoreResult: String?
    @State private var showShareSheet = false
    @State private var showImporter = false
    @State private var exportURL: URL?

    // Contents-picker state for choosing what to include / restore.
    @State private var showExportPicker = false
    @State private var showCloudRestorePicker = false
    @State private var showFileRestorePicker = false
    @State private var pendingImportURL: URL?
    @State private var pendingImportContents: BackupContents = []

    // Restore-source state (Files / URL / QR / Drive).
    @State private var showURLEntry = false
    @State private var urlText = ""
    @State private var showQRScanner = false
    @State private var pendingImportData: Data?
    @State private var showDataRestorePicker = false
    @State private var isDownloading = false

    // Share-via-code (peer-to-peer, via the Worker).
    @State private var showShareCodePicker = false
    @State private var shareCode: String?
    @State private var shareCodeExpiry: Date?
    @State private var showShareCodeResult = false
    @State private var isCreatingCode = false
    @State private var showCodeEntry = false
    @State private var isFetchingCode = false
    @State private var showCodeRestorePicker = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                Text("iCloud Sync & Backup")
                    .font(Theme.Font.screenTitle())
                    .screenTitleStyle()
                    .foregroundStyle(Theme.Colors.textPrimary)

                Text("Keep profiles, preferences, sources, add-ons, logins, and API keys in your private iCloud container. Nova restores the newest setup on your other devices. AI suggestions carry over; AI sign-ins and custom services stay on each device.")
                    .font(.appFont(19))
                    .foregroundStyle(Theme.Colors.textSecondary)

                if pendingSharedAI == AIProvider.worker.rawValue {
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        Label("Nova AI came with this setup", systemImage: "sparkles")
                            .font(Theme.Font.sectionTitle())
                        Text("Enter your family code to enable Nova AI. It’s separate from your setup backup.")
                            .foregroundStyle(Theme.Colors.textSecondary)
                        NavigationLink {
                            AISearchSettingsView()
                        } label: {
                            Label("Set up Nova AI", systemImage: "sparkles")
                        }
                        .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                        .frame(maxWidth: Theme.isCompact ? .infinity : 360)
                    }
                }

                // Status card.
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    if !backup.hasLoadedCloudStatus {
                        HStack(spacing: Theme.Spacing.sm) {
                            ProgressView().controlSize(.small)
                            Text("Checking iCloud…")
                                .font(.appFont(19))
                                .foregroundStyle(Theme.Colors.textSecondary)
                        }
                    } else if let info = backup.availableSnapshotInfo() {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(info.origin.isLegacy
                                     ? "Snapshot from \(info.origin.displayName) found"
                                     : "Snapshot available")
                                    .font(.appFont(19, weight: .semibold))
                                    .foregroundStyle(Theme.Colors.textPrimary)
                                Text("From \(info.device) · \(dateText(info.date))")
                                    .font(.appFont(16))
                                    .foregroundStyle(Theme.Colors.textSecondary)
                            }
                        } icon: {
                            Image(systemName: "icloud.fill").foregroundStyle(Theme.Colors.accent)
                        }
                    } else {
                        Label("No snapshot in iCloud yet", systemImage: "icloud.slash")
                            .font(.appFont(19))
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                .padding(Theme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .refinedCardBackground()

                FocusableButton(title: "Sync Now", systemImage: "arrow.triangle.2.circlepath.icloud") {
                    let cloud = CloudSync.shared
                    cloud.flush()
                    ToastCenter.shared.show(cloud.syncIssue ?? "iCloud sync requested.", systemImage: "icloud")
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)

                // Back up now.
                FocusableButton(title: "Back Up Now", systemImage: "icloud.and.arrow.up",
                                prominent: true) {
                    backup.createBackup()
                    ToastCenter.shared.show("Backed up to iCloud", systemImage: "icloud.and.arrow.up.fill")
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)

                // Restore.
                FocusableButton(title: "Restore from iCloud", systemImage: "icloud.and.arrow.down") {
                    showCloudRestorePicker = true
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)
                .disabled(!backup.hasCloudSnapshot())
                .opacity(backup.hasCloudSnapshot() ? 1 : 0.5)

                if let restoreResult {
                    Text(restoreResult)
                        .font(.appFont(17))
                        .foregroundStyle(Theme.Colors.textSecondary)
                }

                Text("Nova keeps a full setup document in iCloud Documents and a compact key-value fallback. Restoring replaces this device's selected settings, sources, add-ons, and logins with the snapshot.")
                    .font(.appFont(15))
                    .foregroundStyle(Theme.Colors.textTertiary)
                    .padding(.top, Theme.Spacing.sm)

                Text("Share with a Code")
                    .font(Theme.Font.sectionTitle())
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text("Create a single-use code or link for one person. Make a fresh code for each recipient, or share a setup file if several people need a copy. Codes expire after 7 days. Including Preferences lets the recipient turn on Nova AI without your token or login.")
                    .font(.appFont(17))
                    .foregroundStyle(Theme.Colors.textSecondary)

                if backup.canShareViaCode {
                    FocusableButton(title: isCreatingCode ? "Creating…" : "Create a Share Code",
                                    systemImage: "number.square") {
                        showShareCodePicker = true
                    }
                    .frame(maxWidth: Theme.isCompact ? .infinity : 360)
                    .disabled(isCreatingCode)

                    FocusableButton(title: isFetchingCode ? "Looking up…" : "Restore from a Code",
                                    systemImage: "arrow.down.square") {
                        showCodeEntry = true
                    }
                    .frame(maxWidth: Theme.isCompact ? .infinity : 360)
                    .disabled(isFetchingCode)

                    Text("Current codes use Nova’s encrypted sharing service, independently of your AI setup. For an older self-hosted code, ask the sender to make a new code or use a file.")
                        .font(.appFont(14))
                        .foregroundStyle(Theme.Colors.textTertiary)
                } else {
                    Text("Nova’s code-sharing address is unavailable. You can still use a snapshot file.")
                        .font(.appFont(15))
                        .foregroundStyle(Theme.Colors.textTertiary)
                }

                #if os(iOS)
                Divider().padding(.vertical, Theme.Spacing.md)

                Text("Share a Snapshot File")
                    .font(Theme.Font.sectionTitle())
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text("Export your setup as a .nova file you can share or move to another device.")
                    .font(.appFont(17))
                    .foregroundStyle(Theme.Colors.textSecondary)

                FocusableButton(title: "Export Snapshot File", systemImage: "square.and.arrow.up") {
                    showExportPicker = true
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)

                Text("Restore from")
                    .font(Theme.Font.sectionTitle())
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .padding(.top, Theme.Spacing.sm)

                FocusableButton(title: "Files", systemImage: "folder") {
                    showImporter = true
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)

                FocusableButton(title: isDownloading ? "Downloading…" : "From a Link (URL)",
                                systemImage: "link") {
                    urlText = ""
                    showURLEntry = true
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)
                .disabled(isDownloading)

                FocusableButton(title: "Scan QR Code", systemImage: "qrcode.viewfinder") {
                    showQRScanner = true
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)

                FocusableButton(title: "Google Drive / iCloud Drive", systemImage: "externaldrive.badge.icloud") {
                    // Drive and iCloud Drive appear as locations inside the Files
                    // picker when their apps are installed.
                    showImporter = true
                }
                .frame(maxWidth: Theme.isCompact ? .infinity : 360)

                Text("Google Drive, Dropbox, and iCloud Drive show up as locations in the Files picker when their apps are installed. A QR code holds a link to a snapshot, not the snapshot itself.")
                    .font(.appFont(14))
                    .foregroundStyle(Theme.Colors.textTertiary)
                #endif
            }
            .padding(.horizontal, Theme.Spacing.edge)
            .padding(.bottom, Theme.Spacing.xl)
            .frame(maxWidth: Theme.contentMaxWidth(1000), alignment: .leading)
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        // Refresh the cached iCloud status off the main thread each time the screen opens.
        .task { await backup.refreshCloudStatus() }
        // iCloud restore: pick what to restore.
        .sheet(isPresented: $showCloudRestorePicker) {
            BackupContentsPicker(mode: .restore,
                                 available: backup.cloudSnapshotContents() ?? .safe) { contents in
                performRestore(contents)
            }
        }
        // Create a share code: choose what to include (same options + warnings), then
        // upload to the Worker and show the code.
        .sheet(isPresented: $showShareCodePicker) {
            BackupContentsPicker(mode: .export, available: backup.currentDeviceContents()) { contents in
                Task { await createCode(including: contents) }
            }
        }
        // Restore-from-code: choose what to apply from the fetched snapshot.
        .sheet(isPresented: $showCodeRestorePicker) {
            BackupContentsPicker(mode: .restore, available: pendingImportContents) { contents in
                if let data = pendingImportData {
                    let ok = backup.importSnapshotData(data, restoring: contents)
                    ToastCenter.shared.show(ok ? "Snapshot restored from code" : "Restore failed",
                                            systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle")
                }
            }
        }
        // Show the generated share code with a Copy action.
        .alert("Your Share Code", isPresented: $showShareCodeResult) {
            #if os(iOS) || os(macOS)
            Button("Copy Code") {
                if let shareCode { copySetupText(shareCode, label: "Code copied") }
            }
            Button("Copy Setup Link") {
                guard let shareCode, let url = DeepLink.setupURL(for: shareCode) else { return }
                copySetupText(url.absoluteString, label: "Setup link copied")
            }
            #endif
            Button("Done", role: .cancel) {}
        } message: {
            Text(shareCodeMessage)
        }
        .onAppear {
            if !reviewedIncomingLink, let initialShareCode {
                reviewedIncomingLink = true
                incomingShareCode = initialShareCode
            }
        }
        .alert("Review this Nova setup?", isPresented: Binding(
            get: { incomingShareCode != nil },
            set: { if !$0 { incomingShareCode = nil } }
        )) {
            Button("Look Up Setup") {
                guard let code = incomingShareCode else { return }
                incomingShareCode = nil
                Task { await fetchCode(code) }
            }
            Button("Cancel", role: .cancel) { incomingShareCode = nil }
        } message: {
            Text("Only continue if you trust the sender. This uses the single-use code and lets you review what to restore.")
        }
        // Enter a code to restore from someone else. A dedicated sheet rather than an
        // alert-hosted TextField: tvOS does not support interactive text fields inside
        // `.alert` (the Siri Remote can't focus/type into one — the row renders but is
        // functionally inert), so this is the one code path that actually works on
        // both iOS and tvOS. See ShareCodeEntryView below.
        .sheet(isPresented: $showCodeEntry) {
            ShareCodeEntryView { entered in
                Task { await fetchCode(entered) }
            }
        }
        #if os(iOS)
        // Export: pick what to include, then share.
        .sheet(isPresented: $showExportPicker) {
            BackupContentsPicker(mode: .export, available: backup.currentDeviceContents()) { contents in
                if let url = backup.exportSnapshotFile(including: contents) {
                    exportURL = url
                    showShareSheet = true
                } else {
                    ToastCenter.shared.show("Couldn't create export", systemImage: "exclamationmark.triangle")
                }
            }
        }
        // File restore: pick what to apply from the imported file.
        .sheet(isPresented: $showFileRestorePicker) {
            BackupContentsPicker(mode: .restore, available: pendingImportContents) { contents in
                if let url = pendingImportURL {
                    let ok = backup.importSnapshotFile(url, restoring: contents)
                    ToastCenter.shared.show(ok ? "Snapshot imported" : "Import failed",
                                            systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle")
                }
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let exportURL { ShareSheet(items: [exportURL]) }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.novaSnapshot, .json, .data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    // Read what the file contains, then let the user choose.
                    if let contents = backup.contentsOfSnapshotFile(url), !contents.isEmpty {
                        pendingImportURL = url
                        pendingImportContents = contents
                        showFileRestorePicker = true
                    } else {
                        ToastCenter.shared.show("Couldn't read snapshot", systemImage: "exclamationmark.triangle")
                    }
                }
            case .failure:
                ToastCenter.shared.show("Import cancelled", systemImage: "xmark.circle")
            }
        }
        // Data restore (from URL download or QR): pick what to apply.
        .sheet(isPresented: $showDataRestorePicker) {
            BackupContentsPicker(mode: .restore, available: pendingImportContents) { contents in
                if let data = pendingImportData {
                    let ok = backup.importSnapshotData(data, restoring: contents)
                    ToastCenter.shared.show(ok ? "Snapshot imported" : "Import failed",
                                            systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle")
                }
            }
        }
        // QR scanner: decodes a URL, then downloads + imports it.
        .sheet(isPresented: $showQRScanner) {
            QRScannerView { code in
                if let url = URL(string: code.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    Task { await downloadAndPrepare(url) }
                } else {
                    ToastCenter.shared.show("That QR code isn't a link", systemImage: "qrcode")
                }
            }
        }
        // URL entry for restoring from a link.
        .alert("Restore from a Link", isPresented: $showURLEntry) {
            TextField("Nova setup link or snapshot URL", text: $urlText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Download") {
                if let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    Task { await downloadAndPrepare(url) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paste a Nova setup link or a direct link to a snapshot file.")
        }
        #endif
    }

    #if os(iOS)
    /// Downloads a snapshot from a URL, inspects its contents, and opens the restore
    /// picker so the user chooses what to apply.
    private func downloadAndPrepare(_ url: URL) async {
        if let code = DeepLink.setupCode(from: url) {
            incomingShareCode = code
            return
        }
        isDownloading = true
        defer { isDownloading = false }
        guard let data = await backup.downloadSnapshot(from: url),
              let contents = backup.contentsOfSnapshotData(data), !contents.isEmpty else {
            ToastCenter.shared.show("Couldn't load a snapshot from that link",
                                    systemImage: "exclamationmark.triangle")
            return
        }
        pendingImportData = data
        pendingImportContents = contents
        showDataRestorePicker = true
    }
    #endif

    #if os(iOS) || os(macOS)
    private func copySetupText(_ value: String, label: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
        ToastCenter.shared.show(label, systemImage: "doc.on.doc")
    }
    #endif

    /// Message shown in the share-code result alert, including expiry.
    private var shareCodeMessage: String {
        guard let code = shareCode else { return "" }
        var msg = "Share this single-use code with one person:\n\n\(code)\n\nIt includes the decryption key, so treat it like a password. They enter it under Restore from a Code."
        if let exp = shareCodeExpiry {
            msg += "\n\nExpires \(dateText(exp))."
        }
        return msg
    }

    /// Uploads a snapshot with the chosen contents and shows the resulting code.
    private func createCode(including contents: BackupContents) async {
        isCreatingCode = true
        defer { isCreatingCode = false }
        guard let result = await backup.createShareCode(including: contents) else {
            ToastCenter.shared.show("Couldn't create a share code", systemImage: "exclamationmark.triangle")
            return
        }
        shareCode = result.code
        shareCodeExpiry = result.expiresAt
        showShareCodeResult = true
    }

    /// Fetches a snapshot by code, then opens the restore picker (same warnings).
    private func fetchCode(_ code: String) async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isFetchingCode = true
        defer { isFetchingCode = false }
        guard let data = await backup.fetchSharedSnapshot(code: trimmed),
              let contents = backup.contentsOfSnapshotData(data), !contents.isEmpty else {
            ToastCenter.shared.show("No snapshot found for that code", systemImage: "exclamationmark.triangle")
            return
        }
        pendingImportData = data
        pendingImportContents = contents
        showCodeRestorePicker = true
    }

    private func performRestore(_ contents: BackupContents = .all) {
        let ok = backup.restoreFromCloud(restoring: contents)
        restoreResult = ok
            ? "Restored. Reopen the app to fully apply restored sources and logins."
            : "Couldn't find a snapshot to restore."
        if ok { ToastCenter.shared.show("Restored from iCloud", systemImage: "checkmark.icloud.fill") }
    }

    private func dateText(_ date: Date) -> String {
        date.mediumDateTimeText
    }
}

/// A dedicated full-screen entry form for pasting/typing a share code, used by
/// "Restore from a Code" instead of an alert-hosted TextField.
///
/// tvOS does not support interactive text entry inside `.alert` — a TextField
/// listed among an alert's actions compiles and renders, but the Siri Remote has no
/// way to focus or type into it, so a code restore built that way silently cannot be
/// used on Apple TV even though the button that opens it is right there. A TextField
/// in an ordinary (non-alert) view is the platform's actual supported path: focusing
/// it brings up tvOS's own full-screen system keyboard. Using the same view on both
/// platforms means this only needs to work correctly once.
struct ShareCodeEntryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var code: String = ""
    @FocusState private var fieldFocused: Bool
    var onSubmit: (String) -> Void

    private var trimmedCode: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Spacer(minLength: 0)

            Text("Restore from a Code")
                .font(Theme.Font.screenTitle())
                .screenTitleStyle()
                .foregroundStyle(Theme.Colors.textPrimary)

            Text("Enter the code shared with you. You'll choose what to restore, and be warned before applying any logins.")
                .font(.appFont(17))
                .foregroundStyle(Theme.Colors.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)

            TextField("Share code", text: $code)
                .focused($fieldFocused)
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .submitLabel(.go)
                #endif
                .font(.appFont(24, weight: .semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                .onSubmit(submit)

            HStack(spacing: Theme.Spacing.md) {
                FocusableButton(title: "Cancel", systemImage: "xmark") { dismiss() }
                    .frame(maxWidth: .infinity)
                FocusableButton(title: "Look Up", systemImage: "arrow.down.square",
                                prominent: true) { submit() }
                    .frame(maxWidth: .infinity)
                    .disabled(trimmedCode.isEmpty)
                    .opacity(trimmedCode.isEmpty ? 0.5 : 1)
            }
            .frame(maxWidth: 480)

            Spacer(minLength: 0)
        }
        .padding(Theme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        #if os(iOS)
        .onAppear { fieldFocused = true }
        #endif
    }

    private func submit() {
        guard !trimmedCode.isEmpty else { return }
        let entered = trimmedCode
        dismiss()
        onSubmit(entered)
    }
}

#if os(iOS)
/// Wraps UIActivityViewController for sharing the exported snapshot file.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
