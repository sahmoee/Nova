//
//  PlayerModel.swift
//  Nova
//
//  The playback engine behind PlayerView. Responsibilities:
//    - Load and play an AVPlayerItem (direct URL or HLS).
//    - Resume from the saved position; checkpoint every 5s and on pause/exit.
//    - Discover add-on subtitles, normalize SRT/VTT, and render timed text.
//    - Surface skip-intro / skip-outro windows and perform the skips.
//    - Detect completion to drive auto-play-next.
//    - Scrobble start/pause/stop to Trakt when enabled.
//

import SwiftUI
import AVKit
import Vision
import Combine

@MainActor
final class PlayerModel: ObservableObject, StoppablePlayer {

    enum State: Equatable {
        case loading
        case ready
        case failed(String)
    }

    // Published UI state.
    @Published private(set) var state: State = .loading
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var activeSkip: SkipSegment?       // currently-offerable skip
    @Published private(set) var didFinish = false
    @Published private(set) var isBuffering = false            // mid-stream stall indicator
    @Published var showSubtitlePicker = false
    @Published private(set) var selectedSubtitleID: String?
    @Published private(set) var subtitleTracks: [SubtitleTrack]
    @Published private(set) var isLoadingSubtitles = false
    @Published private(set) var subtitleStatusMessage: String?
    @Published private(set) var activeSubtitleText: String?
    /// True while a dropped connection is being re-opened at the last position.
    @Published private(set) var isReconnecting = false
    @Published private(set) var sourceIsVerified = false
    @Published private(set) var providerNotice: PlaybackProviderNotice?
    private var inspectingSource = false
    private var noticeCheckCount = 0
    private var noticeLastSample = -10.0
    private var noticeCheckTask: Task<Void, Never>?
    private var noticeDeadlineTask: Task<Void, Never>?
    private var resumeAfterInspection: TimeInterval?
    private var confirmedCurrentSource = false
    private var endedDuringInspection = false

    let player = AVPlayer()
    private(set) var item: MediaItem
    /// When true, playback starts from the beginning even if a resume position exists
    /// (set by the resume-or-restart prompt).
    var forceRestart = false

    // Injected dependencies.
    private weak var progressStore: PlaybackProgressStore?
    private var settings: SettingsStore?
    private var trackers: TrackingHub?
    private var openSubtitles: OpenSubtitlesClient?
    private var catalog: CatalogService?

    // Internal.
    private var saveTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var timeControlObserver: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var lastScrobbleProgress: Double = -1
    private var hasScrobbledStart = false
    private var trackingSessionID = UUID().uuidString
    private var localSubtitleFiles: [String: URL] = [:]   // subtitle id -> local vtt file
    private var lastTimeControlStatus: AVPlayer.TimeControlStatus?
    private var didAttemptAutomaticSubtitles = false
    private var externalSubtitleCues: [SubtitleCue] = []
    // Transient-failure recovery: one automatic reopen per user-started session.
    private var didAttemptAutomaticRecovery = false
    private var recoveryPosition: TimeInterval?
    private var isStopped = false
    private var recoveryTask: Task<Void, Never>?
    // Stall watchdog and coalesced seeking.
    private var stallTask: Task<Void, Never>?
    private var seekInFlight = false
    private var pendingSeek: TimeInterval?
    private var resumeStillOutput: AVPlayerItemVideoOutput?
    private var resumeStillSetup: Task<Void, Never>?
    private var resumeStillProfile: UUID?
    private var resumeStillTransform = CGAffineTransform.identity
    private var lastResumeFrame: (time: TimeInterval, frame: ResumeStillFrame)?

    private struct SubtitleCue: Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let text: String
    }

    init(item: MediaItem) {
        self.item = item
        self.subtitleTracks = item.subtitles
    }

    func configure(progressStore: PlaybackProgressStore,
                   settings: SettingsStore,
                   trackers: TrackingHub,
                   openSubtitles: OpenSubtitlesClient,
                   catalog: CatalogService) {
        self.progressStore = progressStore
        self.settings = settings
        self.trackers = trackers
        self.openSubtitles = openSubtitles
        self.catalog = catalog
    }

    // MARK: - Lifecycle

    func start() {
        // Ensure any other player is stopped — only one plays at a time.
        PlaybackCoordinator.shared.activate(self)
        isStopped = false
        recoveryTask?.cancel(); recoveryTask = nil
        stallTask?.cancel(); stallTask = nil
        seekInFlight = false; pendingSeek = nil
        state = .loading
        inspectingSource = false
        providerNotice = nil
        noticeCheckCount = 0
        noticeLastSample = -10
        resumeAfterInspection = nil
        endedDuringInspection = false
        didFinish = false
        hasScrobbledStart = false
        currentTime = 0
        duration = 0
        activeSkip = nil
        isBuffering = false
        lastTimeControlStatus = nil
        // A reconnect keeps the viewer's subtitle choice; a fresh start resets it.
        if !isReconnecting {
            didAttemptAutomaticSubtitles = false
            externalSubtitleCues = []
            activeSubtitleText = nil
        }

        let asset = AVURLAsset(url: item.playbackURL)
        // Load only what first frame needs; everything else loads lazily.
        let playerItem = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: [.isPlayable, .duration])
        let buffering = AVStreamingPolicy.configuration(
            for: item.playbackURL,
            isLive: item.sourceType == .liveTV,
            constrained: NetworkConditionMonitor.shared.shouldSuggestBandwidthSaver
        )
        playerItem.preferredForwardBufferDuration = buffering.forwardBuffer
        playerItem.preferredPeakBitRate = buffering.peakBitRate
        playerItem.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        // Local files and the SMB bridge never stall for bandwidth, so start the
        // moment a frame is decodable instead of waiting to fill a network buffer.
        player.automaticallyWaitsToMinimizeStalling = !buffering.isLocal
        player.replaceCurrentItem(with: playerItem)
        prepareResumeStill(for: playerItem, asset: asset)

        statusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] pItem, _ in
            guard let self else { return }
            Task { @MainActor in
                guard !self.isStopped, self.player.currentItem === pItem else { return }
                switch pItem.status {
                case .readyToPlay: self.handleReady()
                case .failed:
                    if self.attemptTransientRecovery(after: pItem.error) { return }
                    let msg = pItem.error?.localizedDescription
                        ?? "The video couldn't be loaded. Check the source and your connection."
                    self.isReconnecting = false
                    self.state = .failed(msg)
                default: break
                }
            }
        }

        // Completion.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDidFinish() }
        }
    }

    private func handleReady() {
        state = .ready
        isReconnecting = false
        let dur = player.currentItem?.duration.seconds ?? 0
        duration = dur.isFinite ? dur : (item.duration ?? 0)

        let isLive = (item.sourceType == .liveTV)
        inspectingSource = !confirmedCurrentSource && PlaybackProviderNotice.shouldInspect(
            duration: dur, url: item.playbackURL, isAddon: item.sourceType == .addon
        )
        if inspectingSource {
            noticeDeadlineTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                self?.finishNoticeInspection()
            }
        } else {
            acceptPlaybackSource()
        }

        // Resume (never for live channels — there's no fixed timeline). If the user
        // chose Restart at the prompt, forceRestart skips the resume seek.
        let recovered = recoveryPosition
        recoveryPosition = nil
        let resumeTarget = recovered ?? ((!forceRestart && (settings?.resumePlaybackEnabled ?? true))
                                        ? progressStore?.resumePosition(for: item) : nil)
        if inspectingSource { resumeAfterInspection = resumeTarget }
        if !isLive, !inspectingSource, let resume = resumeTarget,
           duration <= 0 || resume < duration {
            currentTime = resume
            let target = CMTime(seconds: resume, preferredTimescale: 1_000)
            // Zero tolerance requests the exact saved timestamp instead of allowing
            // AVPlayer to jump backward to a nearby keyframe.
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                guard finished else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.currentTime = resume
                    self.player.play()
                    self.applyPlaybackSpeed()
                }
            }
        } else {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
            applyPlaybackSpeed()
        }

        installTimeObserver()
        if !isLive {
            startSaveLoop()
            if !inspectingSource { scrobble(.start) }
        }
        let initialProgress = duration > 0 ? currentTime / duration : 0
        NowPlayingStore.shared.begin(item, initialProgress: initialProgress)

        // Skip markers are enrichment, never a prerequisite for first frame.
        Task { [weak self] in
            guard let self, let catalog = self.catalog else { return }
            let segments = await catalog.skipSegments(for: self.item)
            self.item.skipSegments = segments
        }

        // Query enabled subtitle addons as playback starts, then download and select
        // the preferred language. The picker can repeat this on demand.
        if settings?.subtitlesEnabled == true, !isLive {
            if settings?.autoDownloadSubtitles == true {
                Task { await refreshSubtitlesFromProviders(autoSelectPreferred: true) }
            } else {
                Task { await autoEnablePreferredSubtitle() }
            }
        }
    }

    // MARK: - Time observation (drives skip windows + scrobble)

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        // The observer is delivered on .main, but the closure isn't statically
        // main-actor isolated, so hop explicitly to mutate main-actor state safely.
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let t = time.seconds
            guard t.isFinite else { return }
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                self.currentTime = t
                // Keep only the latest decoded frame in memory. Rendering can
                // already be paused at a checkpoint, so stop may have no fresh
                // frame of its own to copy. No encoding or disk work happens here.
                if self.player.rate != 0 {
                    self.sampleResumeStill(at: t)
                    self.inspectCurrentFrame(at: t)
                }
                guard !self.inspectingSource else { return }
                self.updateActiveSkip(at: t)
                self.updateExternalSubtitle(at: t)
                let frac = self.duration > 0 ? t / self.duration : 0
                NowPlayingStore.shared.update(progress: frac,
                                              isPlaying: self.player.timeControlStatus == .playing)
            }
        }

        // Track buffering vs playing for a mid-stream stall indicator.
        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                let status = player.timeControlStatus
                self.isBuffering = (status == .waitingToPlayAtSpecifiedRate)
                if self.isBuffering { self.armStallWatchdog() } else { self.stallTask?.cancel(); self.stallTask = nil }
                NowPlayingStore.shared.isPlaying = (status == .playing)
                // Native AVPlayer controls pause without calling PlayerModel.pause().
                // Save immediately on every transition away from playing so Resume is
                // the exact point where the viewer stopped, not the last 10-second tick.
                if self.lastTimeControlStatus == .playing && status == .paused {
                    self.checkpointProgress()
                    self.scrobble(.pause)
                }
                self.lastTimeControlStatus = status
            }
        }
    }

    private func updateActiveSkip(at t: TimeInterval) {
        guard let settings else { activeSkip = nil; return }

        // Find a segment containing the current time, respecting per-kind toggles.
        let seg = item.skipSegments.first { s in
            switch s.kind {
            case .intro, .recap: return settings.skipIntroEnabled && s.contains(t)
            case .outro:        return settings.skipOutroEnabled && s.contains(t)
            }
        }

        // Auto-skip intro if configured.
        if let seg, seg.kind == .intro, settings.autoSkipIntro {
            performSkip(seg)
            activeSkip = nil
            return
        }

        activeSkip = seg
    }

    /// Skips to the end of the given segment.
    func performSkip(_ segment: SkipSegment) {
        seek(to: segment.end + 0.1)
        activeSkip = nil
    }

    /// Exact seek that "chases" the newest target: while one seek is in flight,
    /// later requests replace the pending target instead of queueing behind it, so
    /// rapid chapter jumps and skips land quickly without a backlog of seeks.
    func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let upper = duration > 0 ? duration : seconds
        pendingSeek = max(0, min(seconds, upper))
        guard !seekInFlight else { return }
        performPendingSeek()
    }

    private func performPendingSeek() {
        guard let target = pendingSeek else { seekInFlight = false; return }
        pendingSeek = nil
        seekInFlight = true
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.seekInFlight = false
                if self.pendingSeek != nil { self.performPendingSeek() }
            }
        }
    }

    // MARK: - Stall watchdog and recovery

    /// A stall that outlives a normal rebuffer is nudged once by re-seeking to the
    /// current time, which drops a wedged network read and re-requests the range.
    private func armStallWatchdog() {
        guard stallTask == nil else { return }
        stallTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, !self.isStopped,
                  self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
            self.stallTask = nil
            let now = self.player.currentTime()
            guard now.seconds.isFinite else { return }
            self.player.seek(to: now, toleranceBefore: .zero, toleranceAfter: .positiveInfinity,
                             completionHandler: { _ in })
        }
    }

    /// Reopens the stream once at the last position after a dropped connection,
    /// before showing the failure screen. Codec and URL errors are not retried.
    private func attemptTransientRecovery(after error: Error?) -> Bool {
        guard !didAttemptAutomaticRecovery, !isStopped,
              let nsError = error as NSError?, AVStreamingPolicy.isTransient(nsError) else { return false }
        didAttemptAutomaticRecovery = true
        let resumeAt = currentTime
        recoveryPosition = (item.sourceType != .liveTV && resumeAt.isFinite && resumeAt > 1) ? resumeAt : nil
        isReconnecting = true
        teardownObservers()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled, !self.isStopped else { return }
            self.start()
        }
        return true
    }

    func skipActiveSegment() {
        if let activeSkip { performSkip(activeSkip) }
    }

    // MARK: - Progress saving + scrobble

    private func startSaveLoop() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                self.checkpointProgress(periodic: true)
                self.scrobbleProgressIfNeeded()
            }
        }
    }

    /// Persists an immediate playback checkpoint. Safe to call from pause, scene
    /// transitions, minimize, stop, and the periodic save loop.
    func checkpointProgress(periodic: Bool = false) {
        guard !isStopped, !inspectingSource, providerNotice == nil, state == .ready, item.sourceType != .liveTV else { return }
        let liveCurrent = player.currentTime().seconds
        let current = liveCurrent.isFinite ? liveCurrent : currentTime
        let itemDuration = player.currentItem?.duration.seconds
        let validDuration = (itemDuration?.isFinite == true && (itemDuration ?? 0) > 0)
            ? itemDuration : (duration > 0 ? duration : item.duration)
        guard current.isFinite, current > 0 else { return }
        currentTime = current
        progressStore?.save(position: current, duration: validDuration, for: item, periodic: periodic) { [weak self] saved in
            self?.captureResumeStill(for: saved)
        }
        if let validDuration, validDuration > 0 {
            NowPlayingStore.shared.update(progress: current / validDuration,
                                          isPlaying: player.timeControlStatus == .playing)
        }
    }

    private func prepareResumeStill(for playerItem: AVPlayerItem, asset: AVURLAsset) {
        resumeStillSetup?.cancel()
        lastResumeFrame = nil
        resumeStillOutput = nil
        resumeStillTransform = .identity
        guard item.sourceType != .liveTV else { return }
        let profile = ViewingProfileStore.shared.activeProfileID
        if resumeStillProfile == nil { resumeStillProfile = profile }
        guard resumeStillProfile == profile else { return }
        resumeStillSetup = Task { [weak self] in
            // No parallel download or seek: use only frames already decoded by
            // this player. Unavailable and protected media keep normal artwork.
            guard (try? await asset.load(.hasProtectedContent)) == false,
                  let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let transform = try? await track.load(.preferredTransform),
                  let self, !Task.isCancelled, self.player.currentItem === playerItem else { return }
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            playerItem.add(output)
            self.resumeStillTransform = transform
            self.resumeStillOutput = output
        }
    }

    private func sampleResumeStill(at position: TimeInterval) {
        guard let output = resumeStillOutput, !seekInFlight, pendingSeek == nil,
              resumeStillProfile == ViewingProfileStore.shared.activeProfileID,
              position.isFinite, position >= 0 else { return }
        let requested = CMTime(seconds: position, preferredTimescale: 1_000)
        var displayed = CMTime.invalid
        if output.hasNewPixelBuffer(forItemTime: requested),
           let pixels = output.copyPixelBuffer(forItemTime: requested, itemTimeForDisplay: &displayed),
           displayed.seconds.isFinite, abs(position - displayed.seconds) <= 0.75 {
            lastResumeFrame = (displayed.seconds, ResumeStillFrame(pixels: pixels, transform: resumeStillTransform))
        }
    }

    private func inspectCurrentFrame(at time: TimeInterval) {
        guard inspectingSource, state == .ready, noticeCheckTask == nil else { return }
        if time >= 7 || noticeCheckCount >= 3 {
            finishNoticeInspection()
            return
        }
        guard time >= 0.45, time >= noticeLastSample + 1.5,
              let current = player.currentItem, let sample = lastResumeFrame,
              abs(sample.time - time) <= 0.75 else { return }
        noticeLastSample = time
        noticeCheckCount += 1
        let frame = sample.frame
        noticeCheckTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Self.recognizeProviderNotice(frame) }.value
            guard let self, !Task.isCancelled, !self.isStopped,
                  self.inspectingSource, self.player.currentItem === current else { return }
            self.noticeCheckTask = nil
            if let result {
                self.rejectProviderNotice(result)
            } else if self.noticeCheckCount >= 3 || self.currentTime >= 7 {
                self.finishNoticeInspection()
            }
        }
    }

    private nonisolated static func recognizeProviderNotice(_ frame: ResumeStillFrame) -> PlaybackProviderNotice? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.018
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.pixels, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }
        return PlaybackProviderNotice.classify(lines: (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string })
    }

    private func acceptPlaybackSource() {
        confirmedCurrentSource = true
        sourceIsVerified = true
        PlayerMemory.remember(.avPlayer, for: item)
    }

    private func finishNoticeInspection() {
        guard inspectingSource, !isStopped, state == .ready else { return }
        inspectingSource = false
        noticeDeadlineTask?.cancel(); noticeDeadlineTask = nil
        noticeCheckTask?.cancel(); noticeCheckTask = nil
        acceptPlaybackSource()
        if let resume = resumeAfterInspection, resume > currentTime, resume < duration {
            let target = CMTime(seconds: resume, preferredTimescale: 1_000)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            currentTime = resume
        }
        resumeAfterInspection = nil
        scrobble(.start)
        if endedDuringInspection { handleDidFinish() }
    }

    private func rejectProviderNotice(_ notice: PlaybackProviderNotice) {
        providerNotice = notice
        // Reject before pausing or tearing down: pause/disappear/finish callbacks
        // cannot persist the provider video as watch progress or a resume still.
        isStopped = true
        inspectingSource = false
        resumeAfterInspection = nil
        state = .failed(notice.message)
        saveTask?.cancel(); saveTask = nil
        stallTask?.cancel(); stallTask = nil
        recoveryTask?.cancel(); recoveryTask = nil
        player.pause()
        PlaybackCoordinator.shared.resign(self)
        NowPlayingStore.shared.clear()
        teardownObservers()
    }

    private func captureResumeStill(for saved: MediaItem) {
        guard !seekInFlight, pendingSeek == nil,
              let profile = resumeStillProfile, profile == ViewingProfileStore.shared.activeProfileID,
              let key = ResumeStillKey(item: saved, profileID: profile) else { return }
        sampleResumeStill(at: key.position)
        // Never show a preview from a distant scene or an earlier seek.
        guard let lastResumeFrame, key.matches(frameTime: lastResumeFrame.time) else { return }
        Task {
            guard await ResumeStillCache.shared.store(lastResumeFrame.frame, for: key) else { return }
            NotificationCenter.default.post(name: ResumeStillCache.changed, object: key)
        }
    }

    private var progressPercent: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration * 100, 0), 100)
    }

    /// Seconds remaining in the current item (0 when unknown).
    var remainingTime: TimeInterval {
        guard duration > 0 else { return 0 }
        return max(duration - currentTime, 0)
    }

    /// True in the final stretch of playback, used to surface the up-next card.
    func isNearEnd(within seconds: TimeInterval) -> Bool {
        duration > 0 && remainingTime <= seconds && remainingTime > 0
    }

    private func scrobbleProgressIfNeeded() {
        // Avoid noisy tracker writes; only send on meaningful progress changes.
        let pct = progressPercent
        if abs(pct - lastScrobbleProgress) >= 5 {
            lastScrobbleProgress = pct
            scrobble(.pause)   // "pause" updates progress without marking complete
        }
    }

    private func scrobble(_ action: ScrobbleAction) {
        guard !inspectingSource, providerNotice == nil,
              let trackers, let contentID = item.contentID else { return }
        if action == .start { hasScrobbledStart = true }
        let pct = progressPercent
        let ep = item.episode
        let playbackDuration = duration
        let sessionID = trackingSessionID
        Task.detached {
            await trackers.scrobble(action: action, contentID: contentID, episode: ep,
                                    progress: pct, duration: playbackDuration, sessionID: sessionID)
        }
    }

    // MARK: - Completion

    private func handleDidFinish() {
        guard !isStopped, providerNotice == nil else { return }
        if inspectingSource {
            endedDuringInspection = true
            if noticeCheckTask == nil { finishNoticeInspection() }
            return
        }
        // Guard against spurious end events on very short or failed items: only treat
        // as a real finish if the item had a sensible duration and we actually played
        // most of it. This prevents auto-play-next from hijacking when an item reports
        // end immediately at position zero.
        let dur = player.currentItem?.duration.seconds ?? 0
        let pos = player.currentTime().seconds
        guard dur.isFinite, dur > 1, pos >= dur * 0.85 else { return }
        progressStore?.save(position: dur, duration: dur, for: item)
        scrobble(.stop)
        didFinish = true
    }

    // MARK: - Subtitles

    /// Available embedded and provider subtitle tracks. External files are downloaded,
    /// normalized to WebVTT, and rendered as timed text above native player controls.
    var availableSubtitles: [SubtitleTrack] { subtitleTracks }

    /// Requeries enabled Stremio subtitle addons (plus OpenSubtitles when configured).
    /// The first preferred-language result can be downloaded and enabled automatically.
    func refreshSubtitlesFromProviders(autoSelectPreferred: Bool = false) async {
        guard !isLoadingSubtitles else { return }
        guard let contentID = item.contentID, let catalog else {
            subtitleStatusMessage = subtitleTracks.isEmpty
                ? "This item has no catalog ID for subtitle lookup."
                : nil
            if autoSelectPreferred { await autoEnablePreferredSubtitle() }
            return
        }

        isLoadingSubtitles = true
        subtitleStatusMessage = "Searching subtitle add-ons…"
        let fetched = await catalog.subtitles(for: contentID, episode: item.episode)
        mergeSubtitleTracks(fetched)
        isLoadingSubtitles = false

        if fetched.isEmpty {
            subtitleStatusMessage = subtitleTracks.isEmpty
                ? "No subtitle add-on returned a match."
                : "No new subtitles found."
        } else {
            subtitleStatusMessage = "Found \(fetched.count) subtitle option\(fetched.count == 1 ? "" : "s")."
        }

        if autoSelectPreferred, !didAttemptAutomaticSubtitles {
            didAttemptAutomaticSubtitles = true
            await autoEnablePreferredSubtitle()
        }
    }

    func findPreferredSubtitles() async {
        guard !isLoadingSubtitles else { return }
        let previousSelection = selectedSubtitleID
        await refreshSubtitlesFromProviders()
        guard !Task.isCancelled, selectedSubtitleID == previousSelection else { return }
        await autoEnablePreferredSubtitle()
    }

    private func mergeSubtitleTracks(_ tracks: [SubtitleTrack]) {
        var seen = Set<String>()
        let merged = subtitleTracks + tracks
        subtitleTracks = merged.filter { track in
            let key = "\(track.language.lowercased())|\(track.url?.absoluteString ?? track.id)"
            return seen.insert(key).inserted
        }
        item.subtitles = subtitleTracks
    }

    func selectSubtitle(_ track: SubtitleTrack?) {
        selectedSubtitleID = track?.id
        showSubtitlePicker = false

        guard let track else {
            externalSubtitleCues = []
            activeSubtitleText = nil
            disableEmbeddedSubtitles()
            subtitleStatusMessage = "Subtitles are off."
            return
        }

        if track.isEmbedded {
            externalSubtitleCues = []
            activeSubtitleText = nil
            selectEmbeddedLegibleOption(matching: track)
            subtitleStatusMessage = "Using embedded \(track.languageDisplay) subtitles."
            return
        }

        // External SRT/VTT files are rendered as timed text above the native player
        // controls. This works for direct files and HLS without relying on AVPlayer to
        // accept a sideloaded text track inside a mutable composition.
        disableEmbeddedSubtitles()
        subtitleStatusMessage = "Downloading \(track.languageDisplay) subtitles…"
        Task { [weak self] in
            guard let self else { return }
            let local = await self.ensureLocalSubtitle(track)
            guard self.selectedSubtitleID == track.id else { return }
            guard let local else {
                self.subtitleStatusMessage = "The selected subtitle could not be downloaded."
                return
            }
            self.activateExternalSubtitle(localURL: local, track: track)
        }
    }

    /// Downloads (if needed) and converts a subtitle to a local VTT file.
    private func ensureLocalSubtitle(_ track: SubtitleTrack) async -> URL? {
        if let cached = localSubtitleFiles[track.id] { return cached }

        // Resolve a URL: OpenSubtitles tracks need a download request first.
        var sourceURL = track.url
        if sourceURL == nil, track.id.hasPrefix("os:"),
           let fileID = Int(track.id.dropFirst(3)) {
            sourceURL = try? await openSubtitles?.requestDownload(fileID: fileID)
        }
        guard let sourceURL else { return nil }

        do {
            let (data, _) = try await AppNetworking.shared.data(from: sourceURL)
            let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) ?? ""
            let vtt = SubtitleConverter.srtToVTT(text)

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("subtitles", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let safeID = track.id
                .replacingOccurrences(of: ":", with: "_")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "\\", with: "_")
            let fileURL = dir.appendingPathComponent("\(safeID).vtt")
            try vtt.data(using: .utf8)?.write(to: fileURL, options: [.atomic])
            localSubtitleFiles[track.id] = fileURL
            return fileURL
        } catch {
            return nil
        }
    }

    /// Parses and activates a downloaded subtitle file. `ensureLocalSubtitle` stores
    /// a normalized WebVTT file, but the parser also accepts SRT timestamps so local
    /// provider variations do not break playback.
    private func activateExternalSubtitle(localURL: URL, track: SubtitleTrack) {
        do {
            let raw = try String(contentsOf: localURL, encoding: .utf8)
            let cues = Self.parseSubtitleCues(raw)
            guard !cues.isEmpty else {
                subtitleStatusMessage = "The subtitle file did not contain readable cues."
                return
            }
            externalSubtitleCues = cues
            updateExternalSubtitle(at: currentTime)
            subtitleStatusMessage = "Using \(track.languageDisplay) subtitles from \(track.source)."
        } catch {
            subtitleStatusMessage = "The selected subtitle could not be opened."
        }
    }

    private func updateExternalSubtitle(at time: TimeInterval) {
        guard !externalSubtitleCues.isEmpty else {
            if activeSubtitleText != nil { activeSubtitleText = nil }
            return
        }

        var low = 0
        var high = externalSubtitleCues.count - 1
        var candidate: SubtitleCue?
        while low <= high {
            let mid = (low + high) / 2
            let cue = externalSubtitleCues[mid]
            if cue.start <= time {
                candidate = cue
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let nextText: String?
        if let candidate, time <= candidate.end {
            nextText = candidate.text
        } else {
            nextText = nil
        }
        if activeSubtitleText != nextText { activeSubtitleText = nextText }
    }

    private static func parseSubtitleCues(_ input: String) -> [SubtitleCue] {
        let normalized = input
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            guard !lines.isEmpty else { continue }
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timing = lines[timingIndex].components(separatedBy: "-->")
            guard timing.count == 2,
                  let start = parseSubtitleTimestamp(timing[0]),
                  let end = parseSubtitleTimestamp(timing[1]) else { continue }

            let text = lines.dropFirst(timingIndex + 1)
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, end >= start else { continue }
            cues.append(SubtitleCue(start: start, end: end, text: text))
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseSubtitleTimestamp(_ raw: String) -> TimeInterval? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ").first.map(String.init) ?? ""
        let normalized = token.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        let secondsPart = parts.last ?? ""
        guard let seconds = Double(secondsPart),
              let minutes = Double(parts[parts.count - 2]) else { return nil }
        let hours = parts.count == 3 ? (Double(parts[0]) ?? 0) : 0
        return hours * 3600 + minutes * 60 + seconds
    }

    private func selectEmbeddedLegibleOption(matching track: SubtitleTrack) {
        guard let playerItem = player.currentItem else { return }
        Task {
            guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible) else { return }
            let options = group.options
            if let match = options.first(where: { opt in
                opt.locale?.identifier.hasPrefix(track.language) == true
                || opt.displayName.localizedCaseInsensitiveContains(track.languageDisplay)
            }) {
                playerItem.select(match, in: group)
            }
        }
    }

    private func disableEmbeddedSubtitles() {
        guard let playerItem = player.currentItem else { return }
        Task {
            guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible) else { return }
            playerItem.select(nil, in: group)
        }
    }

    private func autoEnablePreferredSubtitle() async {
        guard let preferred = settings?.subtitleLanguage else { return }
        if let match = subtitleTracks.first(where: {
            $0.matchesPreferredLanguage(preferred)
        }) {
            await MainActor.run { self.selectSubtitle(match) }
        }
    }

    // MARK: - Transport

    func retry() {
        teardownObservers()
        didAttemptAutomaticRecovery = false
        recoveryPosition = nil
        start()
    }

    func play() { player.play() }

    /// Applies the user's default playback speed to the AVPlayer. Called after play
    /// begins; setting rate directly also resumes playback at that speed.
    func applyPlaybackSpeed() {
        guard let speed = settings?.playbackSpeed, speed > 0 else { return }
        // defaultRate keeps the speed across play/pause; rate applies it now.
        player.defaultRate = Float(speed)
        if player.timeControlStatus == .playing || player.rate != 0 {
            player.rate = Float(speed)
        }
    }
    func pause() {
        checkpointProgress()
        player.pause()
        scrobble(.pause)
    }

    func pauseAndSave() {
        guard player.rate != 0 || player.timeControlStatus != .paused else { return }
        pause()
    }

    func stopAndSave() {
        // Explicit close may be followed by the view’s disappear/minimize hook.
        // One final save keeps the exact stop point and its still on the same revision.
        guard !isStopped else { return }
        checkpointProgress()
        isStopped = true
        recoveryTask?.cancel(); recoveryTask = nil
        stallTask?.cancel(); stallTask = nil
        isReconnecting = false
        PlaybackCoordinator.shared.resign(self)
        saveTask?.cancel(); saveTask = nil
        scrobble(.stop)
        player.pause()
        NowPlayingStore.shared.clear()
        teardownObservers()
    }

    /// The user left the player screen without explicitly stopping. Save position and
    /// pause the pipeline, but keep the Now Playing / Resume bar alive (minimize) so
    /// they can jump back in. Tapping the bar reopens the player and resumes.
    func minimizeAndSave() {
        // Explicit close may be followed by the view’s disappear/minimize hook.
        // One final save keeps the exact stop point and its still on the same revision.
        guard !isStopped else { return }
        checkpointProgress()
        isStopped = true
        recoveryTask?.cancel(); recoveryTask = nil
        stallTask?.cancel(); stallTask = nil
        isReconnecting = false
        PlaybackCoordinator.shared.resign(self)
        saveTask?.cancel(); saveTask = nil
        scrobble(.pause)
        player.pause()
        NowPlayingStore.shared.minimize()
        teardownObservers()
    }

    private func teardownObservers() {
        noticeCheckTask?.cancel(); noticeCheckTask = nil
        noticeDeadlineTask?.cancel(); noticeDeadlineTask = nil
        resumeStillSetup?.cancel(); resumeStillSetup = nil
        if let resumeStillOutput { player.currentItem?.remove(resumeStillOutput) }
        resumeStillOutput = nil
        lastResumeFrame = nil
        statusObservation?.invalidate(); statusObservation = nil
        timeControlObserver?.invalidate(); timeControlObserver = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }
}

// MARK: - Streaming policy

/// Pure buffering decisions shared by both engines. Local files and the loopback SMB
/// bridge need almost no read-ahead; remote streams get more on fast networks and a
/// bitrate ceiling under Low Data Mode, cellular or metered networks.
enum AVStreamingPolicy {
    struct Configuration: Equatable {
        let forwardBuffer: TimeInterval
        let peakBitRate: Double
        let isLocal: Bool
    }

    /// Ceiling applied to adaptive (HLS) streams on constrained networks.
    static let constrainedPeakBitRate: Double = 6_000_000

    static func configuration(for url: URL, isLive: Bool, constrained: Bool) -> Configuration {
        let local = isLocal(url)
        if local { return Configuration(forwardBuffer: 4, peakBitRate: 0, isLocal: true) }
        if isLive { return Configuration(forwardBuffer: 6, peakBitRate: constrained ? constrainedPeakBitRate : 0, isLocal: false) }
        return Configuration(forwardBuffer: constrained ? 10 : 30,
                             peakBitRate: constrained ? constrainedPeakBitRate : 0,
                             isLocal: false)
    }

    /// File URLs, loopback (the SMB bridge), mDNS and private-range hosts.
    static func isLocal(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (192, 168): return true
        case (172, let second): return (16...31).contains(second)
        case (169, 254): return true
        default: return false
        }
    }

    /// Dropped or briefly unreachable connections are worth one silent reopen;
    /// bad URLs, authentication and codec errors are not.
    static func isTransient(_ error: NSError) -> Bool {
        let candidates = [error] + [error.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
        return candidates.contains { candidate in
            guard candidate.domain == NSURLErrorDomain else { return false }
            return [NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet,
                    NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
                    NSURLErrorCannotFindHost].contains(candidate.code)
        }
    }
}
