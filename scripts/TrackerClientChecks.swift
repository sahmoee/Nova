import Foundation

enum ContentType: String, Codable, Sendable { case movie, series, tv }
struct ContentID: Sendable {
    var imdb: String?
    var tmdb: Int?
    var trakt: Int?
    var type: ContentType
    var stableKey: String { imdb ?? String(tmdb ?? 0) }
}
struct CatalogItem: Sendable {
    var contentID: ContentID
    var title: String
    var year: Int?
    var id: String { contentID.stableKey }
}
struct EpisodeRef: Sendable { let season: Int; let number: Int }
enum ScrobbleAction: String, Sendable { case start, pause, stop }
enum ConnectionStatus { case notConfigured, expired, connected(name: String), error(String) }
enum TraktError: Error { case notAuthenticated, http(Int) }
enum ConfigKey { case novaTrackerToken }
final class AppConfig {
    static let shared = AppConfig()
    var novaTrackerBaseURL: String? = "https://tracker.test"
    func value(for key: ConfigKey) -> String? { "test-token" }
    func set(_ value: String?, for key: ConfigKey) { }
}
enum AppNetworking { static let shared = URLSession.shared }
@MainActor final class CloudSync {
    static let shared = CloudSync()
    func pull() { }
    func string(forKey: String) -> String? { "test-identity" }
    func setString(_ value: String?, forKey: String) { }
    func flush() { }
}

final class StubProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

@main struct TrackerClientChecks {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    static func main() async throws {
        let suite = "NovaTrackerChecks-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("test-identity", forKey: "novaTracker.linkedCloudIdentity.v1")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let provider = NovaTrackingProvider(session: URLSession(configuration: config), defaults: defaults)
        let movie = CatalogItem(contentID: ContentID(imdb: "tt123", tmdb: 42, trakt: nil, type: .movie), title: "Movie", year: 2000)
        let show = ContentID(imdb: nil, tmdb: 8, trakt: nil, type: .series)

        for value in ["true", "false", "1", "0"] {
            let decoded = try JSONDecoder().decode(NovaItemResponse.self, from: Data("{\"watched\":\(value)}".utf8))
            check(decoded.watched == (value == "true" || value == "1"), "watched decoding \(value)")
        }
        check((try? JSONDecoder().decode(NovaItemResponse.self, from: Data("{\"watched\":2}".utf8))) == nil, "invalid watched rejected")

        defaults.set(["tmdb:42": 9], forKey: "novaTracker.cache.rating")
        StubProtocol.handler = { request in
            check(request.url!.path == "/v1/sync/pull", "sync path")
            return (200, Data("{\"now\":10,\"ratings\":[{\"key\":\"tmdb:42\",\"rating\":0}]}".utf8))
        }
        await provider.sync()
        check((defaults.dictionary(forKey: "novaTracker.cache.rating") ?? [:])["tmdb:42"] == nil, "rating tombstone clears cache")

        StubProtocol.handler = { request in
            check(request.url!.path == "/v1/lists/list-1", "list path")
            switch request.httpMethod {
            case "GET": return (200, Data("{\"items\":[{\"tmdb\":42,\"imdb\":\"tt123\",\"title\":\"Movie\",\"year\":2000,\"media_type\":\"movie\"}]}".utf8))
            case "PATCH":
                let body = try JSONSerialization.jsonObject(with: bodyData(request)) as! [String: String]
                check(body["name"] == "Renamed", "rename payload")
                return (200, Data("{}".utf8))
            case "DELETE": return (404, Data("{}".utf8))
            default: fatalError("unexpected method")
            }
        }
        let rows = try await provider.customListItems("list-1")
        check(rows.count == 1 && rows[0].contentID.tmdb == 42 && rows[0].contentID.type == .movie, "list title identity")
        let renamed = await provider.renameCustomList("list-1", name: " Renamed ")
        check(renamed, "rename accepted")
        let deleted = await provider.deleteCustomList("list-1")
        check(!deleted, "delete error is reported")

        StubProtocol.handler = { _ in (200, Data("{\"items\":[]}".utf8)) }
        let empty = try await provider.customListItems("list-1")
        check(empty.isEmpty, "empty list is successful")
        StubProtocol.handler = { _ in (503, Data("{}".utf8)) }
        do {
            _ = try await provider.customListItems("list-1")
            fatalError("unavailable list must throw")
        } catch { }
        let failedRemoval = await provider.remove(movie, fromCustomList: "list-1")
        check(!failedRemoval, "failed removal is reported")

        StubProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            check(request.httpMethod == "DELETE" && request.url!.path == "/v1/lists/items", "remove path")
            check(query.contains { $0.name == "listId" && $0.value == "list & 1" }, "encoded list ID")
            check(query.contains { $0.name == "key" && $0.value == "tmdb:42" }, "backend item key")
            return (200, Data("{}".utf8))
        }
        let removed = await provider.remove(movie, fromCustomList: "list & 1")
        check(removed, "remove accepted")

        StubProtocol.handler = { request in
            let body = try JSONSerialization.jsonObject(with: bodyData(request)) as! [String: Any]
            check(request.url!.path == "/v1/scrobble/stop", "stop path")
            check(body["sessionId"] as? String == "session-1", "session identity")
            check(body["duration"] as? Double == 3600, "duration seconds")
            check(body["season"] as? Int == 2 && body["number"] as? Int == 3, "episode identity")
            return (200, Data("{}".utf8))
        }
        let sent = await provider.scrobble(action: .stop, contentID: show, episode: EpisodeRef(season: 2, number: 3), progress: 100, duration: 3600, sessionID: "session-1")
        check(sent, "scrobble accepted")
        print("Tracker client checks passed")
    }
}
