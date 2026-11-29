import Foundation

// Minimal declarations needed to compile the production policy without app UI.
enum AppTab { case home, library, movies }
struct BackupSnapshot {
    var settings: [String: String] = [:]
    var addonsJSON: Data?
    var deletionAcknowledgements: [String: Double] = [:]
}

@main
@MainActor
struct WhatsNewChecks {
    static var count = 0

    static func check(_ result: @autoclosure () -> Bool, _ message: String) {
        precondition(result(), message)
        count += 1
    }

    static func main() throws {
        let suite = "nova.whatsnew.checks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Isolated defaults unavailable") }
        defer { defaults.removePersistentDomain(forName: suite) }

        let note = WhatsNew.note(for: "1.7")!
        let tracker = WhatsNewTracker(defaults: defaults, version: "1.7")
        check(tracker.shouldShow(), "Fresh authored revision is offered")
        defaults.set("147", forKey: "whatsNew.lastSeenBuild")
        check(tracker.shouldShow(), "Legacy build acknowledgement does not hide new content")

        // The common sheet onDismiss acknowledgement runs after Continue closes the launch sheet.
        tracker.markSeen()
        check(!tracker.shouldShow(), "Continue acknowledges the current revision")
        check(!WhatsNewTracker(defaults: defaults, version: "1.7").shouldShow(), "Relaunch remains dismissed")
        defaults.set("148", forKey: "whatsNew.lastSeenBuild")
        check(!tracker.shouldShow(), "A build-only increment does not reopen content")

        let revised = ReleaseNote(version: "1.7", headline: note.headline,
                                  features: note.features, revision: "1.7-next-authored-revision")
        let revisedTracker = WhatsNewTracker(defaults: defaults, version: "1.7", note: revised)
        check(revisedTracker.shouldShow(), "Revised authored content appears once")
        // The sheet's onDismiss action calls the same acknowledgement for a swipe.
        revisedTracker.markSeen()
        check(!WhatsNewTracker(defaults: defaults, version: "1.7", note: revised).shouldShow(),
              "Interactive dismissal remains acknowledged after relaunch")

        defaults.set("1.7-old-cloud", forKey: "whatsNew.lastSeenBuild")
        check(!revisedTracker.shouldShow(), "Legacy cloud preference cannot reset new acknowledgement")
        check(SettingsDataPolicy.domain(for: "whatsNew.lastSeenBuild") == nil,
              "Legacy acknowledgement is excluded from cloud preferences")
        check(SettingsDataPolicy.domain(for: "nova.whatsNew.localSeenRevision") == nil,
              "New acknowledgement is excluded from cloud preferences")
        var legacy = BackupSnapshot()
        legacy.settings = ["whatsNew.lastSeenBuild": "old", "settings.sample": "kept"]
        let sanitized = SettingsDataPolicy.sanitizeSnapshot(legacy, deletedAt: [:], paused: [])
        check(sanitized.settings == ["settings.sample": "kept"],
              "Legacy snapshot decoding keeps unrelated preferences without exporting acknowledgement")

        _ = revisedTracker.currentNote
        check(!revisedTracker.shouldShow(), "Manual Settings reading does not reopen the sheet")
        let unknown = WhatsNewTracker(defaults: defaults, version: "9.9")
        check(!unknown.shouldShow() && unknown.currentNote.version == "9.9",
              "Unknown version never auto-shows old notes as new")

        // A small wiring check accompanies the production-state assertions above.
        let root = try String(contentsOfFile: "Nova/Views/RootView.swift", encoding: .utf8)
        let whatsNewView = try String(contentsOfFile: "Nova/Views/Settings/WhatsNewView.swift", encoding: .utf8)
        check(root.contains(".sheet(isPresented: $showWhatsNew, onDismiss: {") &&
              root.contains("WhatsNewTracker.shared.markSeen()\n            })") &&
              root.contains("WhatsNewView(note: WhatsNewTracker.shared.currentNote) {\n                    showWhatsNew = false") &&
              !root.contains("WhatsNewTracker.shared.markSeen()\n                    showWhatsNew = false") &&
              whatsNewView.contains("@Environment(\\.dismiss) private var dismiss") &&
              whatsNewView.contains("onDismiss()\n                    dismiss()"),
              "Dismissal uses the common sheet acknowledgement and native view dismissal")
        print("PASS: \(count) Whats New production-policy checks")
    }
}
