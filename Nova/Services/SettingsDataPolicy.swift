import Foundation

/// Additive deletion markers protect updated devices from stale cloud mirrors and
/// automatic setup backups. A device-only reset pauses that category's sync until
/// the user explicitly chooses Push or Pull.
enum SettingsDataDomain: String, CaseIterable, Identifiable {
    case history, preferences, library, addons
    var id: String { rawValue }
    var title: String {
        switch self {
        case .history: return "Watch History"
        case .preferences: return "Preferences"
        case .library: return "Library"
        case .addons: return "Addons"
        }
    }
    var deletionKey: String { "nova.data.deletedAt." + rawValue }
    var pausedKey: String { "nova.data.paused." + rawValue }
    var appliedKey: String { "nova.data.appliedDeletion." + rawValue }
}

/// A setup snapshot may carry a provider suggestion, but never a credential,
/// an endpoint, or permission to start sending requests from the destination.
enum NovaPortableAISettings {
    static let preferenceKey = "ai.portableProvider.v1"
    private static let legacyProviderKey = "ai.provider.v1"
    private static let allowedProviders: Set<String> = ["chatGPT", "worker", "local"]

    static func validatedProvider(_ value: String) -> String? {
        allowedProviders.contains(value) ? value : nil
    }

    static func isDeviceOnlyPreference(_ key: String) -> Bool {
        key.hasPrefix("ai.") || key.hasPrefix("chatgpt.") || key == "settings.safeMode"
    }

    static func suggestedProvider(in settings: [String: BackupValue]) -> String? {
        if case .string(let raw)? = settings[preferenceKey] { return validatedProvider(raw) }
        guard settings[preferenceKey] == nil else { return nil }
        if case .string(let raw)? = settings[legacyProviderKey] { return validatedProvider(raw) }
        if case .string(let address)? = settings["ai.workerURL"],
           !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           NovaWorkerConfiguration.baseURL(address) != nil {
            return "worker"
        }
        return nil
    }

    static func allowsBackupSecret(_ account: String) -> Bool {
        // The prior reader accepted arbitrary account names from external backups.
        // Only real legacy/exportable login accounts can now be written.
        if let credential = CredentialKey(rawValue: account) { return credential != .workerToken }
        if account == KeychainStore.realDebridTokenAccount { return true }
        return account.hasPrefix("smb.") && UUID(uuidString: String(account.dropFirst(4))) != nil
    }

    static func normalizedSnapshot(_ original: BackupSnapshot) -> BackupSnapshot {
        var snapshot = original
        let suggestion = suggestedProvider(in: original.settings)
        snapshot.settings = snapshot.settings.filter { !isDeviceOnlyPreference($0.key) }
        if let suggestion { snapshot.settings[preferenceKey] = .string(suggestion) }
        snapshot.secrets = snapshot.secrets.filter { allowsBackupSecret($0.key) }
        return snapshot
    }
}

enum SettingsDataPolicy {
    static let preferencePrefixes = ["settings.", "discover.", "player.", "home."]

    static func domain(for key: String) -> SettingsDataDomain? {
        if NovaPortableAISettings.isDeviceOnlyPreference(key) { return nil }
        if key.hasPrefix("whatsNew.") || key.hasPrefix("nova.whatsNew.") { return nil }
        if key.hasPrefix("cloud.offline.device.") { return .library }
        if ["stream.history.v1", "cloud.stream.history.v1"].contains(key) { return .history }
        if ["cloud.addons", "cloud.addons.explicitEmpty.v1"].contains(key) { return .addons }
        if ["cloud.library.v1", "cloud.library.revision", "cloud.collections.v1", "library.queue.v1"].contains(key) {
            return .library
        }
        if preferencePrefixes.contains(where: key.hasPrefix) || ["reco.feedback.v1", "cloud.reco.feedback.v1"].contains(key)
            || ["nova.tvFocusGlowEnabled", "nova.tvFocusGlowStrength"].contains(key) { return .preferences }
        return nil
    }

    static func snapshotDomain(for key: String) -> SettingsDataDomain? {
        key == NovaPortableAISettings.preferenceKey ? .preferences : domain(for: key)
    }

    static func cloudPreferenceKey(for key: String) -> String {
        key == "reco.feedback.v1" ? "cloud.reco.feedback.v1" : key
    }

    static func localPreferenceKey(for key: String) -> String {
        key == "cloud.reco.feedback.v1" ? "reco.feedback.v1" : key
    }

    static func accepts(revision: Double, deletedAt: Double, paused: Bool) -> Bool {
        !paused && (deletedAt <= 0 || (revision.isFinite && revision > deletedAt))
    }

    static func acceptsSnapshot(createdAt: Date, deletedAt: Double, paused: Bool) -> Bool {
        accepts(revision: createdAt.timeIntervalSince1970, deletedAt: deletedAt, paused: paused)
    }

    static func acceptsSnapshot(acknowledgedDeletion: Double, deletedAt: Double, paused: Bool) -> Bool {
        !paused && (deletedAt <= 0 || (acknowledgedDeletion.isFinite && acknowledgedDeletion >= deletedAt))
    }

    static func validSnapshotURL(_ value: String) -> URL? {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.fragment == nil else { return nil }
        return url
    }

    static func sanitizeSnapshot(_ original: BackupSnapshot,
                                 deletedAt: [SettingsDataDomain: Double],
                                 paused: Set<SettingsDataDomain>) -> BackupSnapshot {
        var snapshot = NovaPortableAISettings.normalizedSnapshot(original)
        func allowed(_ domain: SettingsDataDomain) -> Bool {
            acceptsSnapshot(acknowledgedDeletion: original.deletionAcknowledgements[domain.rawValue] ?? 0,
                            deletedAt: deletedAt[domain] ?? 0, paused: paused.contains(domain))
        }
        snapshot.settings = snapshot.settings.filter { key, _ in
            guard let domain = snapshotDomain(for: key), domain == .preferences || domain == .history else { return false }
            return allowed(domain)
        }
        if !allowed(.addons) { snapshot.addonsJSON = nil }
        return snapshot
    }

    static func preservingPausedCategories(in current: BackupSnapshot, previous: BackupSnapshot?,
                                           paused: Set<SettingsDataDomain>) -> BackupSnapshot {
        var result = NovaPortableAISettings.normalizedSnapshot(current)
        let previous = previous.map(NovaPortableAISettings.normalizedSnapshot)
        for domain in paused {
            result.settings = result.settings.filter { self.snapshotDomain(for: $0.key) != domain }
            for (key, value) in previous?.settings ?? [:] where self.snapshotDomain(for: key) == domain {
                result.settings[key] = value
            }
            if domain == .addons { result.addonsJSON = previous?.addonsJSON }
            result.deletionAcknowledgements[domain.rawValue] = previous?.deletionAcknowledgements[domain.rawValue]
        }
        return result
    }
}
