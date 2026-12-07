import Foundation

struct NovaWatchSnapshot: Codable, Equatable, Sendable {
    static let contextKey = "nova.watch.snapshot.v1"
    static let sharingKey = "nova.watch.sharePlayback"
    static let maximumRows = 5
    static let maxAge: TimeInterval = 24 * 60 * 60
    private static let maximumBytes = 16 * 1024

    struct Row: Codable, Equatable, Sendable {
        let title: String
        let episode: String?
        let percent: Int?

        init?(title: String, episode: String?, progress: Double?) {
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            self.title = String(title.prefix(100))
            self.episode = episode.map { String($0.prefix(20)) }
            self.percent = progress.flatMap {
                guard $0.isFinite, (0...1).contains($0) else { return nil }
                return min(99, Int($0 * 100))
            }
        }
    }

    let sharingEnabled: Bool
    let updatedAt: Date
    let rows: [Row]

    init(sharingEnabled: Bool, rows: [Row], updatedAt: Date = Date()) {
        self.sharingEnabled = sharingEnabled
        self.updatedAt = updatedAt
        self.rows = sharingEnabled ? Array(rows.prefix(Self.maximumRows)) : []
    }

    func data() -> Data? { try? JSONEncoder().encode(self) }

    static func read(_ data: Data?) -> Self? {
        guard let data, data.count < maximumBytes,
              let snapshot = try? JSONDecoder().decode(Self.self, from: data),
              snapshot.rows.count <= maximumRows,
              snapshot.sharingEnabled || snapshot.rows.isEmpty,
              snapshot.rows.allSatisfy({
                  !$0.title.isEmpty && $0.title.count <= 100 && ($0.episode?.count ?? 0) <= 20
                      && ($0.percent.map { (0...99).contains($0) } ?? true)
              }) else { return nil }
        return snapshot
    }

    func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= -300 && age < Self.maxAge
    }
}

