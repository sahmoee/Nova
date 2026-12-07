//
//  ViewingProfileStore.swift
//  Nova
//
//  Lightweight, synced viewing profiles and Apple TV experience preferences.
//  Profiles personalize ordering and smart rails without duplicating credentials or
//  source configuration. The shared library remains the source of truth.
//

import Foundation
import Combine

struct ViewingProfile: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var systemImage: String
    var preferredTags: [String]
    var isKidsProfile: Bool
    var createdAt: Date

    init(id: UUID = UUID(),
         name: String,
         systemImage: String = "person.crop.circle.fill",
         preferredTags: [String] = [],
         isKidsProfile: Bool = false,
         createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.systemImage = systemImage
        self.preferredTags = preferredTags
        self.isKidsProfile = isKidsProfile
        self.createdAt = createdAt
    }
}

struct AppleTVExperiencePreferences: Codable, Hashable {
    var autoAdvanceHero = true
    var showQuickAccess = true
    var showSourceHub = true
    var showSmartCollections = true
    var showWatchHistory = true
    var showBecauseYouWatched = true
    var reduceArtworkMotion = false
}

private struct ViewingProfileState: Codable {
    var profiles: [ViewingProfile]
    var activeProfileID: UUID
    var preferences: AppleTVExperiencePreferences
}

@MainActor
final class ViewingProfileStore: ObservableObject {
    static let shared = ViewingProfileStore()

    @Published private(set) var profiles: [ViewingProfile] {
        didSet {
            #if os(tvOS)
            if profiles.count != 1 || profiles.first?.isKidsProfile != false ||
                profiles.first?.id != oldValue.first?.id {
                TopShelfStorage.disable()
            }
            #endif
        }
    }
    @Published var activeProfileID: UUID {
        didSet {
            guard !applyingRemote, oldValue != activeProfileID else { return }
            // Each device remembers its own profile; switching on Apple TV no longer switches the iPhone.
            UserDefaults.standard.set(activeProfileID.uuidString, forKey: Self.deviceProfileKey)
            loadActivePreferences()
            persist()
        }
    }
    @Published var preferences: AppleTVExperiencePreferences {
        didSet {
            guard !applyingRemote else { return }
            saveActivePreferences()
            persist()
        }
    }
    @Published var spoilerSafeEpisodes = false {
        didSet {
            guard !applyingRemote else { return }
            UserDefaults.standard.set(spoilerSafeEpisodes, forKey: "nova.profile.spoilers.\(activeProfileID.uuidString)")
        }
    }

    private let backing = CloudBackedStore<ViewingProfileState>(key: PrefKey.viewingProfiles)
    private var applyingRemote = false
    private var legacyPreferences = AppleTVExperiencePreferences()
    private let localPreferencesKey = "nova.profile.homePreferences.v1"
    static let deviceProfileKey = "nova.profile.activeOnThisDevice.v1"

    /// The profile last used on this device, when it still exists; otherwise the synced choice.
    static func deviceProfile(in profiles: [ViewingProfile], fallback: UUID) -> UUID {
        if let raw = UserDefaults.standard.string(forKey: deviceProfileKey), let id = UUID(uuidString: raw),
           profiles.contains(where: { $0.id == id }) { return id }
        return profiles.contains(where: { $0.id == fallback }) ? fallback : profiles[0].id
    }
    private var cancellable: AnyCancellable?

    private init() {
        if let saved = backing.load(), !saved.profiles.isEmpty {
            profiles = saved.profiles
            activeProfileID = Self.deviceProfile(in: saved.profiles, fallback: saved.activeProfileID)
            preferences = saved.preferences
            legacyPreferences = saved.preferences
        } else {
            // Keep the never-configured profile stable across launches without
            // uploading a new profile or migrating anybody's saved preferences.
            let defaults = UserDefaults.standard
            let key = "nova.profile.localDefaultID"
            let id = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
            defaults.set(id.uuidString, forKey: key)
            let primary = ViewingProfile(id: id, name: "My Profile", systemImage: "person.crop.circle.fill")
            profiles = [primary]
            activeProfileID = primary.id
            preferences = AppleTVExperiencePreferences()
        }

        loadActivePreferences()

        cancellable = backing.externalChange
            .sink { [weak self] state in
                guard let self, !state.profiles.isEmpty else { return }
                self.applyingRemote = true
                self.profiles = state.profiles
                self.legacyPreferences = state.preferences
                self.activeProfileID = Self.deviceProfile(in: state.profiles, fallback: state.activeProfileID)
                self.loadActivePreferences()
                self.applyingRemote = false
            }
    }

    var activeProfile: ViewingProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles[0]
    }

    func select(_ profile: ViewingProfile) {
        activeProfileID = profile.id
    }

    @discardableResult
    func addProfile(name: String, systemImage: String, isKidsProfile: Bool = false) -> ViewingProfile? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, profiles.count < 6 else { return nil }
        let profile = ViewingProfile(name: clean,
                                     systemImage: systemImage,
                                     preferredTags: isKidsProfile ? ["kids", "family", "animation"] : [],
                                     isKidsProfile: isKidsProfile)
        profiles.append(profile)
        activeProfileID = profile.id
        persist()
        return profile
    }

    func update(_ profile: ViewingProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index] = profile
        persist()
    }

    func remove(_ profile: ViewingProfile) {
        guard profiles.count > 1 else { return }
        var all = storedPreferences()
        all[profile.id.uuidString] = nil
        writePreferences(all)
        profiles.removeAll { $0.id == profile.id }
        if activeProfileID == profile.id {
            activeProfileID = profiles[0].id
        }
        persist()
    }

    func setPreferredTags(_ tags: [String], for profile: ViewingProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].preferredTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        persist()
    }

    private func persist() {
        guard !applyingRemote else { return }
        backing.persist(ViewingProfileState(profiles: profiles,
                                            activeProfileID: activeProfileID,
                                            preferences: legacyPreferences))
    }

    private func storedPreferences() -> [String: AppleTVExperiencePreferences] {
        guard let data = UserDefaults.standard.data(forKey: localPreferencesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: AppleTVExperiencePreferences].self, from: data)) ?? [:]
    }

    private func writePreferences(_ all: [String: AppleTVExperiencePreferences]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: localPreferencesKey)
    }

    private func saveActivePreferences() {
        var all = storedPreferences()
        all[activeProfileID.uuidString] = preferences
        writePreferences(all)
    }

    private func loadActivePreferences() {
        let wasApplyingRemote = applyingRemote
        applyingRemote = true
        preferences = storedPreferences()[activeProfileID.uuidString] ?? legacyPreferences
        spoilerSafeEpisodes = UserDefaults.standard.bool(forKey: "nova.profile.spoilers.\(activeProfileID.uuidString)")
        applyingRemote = wasApplyingRemote
    }
}

@MainActor
enum EpisodeSpoilerPolicy {
    static func isHidden(_ episode: EpisodeInfo, in show: CatalogItem, library: LibraryStore) -> Bool {
        ViewingProfileStore.shared.spoilerSafeEpisodes &&
        !library.isEpisodeWatched(imdb: show.contentID.imdb, tmdb: show.contentID.tmdb,
                                  season: episode.season, number: episode.number)
    }

    static func displayTitle(_ episode: EpisodeInfo, in show: CatalogItem, library: LibraryStore) -> String {
        isHidden(episode, in: show, library: library) ? "Unwatched episode" : episode.displayTitle
    }

    static func overview(_ episode: EpisodeInfo, in show: CatalogItem, library: LibraryStore) -> String? {
        isHidden(episode, in: show, library: library) ? nil : episode.overview
    }

    static func stillURL(_ episode: EpisodeInfo, in show: CatalogItem, library: LibraryStore) -> URL? {
        isHidden(episode, in: show, library: library) ? nil : episode.stillURL
    }
}
