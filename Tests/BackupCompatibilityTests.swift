import XCTest
@testable import Nova

final class BackupCompatibilityTests: XCTestCase {
    func testProductionCloudKeyRemainsStable() {
        XCTAssertEqual(BackupCompatibility.currentCloudKey, "backup.snapshot.v1")
        XCTAssertNotEqual(BackupCompatibility.writerCloudKey, BackupCompatibility.currentCloudKey)
    }

    func testSupportedFileExtensionsAreNovaOnly() {
        XCTAssertEqual(BackupCompatibility.supportedFileExtensions, ["nova", "json"])
    }

    func testNovaFileRemainsNovaAndUnchanged() throws {
        let data = try JSONEncoder().encode(BackupSnapshot())
        let decoded = try BackupCompatibility.decode(data, fileName: "Nova-current.nova")

        XCTAssertEqual(decoded.origin, .nova)
        XCTAssertFalse(decoded.wasNormalized)
    }

    func testUnmarkedV1SnapshotDecodesAsImported() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "createdAt": 0,
            "deviceName": "Living Room"
        ])

        let decoded = try BackupCompatibility.decode(data, fileName: "snapshot.json")

        XCTAssertEqual(decoded.origin, .imported)
        XCTAssertTrue(decoded.snapshot.settings.isEmpty)
        XCTAssertTrue(decoded.snapshot.secrets.isEmpty)
        XCTAssertNil(decoded.snapshot.addonsJSON)
    }

    func testDecodePreservesModernSnapshotContents() throws {
        var snap = BackupSnapshot()
        snap.version = 2
        snap.settings = ["player.returnURL": .string("nova://movie/imdb:tt0111161")]

        let decoded = try BackupCompatibility.decode(
            try JSONEncoder().encode(snap),
            fileName: "Nova-2026-08-08.nova"
        )

        XCTAssertEqual(decoded.origin, .nova)
        guard case .string(let route) = decoded.snapshot.settings["player.returnURL"] else {
            return XCTFail("Expected restored URL")
        }
        XCTAssertEqual(route, "nova://movie/imdb:tt0111161")
    }

    func testOnlyNovaSchemeIsRoutable() throws {
        XCTAssertEqual(
            DeepLink.parse(try XCTUnwrap(URL(string: "nova://library"))),
            .tab(.library)
        )
        XCTAssertNil(DeepLink.parse(try XCTUnwrap(URL(string: "astra://library"))))
        XCTAssertNil(DeepLink.parse(try XCTUnwrap(URL(string: "frametv://settings/sources"))))
    }
    func testLegacyAISetupBecomesHintWithoutTransferringSessionOrEndpoint() throws {
        var original = BackupSnapshot()
        original.settings = [
            "ai.provider.v1": .string("worker"),
            "ai.workerURL": .string("https://private.example/nova"),
            "ai.chatgpt.welcomeShown.v1": .bool(true),
            "chatgpt.local.logout.tombstone.v1": .bool(false),
            "settings.safeMode": .bool(false),
            "player.returnURL": .string("nova://library")
        ]
        original.secrets = [
            "worker.token": "fake-worker-secret",
            "chatgpt.registration.local.v1": "fake-registration",
            "chatgpt.host.local.v1": "fake-host",
            "unknown.token": "fake-unknown",
            "trakt.accessToken": "synthetic-trakt"
        ]

        let decoded = try BackupCompatibility.decode(JSONEncoder().encode(original))
        XCTAssertEqual(decoded.snapshot.settings, [
            NovaPortableAISettings.preferenceKey: .string("worker"),
            "player.returnURL": .string("nova://library")
        ])
        XCTAssertEqual(decoded.snapshot.secrets, ["trakt.accessToken": "synthetic-trakt"])
        let bytes = try JSONEncoder().encode(decoded.snapshot)
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(text.contains("private.example"))
        XCTAssertFalse(text.contains("fake-"))
        XCTAssertEqual(try BackupCompatibility.decode(bytes).snapshot, decoded.snapshot)
    }

    func testNewHintCannotContainAnyCustomAddressOrActivationState() throws {
        let hint = NovaPortableAISettings.preferenceKey
        var snapshot = BackupSnapshot()
        snapshot.settings = [hint: .string("https://custom.example/nova"),
                             "ai.provider.v1": .string("chatGPT")]
        XCTAssertTrue(try BackupCompatibility.decode(JSONEncoder().encode(snapshot)).snapshot.settings.isEmpty)
        for choice in ["local", "worker", "chatGPT"] {
            snapshot.settings[hint] = .string(choice)
            XCTAssertEqual(try BackupCompatibility.decode(JSONEncoder().encode(snapshot)).snapshot.settings,
                           [hint: .string(choice)])
        }
    }

    func testLegacyEndpointWithoutProviderConvertsToWorkerSuggestionOnly() throws {
        var snapshot = BackupSnapshot()
        snapshot.settings["ai.workerURL"] = .string("https://custom.example/nova")
        XCTAssertEqual(try BackupCompatibility.decode(JSONEncoder().encode(snapshot)).snapshot.settings,
                       [NovaPortableAISettings.preferenceKey: .string("worker")])
        snapshot.settings["ai.workerURL"] = .string("https://user:password@custom.example/nova")
        XCTAssertTrue(try BackupCompatibility.decode(JSONEncoder().encode(snapshot)).snapshot.settings.isEmpty)
    }

}
