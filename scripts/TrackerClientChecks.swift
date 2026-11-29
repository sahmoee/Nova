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
    private var storedToken: String? = "test-token"
    func value(for key: ConfigKey) -> String? { storedToken }
    func set(_ value: String?, for key: ConfigKey) { storedToken = value }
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
    static var entered: DispatchSemaphore?
    static var release: DispatchSemaphore?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            if let entered = Self.entered, let release = Self.release {
                entered.signal()
                release.wait()
            }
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
    static func waitFor(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 5) == .success
    }
    static func noEarlyRequest(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + .milliseconds(150)) == .timedOut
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
        let trackerScope = NovaTrackerAccountScope.identifier(for: "test-token")
        let legacyScope = Data("test-token".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        check(trackerScope != legacyScope && trackerScope.hasPrefix("sha256-") && trackerScope.count == 71,
              "Tracker preferences use a one-way digest")
        let legacyCache = "novaTracker.cache.\(legacyScope)"
        let unrelated = "novaTracker.cache.unrelated.status"
        defaults.set(["legacy": "hold"], forKey: "\(legacyCache).status")
        defaults.set(["unrelated": "watching"], forKey: unrelated)
        let legacyOutbox = Data("[{\"kind\":\"status\",\"key\":\"tmdb:movie:42\",\"mediaType\":\"movie\",\"status\":\"hold\"}]".utf8)
        defaults.set(legacyOutbox, forKey: "\(legacyCache).outbox")
        NovaTrackerAccountScope.migrateCache(for: "test-token", defaults: defaults)
        let migratedPrefix = "novaTracker.cache.\(trackerScope)"
        check(defaults.data(forKey: "\(migratedPrefix).outbox") == legacyOutbox,
              "pending intents survive account key migration byte-for-byte")
        check(defaults.dictionary(forKey: "\(migratedPrefix).status")?["legacy"] as? String == "hold",
              "cached status survives migration")
        check(defaults.object(forKey: "\(legacyCache).status") == nil &&
              defaults.object(forKey: "\(legacyCache).outbox") == nil &&
              defaults.dictionary(forKey: unrelated)?["unrelated"] as? String == "watching",
              "removes only the legacy keys of the active Tracker account")
        defaults.removeObject(forKey: "\(migratedPrefix).outbox")
        defaults.removeObject(forKey: "\(migratedPrefix).status")
        let noteProfile = UUID()
        let noteID = ContentID(imdb: nil, tmdb: 123, trakt: nil, type: .series)
        let noteKey = "nova.tracker.privateAnnotations.v1"
        let oldIdentity = LocalTrackerAnnotation.identity(accountScope: legacyScope, profileID: noteProfile, contentID: noteID)
        let savedNote = LocalTrackerAnnotation(reason: "Keep this", date: Date(timeIntervalSince1970: 1))
        defaults.set(try JSONEncoder().encode([oldIdentity: savedNote]), forKey: noteKey)
        LocalTrackerAnnotation.migrateLegacyScope(for: "test-token", defaults: defaults)
        let newIdentity = LocalTrackerAnnotation.identity(token: "test-token", profileID: noteProfile, contentID: noteID)
        let migratedNotes = try JSONDecoder().decode([String: LocalTrackerAnnotation].self,
                                                       from: defaults.data(forKey: noteKey)!)
        check(migratedNotes[newIdentity]?.reason == savedNote.reason && migratedNotes[oldIdentity] == nil,
              "private notes survive removal of reversible account prefixes")
        let trackerCache = "novaTracker.cache.\(trackerScope)"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let provider = NovaTrackingProvider(session: URLSession(configuration: config), defaults: defaults)
        defaults.set("other-identity", forKey: "novaTracker.linkedCloudIdentity.v1")
        let crossAccountPlayback = await provider.continueWatching()
        check(crossAccountPlayback.isEmpty, "Tracker must not request playback under a different Apple Account")
        defaults.set("test-identity", forKey: "novaTracker.linkedCloudIdentity.v1")
        let movie = CatalogItem(contentID: ContentID(imdb: "tt123", tmdb: 42, trakt: nil, type: .movie), title: "Movie", year: 2000)
        let show = ContentID(imdb: nil, tmdb: 8, trakt: nil, type: .series)

        for value in ["true", "false", "1", "0"] {
            let decoded = try JSONDecoder().decode(NovaItemResponse.self, from: Data("{\"watched\":\(value)}".utf8))
            check(decoded.watched == (value == "true" || value == "1"), "watched decoding \(value)")
        }
        check((try? JSONDecoder().decode(NovaItemResponse.self, from: Data("{\"watched\":2}".utf8))) == nil, "invalid watched rejected")
        check(NovaTrackerBackupPreview.summary(Data("{\"version\":2,\"items\":[],\"states\":[],\"ratings\":[]}".utf8)) != nil,
              "v2 preview accepts optional later sections absent")
        check(NovaTrackerBackupPreview.summary(Data("{\"version\":3,\"format\":\"nova-tracker-backup\",\"items\":[],\"states\":[],\"ratings\":[]}".utf8)) == nil,
              "v3 preview requires every section and counts")
        let v3 = "{\"version\":3,\"format\":\"nova-tracker-backup\",\"counts\":{\"items\":0,\"states\":0,\"ratings\":0,\"playback\":0,\"history\":0,\"lists\":0,\"listItems\":0,\"recommendationFeedback\":0},\"items\":[],\"states\":[],\"ratings\":[],\"playback\":[],\"history\":[],\"lists\":[],\"listItems\":[],\"recommendationFeedback\":[]}"
        check(NovaTrackerBackupPreview.summary(Data(v3.utf8)) != nil, "valid v3 preview accepted")
        check(NovaTrackerBackupPreview.summary(Data(v3.replacingOccurrences(of: "\"items\":0", with: "\"items\":1").utf8)) == nil,
              "v3 preview rejects mismatched counts before upload")
        check(NovaTrackerBackupPreview.summary(Data("{\"version\":2,\"items\":[],\"states\":[],\"ratings\":[],\"evil\":[]}".utf8)) == nil,
              "preview rejects unknown top-level data")
        let privatePrefix = UUID().uuidString
        let a1 = "\(privatePrefix)|accountA|profileA|tmdb:show:8"
        let a2 = "\(privatePrefix)|accountA|profileB|tmdb:show:8"
        let b1 = "\(privatePrefix)|accountB|profileA|tmdb:show:8"
        LocalTrackerAnnotation.save(.init(reason: "A1", date: Date(timeIntervalSince1970: 1)), for: a1)
        LocalTrackerAnnotation.save(.init(reason: "A2", date: Date(timeIntervalSince1970: 2)), for: a2)
        LocalTrackerAnnotation.save(.init(reason: "B1", date: Date(timeIntervalSince1970: 3)), for: b1)
        check(LocalTrackerAnnotation.load(a1)?.reason == "A1" &&
              LocalTrackerAnnotation.load(a2)?.reason == "A2" &&
              LocalTrackerAnnotation.load(b1)?.reason == "B1", "private reasons stay in account and profile buckets")
        LocalTrackerAnnotation.remove(a2)
        check(LocalTrackerAnnotation.load(a2) == nil && LocalTrackerAnnotation.load(a1)?.reason == "A1" &&
              LocalTrackerAnnotation.load(b1)?.reason == "B1", "delete applies only to current private bucket")
        LocalTrackerAnnotation.remove(a1)
        LocalTrackerAnnotation.remove(b1)
        let profile = UUID()
        let sameIMDbMovie = ContentID(imdb: "ttshared", tmdb: nil, trakt: nil, type: .movie)
        let sameIMDbShow = ContentID(imdb: "ttshared", tmdb: nil, trakt: nil, type: .series)
        let movieNoteKey = LocalTrackerAnnotation.identity(accountScope: privatePrefix, profileID: profile,
                                                            contentID: sameIMDbMovie)
        let showNoteKey = LocalTrackerAnnotation.identity(accountScope: privatePrefix, profileID: profile,
                                                           contentID: sameIMDbShow)
        check(movieNoteKey != showNoteKey, "local annotation identity includes movie or series type even for one IMDb ID")
        LocalTrackerAnnotation.save(.init(reason: "movie private", date: Date(timeIntervalSince1970: 10)), for: movieNoteKey)
        LocalTrackerAnnotation.save(.init(reason: "show private", date: Date(timeIntervalSince1970: 20)), for: showNoteKey)
        check(LocalTrackerAnnotation.load(movieNoteKey)?.reason == "movie private" &&
              LocalTrackerAnnotation.load(showNoteKey)?.reason == "show private",
              "movie and series reasons and dates are separate in the actual annotation store")
        LocalTrackerAnnotation.remove(movieNoteKey)
        check(LocalTrackerAnnotation.load(showNoteKey)?.reason == "show private",
              "deleting movie note leaves same-IMDb series note available for export")
        LocalTrackerAnnotation.remove(showNoteKey)

        defaults.set(["tmdb:movie:42": 9], forKey: "\(trackerCache).rating")
        StubProtocol.handler = { request in
            check(request.url!.path == "/v1/sync/pull", "sync path")
            return (200, Data("{\"version\":2,\"now\":10,\"snapshot\":10,\"complete\":true,\"ratings\":[{\"key\":\"tmdb:42\",\"media_type\":\"movie\",\"rating\":0}]}".utf8))
        }
        await provider.sync()
        check((defaults.dictionary(forKey: "\(trackerCache).rating") ?? [:])["tmdb:movie:42"] == nil, "rating tombstone clears cache")

        StubProtocol.handler = { _ in
            (200, Data("{\"version\":2,\"now\":20,\"snapshot\":20,\"complete\":true,\"statuses\":[{\"key\":\"tmdb:42\",\"media_type\":\"movie\",\"status\":\"completed\"},{\"key\":\"tmdb:show:42\",\"media_type\":\"show\",\"status\":\"watching\"}]}".utf8))
        }
        await provider.sync()
        StubProtocol.handler = { _ in (503, Data("{}".utf8)) }
        let cachedMovie = await provider.itemState(movie.contentID)
        let cachedShow = await provider.itemState(ContentID(tmdb: 42, type: .series))
        check(cachedMovie?.status == "completed" && cachedShow?.status == "watching", "typed movie and show cache entries stay separate")

        // An offline clear is persisted before the optimistic local cache change;
        // a later success is permitted to acknowledge only that same intent.
        StubProtocol.handler = { _ in (503, Data("{}".utf8)) }
        let queuedClear = await provider.rate(0, contentID: movie.contentID)
        check(!queuedClear, "offline rating reports failure")
        check(defaults.data(forKey: "\(trackerCache).outbox") != nil, "offline clear is durable")

        StubProtocol.handler = { request in
            check(request.url!.path == "/v1/lists/list-1", "list path")
            switch request.httpMethod {
            case "GET": return (200, Data("{\"items\":[{\"tmdb\":42,\"imdb\":\"tt123\",\"title\":\"Movie\",\"year\":2000,\"media_type\":\"movie\"}]}".utf8))
            case "PATCH":
                guard let body = try JSONSerialization.jsonObject(with: bodyData(request)) as? [String: String] else {
                    preconditionFailure("rename payload must be a string dictionary")
                }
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
            check(query.contains { $0.name == "key" && $0.value == "tmdb:movie:42" }, "typed backend item key")
            return (200, Data("{}".utf8))
        }
        let removed = await provider.remove(movie, fromCustomList: "list & 1")
        check(removed, "remove accepted")

        StubProtocol.handler = { request in
            guard let body = try JSONSerialization.jsonObject(with: bodyData(request)) as? [String: Any] else {
                preconditionFailure("scrobble payload must be an object")
            }
            check(request.url!.path == "/v1/scrobble/stop", "stop path")
            check(body["sessionId"] as? String == "session-1", "session identity")
            check(body["duration"] as? Double == 3600, "duration seconds")
            check(body["season"] as? Int == 2 && body["number"] as? Int == 3, "episode identity")
            return (200, Data("{}".utf8))
        }
        let sent = await provider.scrobble(action: .stop, contentID: show, episode: EpisodeRef(season: 2, number: 3), progress: 100, duration: 3600, sessionID: "session-1")
        check(sent, "scrobble accepted")

        // Exercise the actual actor across an account transition while a pull is
        // suspended inside URLSession. Its old rows and cursor must stay old.
        defaults.removeObject(forKey: "\(trackerCache).outbox")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        StubProtocol.entered = entered
        StubProtocol.release = release
        StubProtocol.handler = { request in
            check(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token", "pull captured old token")
            return (200, Data("{\"now\":50,\"snapshot\":50,\"complete\":true,\"statuses\":[{\"key\":\"tmdb:movie:42\",\"media_type\":\"movie\",\"status\":\"dropped\"}]}".utf8))
        }
        let latePull = Task { await provider.sync() }
        let reachedTransport = await Task.detached {
            waitFor(entered)
        }.value
        check(reachedTransport, "pull reached transport")
        await provider.signOut()
        AppConfig.shared.set("second-token", for: .novaTrackerToken)
        let secondScope = Data("second-token".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let secondCache = "novaTracker.cache.\(secondScope)"
        defaults.set(["tmdb:movie:42": "watching"], forKey: "\(secondCache).status")
        release.signal()
        await latePull.value
        StubProtocol.entered = nil
        StubProtocol.release = nil
        check((defaults.dictionary(forKey: "\(secondCache).status") as? [String: String])?["tmdb:movie:42"] == "watching",
              "late pull cannot replace new account status")
        check(defaults.object(forKey: "\(secondCache).lastSync") == nil, "late pull cannot advance new cursor")

        AppConfig.shared.set("test-token", for: .novaTrackerToken)
        let writeEntered = DispatchSemaphore(value: 0)
        let writeRelease = DispatchSemaphore(value: 0)
        StubProtocol.entered = writeEntered
        StubProtocol.release = writeRelease
        StubProtocol.handler = { request in
            check(request.url!.path == "/v1/rating", "queued write reached rating route")
            check(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token", "write captured old token")
            return (200, Data("{}".utf8))
        }
        let lateWrite = Task { await provider.rate(7, contentID: movie.contentID) }
        let writeReached = await Task.detached {
            waitFor(writeEntered)
        }.value
        check(writeReached, "write reached transport")
        await provider.signOut()
        AppConfig.shared.set("second-token", for: .novaTrackerToken)
        defaults.set(Data("new account pending".utf8), forKey: "\(secondCache).outbox")
        writeRelease.signal()
        let writeResult = await lateWrite.value
        check(!writeResult, "late acknowledgment cannot claim new account")
        check(defaults.data(forKey: "\(trackerCache).outbox") != nil, "old account pending intent survives transition")
        check(defaults.data(forKey: "\(secondCache).outbox") == Data("new account pending".utf8),
              "new account pending outbox untouched")
        StubProtocol.entered = nil
        StubProtocol.release = nil

        // A → B → A must preserve the last edit even when the first A is in
        // flight. The actor must never send B beside that first request.
        AppConfig.shared.set("test-token", for: .novaTrackerToken)
        defaults.removeObject(forKey: "\(trackerCache).outbox")
        let abaEntered = DispatchSemaphore(value: 0)
        let abaRelease = DispatchSemaphore(value: 0)
        StubProtocol.entered = abaEntered
        StubProtocol.release = abaRelease
        var serverStatuses: [String] = []
        StubProtocol.handler = { request in
            check(request.url!.path == "/v1/status", "ABA uses actual status route")
            guard let body = try JSONSerialization.jsonObject(with: bodyData(request)) as? [String: Any],
                  let status = body["status"] as? String else {
                preconditionFailure("status payload must carry a string")
            }
            serverStatuses.append(status)
            return (200, Data("{}".utf8))
        }
        let firstA = Task { await provider.setStatus("watching", for: movie) }
        let firstReached = await Task.detached { waitFor(abaEntered) }.value
        check(firstReached, "first A reached transport")
        let firstData = defaults.data(forKey: "\(trackerCache).outbox")!
        let firstRows = try JSONSerialization.jsonObject(with: firstData) as? [[String: Any]]
        let firstRevision = firstRows?.first?["revision"] as? String
        check(firstRevision != nil, "new edit has persistent revision")
        let editB = await provider.setStatus("hold", for: movie)
        let newestA = await provider.setStatus("watching", for: movie)
        check(!editB && !newestA, "superseded edits remain queued while first send owns identity")
        let latestData = defaults.data(forKey: "\(trackerCache).outbox")!
        let latestRows = try JSONSerialization.jsonObject(with: latestData) as? [[String: Any]]
        let latestRevision = latestRows?.first?["revision"] as? String
        check(latestRevision != nil && latestRevision != firstRevision,
              "same-value new A has a distinct persisted revision")
        let noEarly = await Task.detached { noEarlyRequest(abaEntered) }.value
        check(noEarly, "B and newest A cannot send concurrently with first A")
        abaRelease.signal()
        let nextReached = await Task.detached { waitFor(abaEntered) }.value
        check(nextReached, "newest A follows first acknowledgment")
        let stillPending = defaults.data(forKey: "\(trackerCache).outbox")!
        let pendingRows = try JSONSerialization.jsonObject(with: stillPending) as? [[String: Any]]
        check(pendingRows?.first?["revision"] as? String == latestRevision,
              "first A acknowledgment cannot remove newest same-value A")
        abaRelease.signal()
        let firstAccepted = await firstA.value
        check(firstAccepted, "first send succeeded")
        check(serverStatuses == ["watching", "watching"], "latest A is final server value; B was coalesced")
        let remaining = defaults.data(forKey: "\(trackerCache).outbox").flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]]
        }
        check(remaining?.isEmpty == true, "newest A is acknowledged only after its own response")
        StubProtocol.entered = nil
        StubProtocol.release = nil
        let legacyIntent = Data("[{\"kind\":\"status\",\"key\":\"tmdb:movie:42\",\"mediaType\":\"movie\",\"status\":\"hold\"}]".utf8)
        defaults.set(legacyIntent, forKey: "\(trackerCache).outbox")
        let firstLegacyRead = await provider.syncHealth()
        let secondLegacyRead = await provider.syncHealth()
        check(firstLegacyRead.pending == 1 && secondLegacyRead.pending == 1 &&
              defaults.data(forKey: "\(trackerCache).outbox") == legacyIntent,
              "legacy queued intent decodes repeatedly without inventing a new revision")
        defaults.removeObject(forKey: "\(trackerCache).outbox")
        await provider.signOut()
        let registrationEntered = DispatchSemaphore(value: 0)
        let registrationRelease = DispatchSemaphore(value: 0)
        let registrationLock = NSLock()
        var registrationCount = 0
        StubProtocol.handler = { request in
            switch request.url!.path {
            case "/v1/account":
                registrationLock.lock()
                registrationCount += 1
                let first = registrationCount == 1
                registrationLock.unlock()
                if first {
                    registrationEntered.signal()
                    check(waitFor(registrationRelease), "held registration released")
                }
                return (201, Data("{\"accountId\":\"id\",\"token\":\"fresh-token\"}".utf8))
            case "/v1/history":
                check(request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token",
                      "all first-use readers use the one registered token")
                return (200, Data("{\"items\":[]}".utf8))
            default:
                preconditionFailure("unexpected first-use request")
            }
        }
        let initialRead = Task { await provider.watchHistory() }
        let registrationStarted = await Task.detached { waitFor(registrationEntered) }.value
        check(registrationStarted, "first-use registration reached transport")
        let concurrentReads = (0..<5).map { _ in Task { await provider.watchHistory() } }
        try await Task.sleep(for: .milliseconds(250))
        registrationRelease.signal()
        _ = await initialRead.value
        for read in concurrentReads { _ = await read.value }
        check(registrationCount == 1, "concurrent first-use readers must send one account registration")
        print("Tracker client checks passed")
    }
}
