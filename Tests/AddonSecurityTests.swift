import XCTest
@testable import Nova

final class AddonSecurityTests: XCTestCase {
    func testConfiguredManifestURLIsRedactedForPersistence() throws {
        let original = try XCTUnwrap(URL(string: "https://example.aiostreams.app/private-token/manifest.json"))
        let addon = InstalledAddon(manifestURL: original, name: "Configured")

        XCTAssertTrue(addon.manifestURLContainsSensitiveConfiguration)
        XCTAssertEqual(addon.redactedManifestURL.absoluteString,
                       "https://example.aiostreams.app/manifest.json")
        XCTAssertFalse(addon.redactedManifestURL.absoluteString.contains("private-token"))
    }

    func testSensitiveQueryItemsAndUserInfoAreRemoved() throws {
        let original = try XCTUnwrap(URL(string: "https://user:pass@example.com/manifest.json?token=secret&region=us"))
        let addon = InstalledAddon(manifestURL: original, name: "Query Configured")
        let redacted = try XCTUnwrap(URLComponents(url: addon.redactedManifestURL,
                                                  resolvingAgainstBaseURL: false))

        XCTAssertNil(redacted.user)
        XCTAssertNil(redacted.password)
        XCTAssertNil(redacted.queryItems)
    }

    func testBackupRedactsUnknownConfigurationAndPreservesIdentityOrderAndEnablement() throws {
        let configured = InstalledAddon(manifestURL: try XCTUnwrap(URL(string:
            "https://provider.example/private-profile/manifest.json?profile=credential#another-secret")),
            name: "Configured", isEnabled: false)
        let publicAddon = InstalledAddon(manifestURL: try XCTUnwrap(URL(string:
            "https://public.example/manifest.json")), name: "Public")
        let safe = try XCTUnwrap(AddonInventoryRestorePolicy.sanitizedData(
            JSONEncoder().encode([configured, publicAddon])))
        let restored = try JSONDecoder().decode([InstalledAddon].self, from: safe)
        XCTAssertEqual(restored.map(\.id), [configured.id, publicAddon.id])
        XCTAssertEqual(restored.map(\.isEnabled), [false, true])
        XCTAssertEqual(restored[0].manifestURL.absoluteString, "https://provider.example/manifest.json")
        XCTAssertTrue(restored[0].requiresProtectedTransport)
        XCTAssertEqual(restored[1], publicAddon)
    }

    func testLateCloudRestoreHonorsDeletionAndRejectsAmbiguousEmpty() {
        let addon = InstalledAddon(manifestURL: URL(string: "https://public.example/manifest.json")!, name: "Public")
        XCTAssertTrue(AddonInventoryRestorePolicy.acceptsCloud(addons: [addon],
            explicitlyEmpty: false, revision: 20, localRevision: 0, forcingPull: false))
        XCTAssertFalse(AddonInventoryRestorePolicy.acceptsCloud(addons: [addon],
            explicitlyEmpty: false, revision: 20, localRevision: 30, forcingPull: false))
        XCTAssertFalse(AddonInventoryRestorePolicy.acceptsCloud(addons: [],
            explicitlyEmpty: false, revision: 40, localRevision: 30, forcingPull: false))
        XCTAssertTrue(AddonInventoryRestorePolicy.acceptsCloud(addons: [],
            explicitlyEmpty: true, revision: 40, localRevision: 30, forcingPull: false))
    }
}
