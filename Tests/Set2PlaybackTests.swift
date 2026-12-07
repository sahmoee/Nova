//
//  Set2PlaybackTests.swift
//  NovaTests
//
//  Per-title audio sync memory and per-device profile selection.
//

import XCTest
@testable import Nova

@MainActor
final class Set2PlaybackTests: XCTestCase {
    private func item(_ path: String) -> MediaItem {
        MediaItem(title: path, sourceType: .directURL, playbackURL: URL(string: "https://example.com/\(path).mkv")!)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "player.audioSync.v1")
        UserDefaults.standard.removeObject(forKey: ViewingProfileStore.deviceProfileKey)
        super.tearDown()
    }

    func testAudioSyncIsRememberedPerTitleAndClamped() {
        let movie = item("movie"), other = item("other")
        XCTAssertEqual(AudioSyncMemory.offset(for: movie), 0)
        AudioSyncMemory.set(0.35, for: movie)
        XCTAssertEqual(AudioSyncMemory.offset(for: movie), 0.35, accuracy: 0.0001)
        XCTAssertEqual(AudioSyncMemory.offset(for: other), 0)
        AudioSyncMemory.set(9, for: other)
        XCTAssertEqual(AudioSyncMemory.offset(for: other), AudioSyncMemory.range.upperBound)
        AudioSyncMemory.set(0, for: movie)
        XCTAssertEqual(AudioSyncMemory.offset(for: movie), 0)
    }

    func testDeviceProfileWinsOnlyWhileItStillExists() {
        let a = ViewingProfile(name: "A"), b = ViewingProfile(name: "B")
        XCTAssertEqual(ViewingProfileStore.deviceProfile(in: [a, b], fallback: b.id), b.id, "no device choice yet")
        UserDefaults.standard.set(a.id.uuidString, forKey: ViewingProfileStore.deviceProfileKey)
        XCTAssertEqual(ViewingProfileStore.deviceProfile(in: [a, b], fallback: b.id), a.id, "this device's choice wins")
        XCTAssertEqual(ViewingProfileStore.deviceProfile(in: [b], fallback: b.id), b.id, "deleted profile falls back")
        XCTAssertEqual(ViewingProfileStore.deviceProfile(in: [b], fallback: UUID()), b.id, "unknown fallback uses the first profile")
    }
}
