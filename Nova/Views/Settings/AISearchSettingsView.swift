import SwiftUI

/// Nova's hosted AI requires only a family code. Self-hosted service setup
/// stays available as a separate, explicitly configured option.
struct AISearchSettingsView: View {
    @AppStorage(AISearchService.providerKey) private var providerRaw = AISearchService.provider.rawValue
    @AppStorage(NovaPortableAISettings.preferenceKey) private var suggestedProvider = ""
    @AppStorage(SafeMode.key) private var safeMode = false

    @State private var code = ""
    @State private var unlocking = false
    @State private var editingCode = false
    @State private var hasFamilyAccess = false
    @State private var familyMessage: String?
    @State private var checking = false
    @State private var checkPassed = false
    @State private var connectionMessage: String?
    @State private var customAddress = ""
    @State private var customToken = ""
    @State private var showingAdvanced = false

    private var isHosted: Bool {
        AISearchService.workerURL?.absoluteString == NovaWorkerConfiguration.defaultBaseURL
    }

    private var isAISelected: Bool { providerRaw == AIProvider.worker.rawValue }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("AI & Family")
                        .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text("Find something to watch or build collections with Nova AI. Enter your family code once on each device.")
                        .font(.body)
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
                if safeMode {
                    Label("Online AI is paused in Safe Mode.", systemImage: "shield")
                        .foregroundStyle(Theme.Colors.warning)
                }
                familyAccess
                searchMode
                advanced
            }
            .frame(maxWidth: 780, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.edge)
            .padding(.vertical, Theme.Spacing.lg)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.Colors.appBackground.ignoresSafeArea())
        .dismissKeyboardOnTap()
        .onAppear {
            hasFamilyAccess = AISearchService.hasFamilyAccess
            if !isHosted {
                customAddress = AISearchService.workerURLString
                customToken = AISearchService.tokenForCurrentWorker ?? ""
            }
        }
        .onChange(of: safeMode) { _, _ in resetFeedback() }
        .onDisappear { code = "" }
    }

    private var familyAccess: some View {
        card("Nova AI", icon: "sparkles") {
            if hasFamilyAccess && !editingCode {
                Label("Family access saved on this device", systemImage: "checkmark.circle")
                    .foregroundStyle(Theme.Colors.success)
                if !isAISelected || !isHosted {
                    Button("Use Nova AI") {
                        AISearchService.useHostedWorkerForSharedSetup()
                        suggestedProvider = ""
                        resetFeedback()
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                }
                Button("Enter a new family code") {
                    editingCode = true
                    resetFeedback()
                }
                .buttonStyle(NovaChipButtonStyle(providesSurface: true))
            } else {
                Text("Use the four-digit code from your household. No ChatGPT account or API key needed.")
                    .foregroundStyle(Theme.Colors.textSecondary)
                SecureField("Family code", text: $code)
                    .accessibilityLabel("Four-digit family code")
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .padding(12)
                    .background(Theme.Colors.appBackground, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: 320, alignment: .leading)
                    .disabled(unlocking || safeMode)
                Button(unlocking ? "Checking code…" : "Unlock Nova AI") { unlock() }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                    .disabled(unlocking || safeMode || !NovaFamilyAccess.isValidCode(code))
                if editingCode && hasFamilyAccess {
                    Button("Cancel") {
                        code = ""
                        editingCode = false
                        resetFeedback()
                    }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                    .disabled(unlocking)
                }
            }
            if let familyMessage {
                Label(familyMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Theme.Colors.warning)
            }
        }
    }

    private var searchMode: some View {
        card("Search mode", icon: "magnifyingglass") {
            Text(isAISelected ? (isHosted ? "Nova AI selected" : "Custom service selected") : "Local Search selected")
                .fontWeight(.semibold)
            Text("Local Search finds titles already in your library and works offline.")
                .foregroundStyle(Theme.Colors.textSecondary)
            if isAISelected {
                Button("Switch to Local Search") {
                    AISearchService.provider = .local
                    resetFeedback()
                }
                .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                .disabled(unlocking || checking)
                if !isHosted || hasFamilyAccess {
                    Button(checking ? "Checking…" : "Test AI connection") { testConnection() }
                        .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                        .disabled(safeMode || checking || unlocking)
                }
            }
            if let connectionMessage {
                Label(connectionMessage, systemImage: checkPassed ? "checkmark.circle" : "info.circle")
                    .foregroundStyle(checkPassed ? Theme.Colors.success : Theme.Colors.textSecondary)
            }
        }
    }

    private var advanced: some View {
        card("Advanced", icon: "slider.horizontal.3") {
            Button(showingAdvanced ? "Hide custom service" : "Configure a custom service") {
                showingAdvanced.toggle()
            }
            .buttonStyle(NovaChipButtonStyle(providesSurface: true))
            if showingAdvanced {
                Text("Only use this if you run a Nova-compatible AI service. The address and token stay on this device.")
                    .foregroundStyle(Theme.Colors.textSecondary)
                TextField("HTTPS service address", text: $customAddress)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    #endif
                    .padding(12)
                    .background(Theme.Colors.appBackground, in: RoundedRectangle(cornerRadius: 12))
                SecureField("Custom service token (optional)", text: $customToken)
                    .padding(12)
                    .background(Theme.Colors.appBackground, in: RoundedRectangle(cornerRadius: 12))
                Button("Save and use custom service") { saveCustomService() }
                    .buttonStyle(NovaChipButtonStyle(providesSurface: true))
                    .disabled(unlocking || checking)
            }
        }
    }

    private func card<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    private func resetFeedback() {
        familyMessage = nil
        connectionMessage = nil
        checkPassed = false
    }

    private func unlock() {
        guard !unlocking, !checking, !safeMode else { return }
        let enteredCode = code
        code = ""
        unlocking = true
        resetFeedback()
        Task {
            defer { unlocking = false }
            do {
                try await AISearchService.unlockFamilyAccess(code: enteredCode)
                AISearchService.useHostedWorkerForSharedSetup()
                suggestedProvider = ""
                hasFamilyAccess = true
                editingCode = false
                checkPassed = true
                connectionMessage = "Family access verified. Nova AI is ready."
            } catch {
                familyMessage = (error as? NovaFamilyAccess.Error)?.errorDescription
                    ?? (error as? AISearchError)?.errorDescription
                    ?? "Couldn’t save family access. Try again."
            }
        }
    }

    private func testConnection() {
        guard !checking, !unlocking, !safeMode else { return }
        checking = true
        resetFeedback()
        Task {
            defer { checking = false }
            do {
                try await AISearchService.testConnection()
                checkPassed = true
                connectionMessage = "Connection verified. No search was run."
            } catch {
                if (error as? AISearchError) == .familyAccessRequired {
                    hasFamilyAccess = false
                    editingCode = true
                }
                connectionMessage = (error as? AISearchError)?.errorDescription
                    ?? "Couldn’t verify the connection. Try again."
            }
        }
    }

    private func saveCustomService() {
        resetFeedback()
        guard let base = NovaWorkerConfiguration.baseURL(customAddress), !customAddress.isEmpty,
              base.absoluteString != NovaWorkerConfiguration.defaultBaseURL,
              AISearchService.saveWorkerConfiguration(address: base.absoluteString, token: customToken) else {
            connectionMessage = "Enter a valid HTTPS address for your own Nova-compatible service."
            return
        }
        AISearchService.provider = .worker
        suggestedProvider = ""
        connectionMessage = "Custom service saved. Test the connection before searching."
    }
}
