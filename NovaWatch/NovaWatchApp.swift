import SwiftUI
import WatchConnectivity

@main
struct NovaWatchApp: App {
    @StateObject private var sync = NovaWatchInbox()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    content(at: context.date)
                }
                .navigationTitle("Nova")
            }
            .task { sync.activate() }
            .onChange(of: scenePhase) { _, value in
                if value == .active { sync.activate() }
            }
        }
    }

    @ViewBuilder
    private func content(at now: Date) -> some View {
        if let snapshot = sync.snapshot, snapshot.sharingEnabled, snapshot.isFresh(at: now) {
            if snapshot.rows.isEmpty {
                message("Nothing to resume", detail: "Start watching in Nova on your iPhone.", icon: "play.rectangle")
            } else {
                List {
                    Section("Continue Watching") {
                        ForEach(Array(snapshot.rows.enumerated()), id: \.offset) { _, row in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title).font(.headline)
                                if let episode = row.episode {
                                    Text(episode).font(.caption).foregroundStyle(.secondary)
                                }
                                if let percent = row.percent {
                                    ProgressView(value: Double(percent), total: 100)
                                        .tint(.red).accessibilityLabel("Watched")
                                    Text("\(percent)% watched").font(.caption2).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                    Text("Synced \(snapshot.updatedAt, style: .relative) ago")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        } else if let snapshot = sync.snapshot, snapshot.sharingEnabled {
            message("Refresh on iPhone", detail: "Open Nova on your iPhone to update this list.", icon: "arrow.clockwise")
        } else {
            message("Sync from iPhone",
                    detail: "In Nova, go to Settings → Playback and turn on Share with Apple Watch.",
                    icon: "applewatch")
        }
    }

    private func message(_ title: String, detail: String, icon: String) -> some View {
        ScrollView {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.title3).foregroundStyle(.red).accessibilityHidden(true)
                Text(title).font(.headline)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }.multilineTextAlignment(.center).padding(.horizontal, 6)
        }
    }
}

@MainActor
private final class NovaWatchInbox: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var snapshot: NovaWatchSnapshot?

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.delegate !== self {
            session.delegate = self
            session.activate()
        }
        if session.activationState == .activated {
            accept(session.receivedApplicationContext[NovaWatchSnapshot.contextKey] as? Data)
        }
    }

    private func accept(_ data: Data?) {
        snapshot = NovaWatchSnapshot.read(data)
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let data = session.receivedApplicationContext[NovaWatchSnapshot.contextKey] as? Data
        Task { @MainActor in self.accept(data) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let data = applicationContext[NovaWatchSnapshot.contextKey] as? Data
        Task { @MainActor in self.accept(data) }
    }
}

