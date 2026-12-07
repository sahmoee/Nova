//
//  SystemNowPlaying.swift
//  Nova
//
//  Publishes the playing title for the VLC player on every platform (media keys,
//  Control Center / Lock Screen Now Playing, AirPods controls) and routes remote commands — play, pause, toggle,
//  skip ±15 s and scrubbing — to it. The AVPlayer path already gets this from
//  AVPlayerViewController (updatesNowPlayingInfoCenter), so it is not used there.
//

import Foundation
import MediaPlayer

/// Players that can be driven by system remote commands.
@MainActor
protocol RemoteControllablePlayer: AnyObject {
    var remoteIsPlaying: Bool { get }
    var remoteCurrentTime: TimeInterval { get }
    var remoteDuration: TimeInterval { get }
    func remotePlay()
    func remotePause()
    func remoteSeek(to seconds: TimeInterval)
}

@MainActor
enum SystemNowPlaying {
    private static var commandsInstalled = false
    static let skipInterval: Double = 15

    /// Updates the system Now Playing card for `item`.
    static func update(item: MediaItem, player: RemoteControllablePlayer) {
        installCommandsIfNeeded()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.remoteCurrentTime.isFinite ? player.remoteCurrentTime : 0,
            MPNowPlayingInfoPropertyPlaybackRate: player.remoteIsPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]
        if player.remoteDuration.isFinite, player.remoteDuration > 0 { info[MPMediaItemPropertyPlaybackDuration] = player.remoteDuration }
        if let year = item.metadata.year { info[MPMediaItemPropertyAlbumTitle] = String(year) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = player.remoteIsPlaying ? .playing : .paused
        #endif
    }

    static func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    private static var active: RemoteControllablePlayer? { PlaybackCoordinator.shared.activeRemote }

    private static func installCommandsIfNeeded() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { _ in run { $0.remotePlay() } }
        center.pauseCommand.addTarget { _ in run { $0.remotePause() } }
        center.togglePlayPauseCommand.addTarget { _ in run { $0.remoteIsPlaying ? $0.remotePause() : $0.remotePlay() } }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.skipForwardCommand.addTarget { _ in run { $0.remoteSeek(to: $0.remoteCurrentTime + skipInterval) } }
        center.skipBackwardCommand.addTarget { _ in run { $0.remoteSeek(to: max(0, $0.remoteCurrentTime - skipInterval)) } }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return run { $0.remoteSeek(to: event.positionTime) }
        }
    }

    /// Remote command handlers arrive on the main thread.
    private static func run(_ action: @MainActor (RemoteControllablePlayer) -> Void) -> MPRemoteCommandHandlerStatus {
        MainActor.assumeIsolated {
            guard let player = active else { return .noActionableNowPlayingItem }
            action(player)
            return .success
        }
    }
}

extension PlaybackCoordinator {
    /// The active player when it supports remote control.
    var activeRemote: RemoteControllablePlayer? { activePlayer as? RemoteControllablePlayer }
}

extension VLCPlayerModel: RemoteControllablePlayer {
    var remoteIsPlaying: Bool { isPlaying }
    var remoteCurrentTime: TimeInterval { currentTime }
    var remoteDuration: TimeInterval { duration }
    func remotePlay() { if !isPlaying { togglePlayPause() } }
    func remotePause() { if isPlaying { togglePlayPause() } }
    func remoteSeek(to seconds: TimeInterval) { seek(to: seconds) }
}

// MARK: - Per-title audio sync

/// Remembers an audio delay per title (bounded), for files whose sound drifts from the picture.
enum AudioSyncMemory {
    private static let key = "player.audioSync.v1"
    static let maximumEntries = 300
    static let range: ClosedRange<Double> = -2...2

    static func offset(for item: MediaItem) -> Double {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Double])?[item.contentKey] ?? 0
    }

    static func set(_ seconds: Double, for item: MediaItem) {
        var store = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        let clamped = min(range.upperBound, max(range.lowerBound, seconds))
        store[item.contentKey] = abs(clamped) < 0.01 ? nil : clamped
        if store.count > maximumEntries { store.keys.sorted().prefix(store.count - maximumEntries).forEach { store[$0] = nil } }
        UserDefaults.standard.set(store, forKey: key)
    }
}

#if os(macOS)
import SwiftUI

/// Playback menu in the Mac menu bar, driving whichever player is active.
struct NovaPlaybackCommands: Commands {
    var body: some Commands {
        CommandMenu("Playback") {
            Button("Play/Pause") { withActive { $0.remoteIsPlaying ? $0.remotePause() : $0.remotePlay() } }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("Back \(Int(SystemNowPlaying.skipInterval)) Seconds") { withActive { $0.remoteSeek(to: max(0, $0.remoteCurrentTime - SystemNowPlaying.skipInterval)) } }
                .keyboardShortcut(.leftArrow, modifiers: [.command])
            Button("Forward \(Int(SystemNowPlaying.skipInterval)) Seconds") { withActive { $0.remoteSeek(to: $0.remoteCurrentTime + SystemNowPlaying.skipInterval) } }
                .keyboardShortcut(.rightArrow, modifiers: [.command])
            Divider()
            Button("Stop") { PlaybackCoordinator.shared.stopAll() }
                .keyboardShortcut(".", modifiers: [.command])
        }
    }

    private func withActive(_ action: @MainActor (RemoteControllablePlayer) -> Void) {
        MainActor.assumeIsolated {
            if let player = PlaybackCoordinator.shared.activeRemote { action(player) }
        }
    }
}
#endif
