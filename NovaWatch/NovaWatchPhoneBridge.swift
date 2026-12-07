#if os(iOS)
import SwiftUI
import WatchConnectivity

struct NovaWatchSyncView: View {
    @ObservedObject var library: LibraryStore
    @ObservedObject private var profiles = ViewingProfileStore.shared
    @AppStorage(NovaWatchSnapshot.sharingKey) private var enabled = false
    @Environment(\.scenePhase) private var phase

    private struct Payload: Equatable {
        let profile: String
        let enabled: Bool
        let rows: [NovaWatchSnapshot.Row]
    }

    private var payload: Payload {
        let allowed = enabled && profiles.profiles.count == 1 && !profiles.activeProfile.isKidsProfile
        let rows = allowed ? library.collapseToShow(
            library.items.filter { $0.hasResumePoint && !$0.isHidden }
                .sorted { ($0.lastPlayedDate ?? .distantPast) > ($1.lastPlayedDate ?? .distantPast) }
        ).prefix(NovaWatchSnapshot.maximumRows).compactMap { item -> NovaWatchSnapshot.Row? in
            let episode = item.episode.map { "S\($0.season) E\($0.number)" }
            let fraction = item.duration.flatMap { duration in
                duration > 0 ? item.lastPlayedPosition / duration : nil
            }
            return NovaWatchSnapshot.Row(title: item.episode == nil ? item.title : (item.seriesTitle ?? "Tracked series"),
                                         episode: episode, progress: fraction)
        } : []
        return Payload(profile: String(describing: profiles.activeProfileID), enabled: allowed, rows: rows)
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .allowsHitTesting(false).accessibilityHidden(true)
            .onChange(of: payload, initial: true) { _, value in publish(value) }
            .onChange(of: phase) { _, value in
                if value == .active || value == .background { publish(payload) }
            }
    }

    private func publish(_ value: Payload) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        NovaWatchPhoneBridge.shared.publish(.init(sharingEnabled: value.enabled, rows: value.rows))
    }
}

@MainActor
private final class NovaWatchPhoneBridge: NSObject, WCSessionDelegate {
    static let shared = NovaWatchPhoneBridge()
    private var latest: NovaWatchSnapshot?

    func publish(_ snapshot: NovaWatchSnapshot) {
        guard WCSession.isSupported() else { return }
        latest = snapshot
        let session = WCSession.default
        if session.delegate !== self {
            session.delegate = self
            session.activate()
        }
        sendLatestIfReady()
    }

    private func sendLatestIfReady() {
        guard let data = latest?.data(), WCSession.default.activationState == .activated else { return }
        // Retains only the newest snapshot. A disable update replaces titles with an empty payload.
        try? WCSession.default.updateApplicationContext([NovaWatchSnapshot.contextKey: data])
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.sendLatestIfReady() }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.sendLatestIfReady() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in WCSession.default.activate() }
    }
}
#endif

