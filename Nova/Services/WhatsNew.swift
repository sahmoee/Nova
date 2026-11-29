//
//  WhatsNew.swift
//  Nova
//
//  Authored release notes are offered once per content revision, and remain
//  reachable from Settings. Build-number-only changes do not reopen them.
//

import Foundation
import Combine

struct ReleaseFeature: Identifiable {
    let id = UUID()
    let symbol: String
    let title: String
    let detail: String
    /// Optional deep link: when set, the What's New screen shows a "Try it" button
    /// that dismisses the sheet and jumps to this tab.
    var tryItTab: AppTab? = nil
}

struct ReleaseNote: Identifiable {
    let version: String          // marketing version, e.g. "2"
    let headline: String
    let features: [ReleaseFeature]
    var revision: String = ""
    var id: String { revision.isEmpty ? version : revision }
}

enum WhatsNew {

    /// The changelog. Newest version first. Add a new entry on every release.
    static let releases: [ReleaseNote] = [
        ReleaseNote(
            version: "1.7",
            headline: "More ways to watch and stay in sync",
            features: [
                ReleaseFeature(
                    symbol: "play.rectangle.on.rectangle",
                    title: "Continue Watching and Next Up",
                    detail: "Pick up a movie or episode from Home, and find the next aired episode in Nova Tracker. Tracker-only progress opens the title for you to choose a source.",
                    tryItTab: .home
                ),
                ReleaseFeature(
                    symbol: "clock.arrow.circlepath",
                    title: "Your viewing history",
                    detail: "Nova Tracker shows a paged rewatch timeline, recent activity and watch-time summaries for the history loaded so far."
                ),
                ReleaseFeature(
                    symbol: "arrow.triangle.2.circlepath.icloud",
                    title: "Sync and restore controls",
                    detail: "See pending Tracker changes and sync errors, preview a portable Tracker backup on iPhone or iPad, and choose which sections to restore."
                ),
                ReleaseFeature(
                    symbol: "rectangle.stack.badge.play",
                    title: "Know your sources",
                    detail: "Check saved watchlist source references, compare playable copies in title details, and see source information before playback. Connectivity is not verified until you play."
                ),
                ReleaseFeature(
                    symbol: "person.crop.circle",
                    title: "A Home for each profile",
                    detail: "Choose each profile's Home rows, auto-advance and artwork motion preferences in Settings."
                )
            ],
            revision: "1.7-2026-11-21"
        ),
        ReleaseNote(
            version: "3",
            headline: "A cinematic redesign and smarter sources",
            features: [
                ReleaseFeature(
                    symbol: "play.rectangle.on.rectangle",
                    title: "Apple TV-style detail screen",
                    detail: "Shows and movies open the same cinematic detail screen everywhere, with a centered hero, a season rail, and a rail of episode cards for each season.",
                    tryItTab: .library
                ),
                ReleaseFeature(
                    symbol: "rectangle.stack",
                    title: "Shows stay together",
                    detail: "Your library and Home rows list each show once instead of a card per episode, with every season and episode stacked under the show.",
                    tryItTab: .home
                ),
                ReleaseFeature(
                    symbol: "arrow.triangle.2.circlepath",
                    title: "Automatic stream failover",
                    detail: "Dead or expired links are detected and skipped automatically, so playback moves on to the next working stream."
                ),
                ReleaseFeature(
                    symbol: "photo",
                    title: "Sharper artwork",
                    detail: "Posters, backdrops, and episode stills load at higher resolution and keep their correct shape, so nothing looks stretched."
                ),
                ReleaseFeature(
                    symbol: "slider.horizontal.3",
                    title: "Controls that fit your screen",
                    detail: "Player controls are reachable on every device, and screens size themselves to your iPhone or iPad."
                )
            ]
        ),
        ReleaseNote(
            version: "1.2",
            headline: "A new look on every screen, plus watch tracking",
            features: [
                ReleaseFeature(
                    symbol: "paintbrush",
                    title: "Cinematic redesign, your way",
                    detail: "New Home, Library, detail sheet, floating tab bar, and refined buttons and cards everywhere. Every screen has a style picker in Settings, Appearance, so the classic look is one tap away."
                ),
                ReleaseFeature(
                    symbol: "checkmark.circle",
                    title: "Watch tracking",
                    detail: "Mark titles watched or unwatched from the detail page or by long-pressing a poster, with a green checkmark badge on watched artwork."
                ),
                ReleaseFeature(
                    symbol: "puzzlepiece.extension",
                    title: "Smarter addon management",
                    detail: "Group addons into categories, ping them all with one Health check, and export or import your whole addon setup as a file."
                ),
                ReleaseFeature(
                    symbol: "textformat.size",
                    title: "Text size and easier paste",
                    detail: "The whole app now follows your system text size, with an in-app size slider, and link fields have one-tap Paste."
                )
            ]
        ),
        ReleaseNote(
            version: "3-old",
            headline: "A cinematic redesign and smarter sources",
            features: [
                ReleaseFeature(
                    symbol: "paintpalette",
                    title: "Apple TV style redesign",
                    detail: "A dark, cinematic look with a featured banner and an accent color drawn from the artwork you're viewing."
                ),
                ReleaseFeature(
                    symbol: "checkmark.seal",
                    title: "Source health badges",
                    detail: "Streams show Cached, Fast, 4K, HDR, Dolby Vision, Dolby Atmos, Low Seed Risk, and source at a glance."
                ),
                ReleaseFeature(
                    symbol: "wand.and.stars",
                    title: "Smart source ranking",
                    detail: "The best stream is chosen across resolution, HDR, audio, codec, seeders, and file size, not just quality."
                ),
                ReleaseFeature(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: "Movies & Shows filter",
                    detail: "Filter your Library by movies or shows on top of Recently Added, Favorites, and Continue Watching."
                ),
                ReleaseFeature(
                    symbol: "sparkle.magnifyingglass",
                    title: "A fresh Discover every time",
                    detail: "Discover reshuffles its rows on each visit and shows a different selection than Home."
                )
            ]
        ),
        ReleaseNote(
            version: "2",
            headline: "Network drives, backup, and a smoother player",
            features: [
                ReleaseFeature(
                    symbol: "externaldrive.connected.to.line.below",
                    title: "Stream from SMB drives",
                    detail: "Play video straight from your network shares. Nothing is copied to the device."
                ),
                ReleaseFeature(
                    symbol: "icloud.and.arrow.up",
                    title: "iCloud backup & restore",
                    detail: "Save your sources, settings, and logins to iCloud and restore them on another device."
                ),
                ReleaseFeature(
                    symbol: "play.rectangle.on.rectangle",
                    title: "Up-next & auto-play",
                    detail: "A countdown card cues the next episode, and controls now get out of the way while you watch."
                ),
                ReleaseFeature(
                    symbol: "checkmark.circle",
                    title: "Watched markers & resume",
                    detail: "Episodes show watched and in-progress states, with a quick jump to the next unwatched one."
                ),
                ReleaseFeature(
                    symbol: "key",
                    title: "Quick service sign-in",
                    detail: "Open the right page to get an API key or sign in for each connected service."
                )
            ]
        )
    ]

    /// The release note matching a given marketing version, if any.
    static func note(for version: String) -> ReleaseNote? {
        releases.first { $0.version == version }
    }

    /// The newest release note.
    static var latest: ReleaseNote? { releases.first }

    /// Settings can still open an unknown version without presenting old notes.
    static func fallbackNote(version: String) -> ReleaseNote {
        ReleaseNote(
            version: version,
            headline: "Release notes unavailable",
            features: [
                ReleaseFeature(
                    symbol: "info.circle",
                    title: "No notes for this version",
                    detail: "There are no authored release notes for this version of Nova."
                )
            ]
        )
    }

    /// Unknown versions get a neutral note in Settings, never old notes called new.
    static func resolvedNote(for version: String) -> ReleaseNote {
        note(for: version) ?? fallbackNote(version: version)
    }
}

// MARK: - Version / build tracking

@MainActor
final class WhatsNewTracker: ObservableObject {
    static let shared = WhatsNewTracker()

    // This local-only key is excluded from cloud preferences and snapshots.
    private let key = "nova.whatsNew.localSeenRevision"
    private let defaults: UserDefaults
    private let versionOverride: String?
    private let noteOverride: ReleaseNote?

    init(defaults: UserDefaults = .standard, version: String? = nil, note: ReleaseNote? = nil) {
        self.defaults = defaults
        versionOverride = version
        noteOverride = note
    }

    /// The app's current marketing version from the bundle (CFBundleShortVersionString).
    var currentVersion: String {
        versionOverride ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
    }

    /// The app's current build number from the bundle (CFBundleVersion).
    var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    /// The release note to show for the current version (authored or fallback).
    var currentNote: ReleaseNote {
        noteOverride ?? WhatsNew.resolvedNote(for: currentVersion)
    }

    private var authoredNote: ReleaseNote? {
        noteOverride ?? WhatsNew.note(for: currentVersion)
    }

    /// Only an authored revision is offered automatically. Old build acknowledgements
    /// cannot acknowledge newly authored content.
    func shouldShow() -> Bool {
        guard let note = authoredNote, !note.revision.isEmpty else { return false }
        return defaults.string(forKey: key) != note.revision
    }

    /// Continue and interactive sheet dismissal share this idempotent acknowledgement.
    func markSeen() {
        guard let note = authoredNote, !note.revision.isEmpty else { return }
        defaults.set(note.revision, forKey: key)
    }
}
