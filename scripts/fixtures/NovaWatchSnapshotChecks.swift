import Foundation

@main struct WatchSnapshotChecks {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_764_000_000)
        let row = NovaWatchSnapshot.Row(title: "  Show  ", episode: "S2 E1", progress: 0.477)!
        precondition(row.title == "Show" && row.percent == 47 && row.episode == "S2 E1")
        precondition(NovaWatchSnapshot.Row(title: " ", episode: nil, progress: nil) == nil)
        precondition(NovaWatchSnapshot.Row(title: "Movie", episode: nil, progress: .infinity)?.percent == nil)
        precondition(NovaWatchSnapshot.Row(title: "Movie", episode: nil, progress: -1)?.percent == nil)
        precondition(NovaWatchSnapshot.Row(title: "Movie", episode: nil, progress: 1)?.percent == 99)
        precondition(NovaWatchSnapshot.Row(title: String(repeating: "a", count: 150), episode: nil, progress: nil)?.title.count == 100)
        let enabled = NovaWatchSnapshot(sharingEnabled: true, rows: Array(repeating: row, count: 8), updatedAt: now)
        precondition(NovaWatchSnapshot.read(enabled.data()) == enabled && enabled.rows.count == 5)
        precondition(enabled.isFresh(at: now) && !enabled.isFresh(at: now.addingTimeInterval(86_400)))
        precondition(!enabled.isFresh(at: now.addingTimeInterval(-301)))
        let disabled = NovaWatchSnapshot(sharingEnabled: false, rows: [row], updatedAt: now)
        precondition(NovaWatchSnapshot.read(disabled.data())?.rows.isEmpty == true)
        precondition(NovaWatchSnapshot.read(Data(repeating: 1, count: 16_384)) == nil)
        let invalid = Data(#"{"sharingEnabled":false,"updatedAt":0,"rows":[{"title":"Unexpected","percent":120}]}"#.utf8)
        precondition(NovaWatchSnapshot.read(invalid) == nil)
        print("11 Watch snapshot policy checks passed.")
    }
}
