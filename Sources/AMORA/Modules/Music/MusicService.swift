import Foundation
import Observation
import AppKit

enum MediaSource: String, CaseIterable, Equatable, Sendable {
    case none = "None"
    case appleMusic = "Apple Music"
    case spotify = "Spotify"
    case youtube = "YouTube"

    var displayName: String { rawValue }
}

struct MediaCapabilities: Equatable, Sendable, Codable {
    let supportsPlay: Bool
    let supportsPause: Bool
    let supportsNext: Bool
    let supportsPrevious: Bool
    let supportsSeek: Bool

    init(
        supportsPlay: Bool,
        supportsPause: Bool,
        supportsNext: Bool,
        supportsPrevious: Bool,
        supportsSeek: Bool
    ) {
        self.supportsPlay = supportsPlay
        self.supportsPause = supportsPause
        self.supportsNext = supportsNext
        self.supportsPrevious = supportsPrevious
        self.supportsSeek = supportsSeek
    }

    static let none = MediaCapabilities(supportsPlay: false, supportsPause: false, supportsNext: false, supportsPrevious: false, supportsSeek: false)
    static let appleMusic = MediaCapabilities(supportsPlay: true, supportsPause: true, supportsNext: true, supportsPrevious: true, supportsSeek: true)
    static let spotify = MediaCapabilities(supportsPlay: true, supportsPause: true, supportsNext: true, supportsPrevious: true, supportsSeek: true)
    static let youtube = MediaCapabilities(supportsPlay: true, supportsPause: true, supportsNext: false, supportsPrevious: false, supportsSeek: false)
}

struct AppleMusicTrack: Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let position: Double
    let isPlaying: Bool

    init(
        title: String,
        artist: String,
        album: String = "",
        duration: Double = 0,
        position: Double = 0,
        isPlaying: Bool = false
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.position = position
        self.isPlaying = isPlaying
    }
}

struct SelectedMediaState: Equatable, Sendable {
    let source: MediaSource
    let isPlaying: Bool
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let elapsed: Double
    let isAvailable: Bool

    static let none = SelectedMediaState(
        source: .none,
        isPlaying: false,
        title: "No Media Playing",
        artist: "",
        album: "",
        duration: 0,
        elapsed: 0,
        isAvailable: false
    )

    static func spotify(_ track: SpotifyTrack) -> SelectedMediaState {
        SelectedMediaState(
            source: .spotify,
            isPlaying: track.isPlaying,
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: track.duration,
            elapsed: track.position,
            isAvailable: true
        )
    }

    static func youtube(_ media: BrowserMediaState) -> SelectedMediaState {
        SelectedMediaState(
            source: .youtube,
            isPlaying: media.isPlaying,
            title: media.title,
            artist: media.artistOrChannel.isEmpty ? "YouTube" : media.artistOrChannel,
            album: "",
            duration: media.duration,
            elapsed: media.currentTime,
            isAvailable: true
        )
    }

    static func appleMusic(_ track: AppleMusicTrack) -> SelectedMediaState {
        SelectedMediaState(
            source: .appleMusic,
            isPlaying: track.isPlaying,
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: track.duration,
            elapsed: track.position,
            isAvailable: true
        )
    }
}

@Observable @MainActor
final class MusicService {
    static let shared = MusicService()

    var trackTitle: String = "No Media Playing"
    var artist: String = ""
    var album: String = ""
    var isPlaying: Bool = false
    var isAvailable: Bool = false
    var source: MediaSource = .none

    /// Playback position in seconds and total track length, polled alongside the
    /// title so the island can show a live progress bar.
    var elapsed: Double = 0
    var duration: Double = 0
    var browserMediaState: BrowserMediaState?
    var unavailableMessage: String?
    var preferredSource: MediaSource?
    var eventSink: any AmoraEventSinking = MacOSAmoraEventSink()

    private(set) var controlPending = false
    private(set) var controlError: String?
    private(set) var controlStatus: String?

    /// Script executor used for all background AppleScript executions.
    var scriptExecutor: any AmoraAppleScriptExecuting = AmoraAppleScriptExecutor.shared

    /// Cached track state for Apple Music, refreshed asynchronously in the background.
    private(set) var cachedAppleMusicTrack: AppleMusicTrack?

    /// Concurrency management for Apple Music track polling.
    private var isRefreshingAppleMusicTrack = false
    private var hasPendingFollowupRefresh = false
    private var refreshSequence: UInt64 = 0
    private var latestAppliedRefreshSequence: UInt64 = 0

    /// Observers for Apple Music lifecycle and track change events.
    private var appleMusicTerminateObserver: NSObjectProtocol?
    private var appleMusicLaunchObserver: NSObjectProtocol?
    private var appleMusicPlayerInfoObserver: NSObjectProtocol?

    /// Determines whether Apple Music is running. Injectable for testing without launching Music.app.
    var isAppleMusicRunning: Bool {
        if let override = isAppleMusicRunningOverride {
            return override
        }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
    }
    var isAppleMusicRunningOverride: Bool?

    /// 0…1 fraction of the current track that has played.
    var progress: Double {
        guard duration > 0 else { return 0 }
        return max(0, min(1, elapsed / duration))
    }

    /// Exposes capability model based on current source.
    var capabilities: MediaCapabilities {
        switch source {
        case .spotify:
            return SpotifyProvider.capabilities
        case .appleMusic:
            return .appleMusic
        case .youtube:
            if let caps = browserMediaState?.capabilities {
                return MediaCapabilities(
                    supportsPlay: caps.supportsPlay,
                    supportsPause: caps.supportsPause,
                    supportsNext: caps.supportsNext,
                    supportsPrevious: caps.supportsPrevious,
                    supportsSeek: caps.supportsSeek
                )
            }
            return .youtube
        case .none:
            return .none
        }
    }

    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval = 25.0
    private var browserStateObserver: NSObjectProtocol?
    /// Suppresses an event on the very first poll so we don't greet music that
    /// was already playing before AMORA launched.
    private var hasPolledOnce = false

    private init() {
        _ = ChromeMessageBridge.shared
        _ = SpotifyProvider.shared

        browserStateObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("com.amora.browser.mediaStateChanged"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkCurrentTrack() }
        }

        SpotifyProvider.shared.onStateChanged = { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkCurrentTrack() }
        }
        SpotifyProvider.shared.onAppTerminated = { [weak self] in
            Task { @MainActor [weak self] in self?.checkCurrentTrack() }
        }

        registerAppleMusicObservers()

        checkCurrentTrack()
        refreshAppleMusicTrack()
        if NSClassFromString("XCTestCase") == nil {
            startPolling()
        }
    }

    private func registerAppleMusicObservers() {
        appleMusicTerminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleId = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            if bundleId == "com.apple.Music" {
                Task { @MainActor [weak self] in
                    self?.handleAppleMusicTerminated()
                }
            }
        }

        appleMusicLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleId = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            if bundleId == "com.apple.Music" {
                Task { @MainActor [weak self] in
                    self?.handleAppleMusicLaunched()
                }
            }
        }

        appleMusicPlayerInfoObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAppleMusicTrack()
            }
        }
    }

    func handleAppleMusicTerminated() {
        cachedAppleMusicTrack = nil
        isRefreshingAppleMusicTrack = false
        hasPendingFollowupRefresh = false
        (scriptExecutor as? AmoraAppleScriptExecutor)?.recoverStuckWorker(retireCommandQueue: true)
        checkCurrentTrack()
    }

    func handleAppleMusicLaunched() {
        refreshAppleMusicTrack()
        checkCurrentTrack()
    }

    func startPolling(interval: TimeInterval? = nil) {
        let resolvedInterval = interval ?? ((isPlaying || WindowManager.shared.isQuickPanelVisible || WindowManager.shared.isDashboardVisible) ? 5.0 : 25.0)
        currentPollInterval = resolvedInterval
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: resolvedInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Only spawn AppleScript track refresh when music is playing or island UI is visible;
                // idle background state relies on DistributedNotificationCenter push events.
                if self.isPlaying || WindowManager.shared.isQuickPanelVisible || WindowManager.shared.isDashboardVisible {
                    self.refreshAppleMusicTrack()
                }
                self.checkCurrentTrack()
            }
        }
    }

    func updatePollingForVisibilityChange(visible: Bool) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        if visible {
            refreshAppleMusicTrack()
            checkCurrentTrack()
        }
        let targetInterval: TimeInterval = (visible || isPlaying) ? 5.0 : 25.0
        if abs(targetInterval - currentPollInterval) > 0.5 || pollTimer == nil {
            startPolling(interval: targetInterval)
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Provider Selection & State Resolution

    /// Deterministic Provider Selection Policy:
    /// 1. Actively Playing Provider Wins:
    ///    - If only one provider is currently playing (Spotify, Apple Music, or YouTube), it takes precedence.
    ///    - If multiple are playing simultaneously, stability stickiness favors the current source, then preferred source, then Spotify > Apple Music > YouTube.
    /// 2. Paused State Continuity:
    ///    - If no provider is actively playing, stickiness preserves the previously active provider (so user can view track & resume).
    ///    - If neither was previously active, deterministic precedence is applied: Spotify (if running with track) > Apple Music (if running with track) > YouTube.
    /// 3. Targeted User Intent:
    ///    - Explicit commands ("play spotify", "play apple music") set `preferredSource`.
    /// 4. Graceful Fallback:
    ///    - When no tracks are active, state reverts cleanly to `.none` ("No Media Playing").
    static func selectActiveProvider(
        browserMedia: BrowserMediaState?,
        spotifyTrack: SpotifyTrack?,
        isSpotifyRunning: Bool,
        appleMusicTrack: AppleMusicTrack?,
        previousSource: MediaSource,
        preferredSource: MediaSource?
    ) -> SelectedMediaState {
        let isYouTubePlaying = browserMedia?.isPlaying == true
        let isSpotifyPlaying = isSpotifyRunning && spotifyTrack?.isPlaying == true
        let isAppleMusicPlaying = appleMusicTrack?.isPlaying == true

        // Priority 1: Single actively playing provider
        if isSpotifyPlaying && !isYouTubePlaying && !isAppleMusicPlaying {
            return .spotify(spotifyTrack!)
        }
        if isYouTubePlaying && !isSpotifyPlaying && !isAppleMusicPlaying {
            return .youtube(browserMedia!)
        }
        if isAppleMusicPlaying && !isSpotifyPlaying && !isYouTubePlaying {
            return .appleMusic(appleMusicTrack!)
        }

        // Priority 1b: Multiple actively playing providers simultaneously
        if isSpotifyPlaying || isYouTubePlaying || isAppleMusicPlaying {
            if previousSource == .spotify && isSpotifyPlaying { return .spotify(spotifyTrack!) }
            if previousSource == .youtube && isYouTubePlaying { return .youtube(browserMedia!) }
            if previousSource == .appleMusic && isAppleMusicPlaying { return .appleMusic(appleMusicTrack!) }

            if preferredSource == .spotify && isSpotifyPlaying { return .spotify(spotifyTrack!) }
            if preferredSource == .appleMusic && isAppleMusicPlaying { return .appleMusic(appleMusicTrack!) }
            if preferredSource == .youtube && isYouTubePlaying { return .youtube(browserMedia!) }

            if isSpotifyPlaying { return .spotify(spotifyTrack!) }
            if isAppleMusicPlaying { return .appleMusic(appleMusicTrack!) }
            if isYouTubePlaying { return .youtube(browserMedia!) }
        }

        // Priority 2: Explicit preferred source (when none actively playing)
        if let preferred = preferredSource {
            if preferred == .spotify, isSpotifyRunning, let track = spotifyTrack, !track.title.isEmpty {
                return .spotify(track)
            }
            if preferred == .appleMusic, let track = appleMusicTrack, !track.title.isEmpty {
                return .appleMusic(track)
            }
            if preferred == .youtube, let media = browserMedia, !media.title.isEmpty {
                return .youtube(media)
            }
        }

        // Priority 3: None actively playing — maintain sticky active provider if still running & loaded
        if preferredSource == nil {
            if previousSource == .spotify, isSpotifyRunning, let track = spotifyTrack, !track.title.isEmpty {
                return .spotify(track)
            }
            if previousSource == .youtube, let media = browserMedia, !media.title.isEmpty {
                return .youtube(media)
            }
            if previousSource == .appleMusic, let track = appleMusicTrack, !track.title.isEmpty {
                return .appleMusic(track)
            }

            // Priority 4: Deterministic fallback among paused providers with tracks
            if isSpotifyRunning, let track = spotifyTrack, !track.title.isEmpty {
                return .spotify(track)
            }
            if let track = appleMusicTrack, !track.title.isEmpty {
                return .appleMusic(track)
            }
            if let media = browserMedia, !media.title.isEmpty {
                return .youtube(media)
            }
        }

        return .none
    }

    func checkCurrentTrack() {
        let browserMedia = BrowserMediaProvider.currentState()
        let isSpotifyRunning = SpotifyProvider.shared.isRunning
        let spotifyTrack = SpotifyProvider.shared.currentTrack
        let appleMusicTrack = cachedAppleMusicTrack

        let wasPlaying = isPlaying
        let previousTitle = trackTitle
        let previousSource = source

        let selected = Self.selectActiveProvider(
            browserMedia: browserMedia,
            spotifyTrack: spotifyTrack,
            isSpotifyRunning: isSpotifyRunning,
            appleMusicTrack: appleMusicTrack,
            previousSource: previousSource,
            preferredSource: preferredSource
        )

        source = selected.source
        isPlaying = selected.isPlaying
        trackTitle = selected.title
        artist = selected.artist
        album = selected.album
        duration = selected.duration
        elapsed = selected.elapsed
        isAvailable = selected.isAvailable
        browserMediaState = selected.source == .youtube ? browserMedia : nil
        if selected.source == .youtube {
            preferredSource = .youtube
        }

        if source != .none {
            unavailableMessage = nil
        }

        if isPlaying != wasPlaying {
            AMORARobot.shared.refreshAnimationLoopState()
            if NSClassFromString("XCTestCase") == nil {
                let targetInterval: TimeInterval = (isPlaying || WindowManager.shared.isQuickPanelVisible || WindowManager.shared.isDashboardVisible) ? 5.0 : 25.0
                if abs(targetInterval - currentPollInterval) > 0.5 {
                    startPolling(interval: targetInterval)
                }
            }
        }

        // Emit personality events
        if hasPolledOnce {
            if isPlaying && !wasPlaying {
                eventSink.emit(.musicStarted)
            } else if !isPlaying && wasPlaying {
                eventSink.emit(isAvailable ? .musicPaused : .musicStopped)
            } else if (source != previousSource || trackTitle != previousTitle) && isAvailable {
                eventSink.emit(.musicChanged)
            }
        }
        hasPolledOnce = true
    }

    // MARK: - Playback Controls (Non-Blocking Dispatch)

    func togglePlayPause() {
        guard !controlPending else { return }
        switch source {
        case .spotify:
            toggleSpotify()
        case .youtube:
            sendBrowserCommand(isPlaying ? .pause : .play)
        case .appleMusic:
            toggleAppleMusic()
        case .none:
            if SpotifyProvider.shared.isRunning {
                toggleSpotify()
            } else if isAppleMusicRunning {
                toggleAppleMusic()
            } else if SpotifyProvider.shared.isInstalled {
                playSpotify()
            }
        }
    }

    func play(preferredSource target: MediaSource? = nil) {
        guard !controlPending else { return }
        let resolved = target ?? (source == .none ? (preferredSource ?? .none) : source)
        switch resolved {
        case .spotify:
            playSpotify()
        case .youtube:
            sendBrowserCommand(.play)
        case .appleMusic:
            playAppleMusic()
        case .none:
            if SpotifyProvider.shared.isRunning {
                playSpotify()
            } else if isAppleMusicRunning {
                playAppleMusic()
            } else if SpotifyProvider.shared.isInstalled {
                playSpotify()
            }
        }
    }

    func pause(preferredSource target: MediaSource? = nil) {
        guard !controlPending else { return }
        let resolved = target ?? source
        switch resolved {
        case .spotify:
            pauseSpotify()
        case .youtube:
            sendBrowserCommand(.pause)
        case .appleMusic:
            pauseAppleMusic()
        case .none:
            if SpotifyProvider.shared.isRunning {
                pauseSpotify()
            } else if isAppleMusicRunning {
                pauseAppleMusic()
            }
        }
    }

    func nextTrack(preferredSource target: MediaSource? = nil) {
        guard !controlPending else { return }
        let resolved = target ?? source
        switch resolved {
        case .spotify:
            nextSpotify()
        case .appleMusic:
            nextAppleMusic()
        case .youtube:
            controlStatus = nil
            controlError = "YouTube does not support skipping tracks."
            scheduleErrorClear(message: controlError)
        case .none:
            if SpotifyProvider.shared.isRunning {
                nextSpotify()
            } else if isAppleMusicRunning {
                nextAppleMusic()
            } else {
                controlStatus = nil
                controlError = "No active media player to skip track."
                scheduleErrorClear(message: controlError)
            }
        }
    }

    func previousTrack(preferredSource target: MediaSource? = nil) {
        guard !controlPending else { return }
        let resolved = target ?? source
        switch resolved {
        case .spotify:
            previousSpotify()
        case .appleMusic:
            previousAppleMusic()
        case .youtube:
            controlStatus = nil
            controlError = "YouTube does not support skipping tracks."
            scheduleErrorClear(message: controlError)
        case .none:
            if SpotifyProvider.shared.isRunning {
                previousSpotify()
            } else if isAppleMusicRunning {
                previousAppleMusic()
            } else {
                controlStatus = nil
                controlError = "No active media player to skip track."
                scheduleErrorClear(message: controlError)
            }
        }
    }

    func seek(to seconds: Double) {
        if source == .spotify {
            seekSpotify(to: seconds)
        }
    }

    // MARK: - Spotify Controls

    private func playSpotify() {
        guard !controlPending else { return }
        guard SpotifyProvider.shared.isRunning || SpotifyProvider.shared.isInstalled else {
            controlStatus = nil
            controlError = "Spotify is not installed on this Mac."
            scheduleErrorClear(message: controlError)
            return
        }
        controlPending = true
        controlError = nil
        controlStatus = "Playing…"
        preferredSource = .spotify
        Task { [weak self] in
            let result = await SpotifyProvider.shared.play()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.controlPending = false
                switch result {
                case .success:
                    self.controlStatus = "Playing"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.controlStatus = nil }
                case let .failure(error):
                    self.controlStatus = nil
                    self.controlError = error.localizedDescription
                    self.scheduleErrorClear(message: self.controlError)
                }
                self.checkCurrentTrack()
            }
        }
    }

    private func pauseSpotify() {
        guard !controlPending else { return }
        guard SpotifyProvider.shared.isRunning else {
            controlStatus = nil
            controlError = "Spotify is not currently running."
            scheduleErrorClear(message: controlError)
            return
        }
        controlPending = true
        controlError = nil
        controlStatus = "Pausing…"
        Task { [weak self] in
            let result = await SpotifyProvider.shared.pause()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.controlPending = false
                switch result {
                case .success:
                    self.controlStatus = "Paused"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.controlStatus = nil }
                case let .failure(error):
                    self.controlStatus = nil
                    self.controlError = error.localizedDescription
                    self.scheduleErrorClear(message: self.controlError)
                }
                self.checkCurrentTrack()
            }
        }
    }

    private func toggleSpotify() {
        guard !controlPending else { return }
        guard SpotifyProvider.shared.isRunning else {
            controlStatus = nil
            controlError = "Spotify is not currently running."
            scheduleErrorClear(message: controlError)
            return
        }
        controlPending = true
        controlError = nil
        controlStatus = isPlaying ? "Pausing…" : "Playing…"
        Task { [weak self] in
            let result = await SpotifyProvider.shared.togglePlayPause()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.controlPending = false
                switch result {
                case .success:
                    self.controlStatus = self.isPlaying ? "Paused" : "Playing"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.controlStatus = nil }
                case let .failure(error):
                    self.controlStatus = nil
                    self.controlError = error.localizedDescription
                    self.scheduleErrorClear(message: self.controlError)
                }
                self.checkCurrentTrack()
            }
        }
    }

    private func nextSpotify() {
        guard !controlPending else { return }
        guard SpotifyProvider.shared.isRunning else {
            controlStatus = nil
            controlError = "Spotify is not currently running."
            scheduleErrorClear(message: controlError)
            return
        }
        controlPending = true
        controlError = nil
        controlStatus = "Next…"
        Task { [weak self] in
            let result = await SpotifyProvider.shared.nextTrack()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.controlPending = false
                switch result {
                case .success:
                    self.controlStatus = nil
                case let .failure(error):
                    self.controlStatus = nil
                    self.controlError = error.localizedDescription
                    self.scheduleErrorClear(message: self.controlError)
                }
                self.checkCurrentTrack()
            }
        }
    }

    private func previousSpotify() {
        guard !controlPending else { return }
        guard SpotifyProvider.shared.isRunning else {
            controlStatus = nil
            controlError = "Spotify is not currently running."
            scheduleErrorClear(message: controlError)
            return
        }
        controlPending = true
        controlError = nil
        controlStatus = "Previous…"
        Task { [weak self] in
            let result = await SpotifyProvider.shared.previousTrack()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.controlPending = false
                switch result {
                case .success:
                    self.controlStatus = nil
                case let .failure(error):
                    self.controlStatus = nil
                    self.controlError = error.localizedDescription
                    self.scheduleErrorClear(message: self.controlError)
                }
                self.checkCurrentTrack()
            }
        }
    }

    private func seekSpotify(to seconds: Double) {
        Task { [weak self] in
            _ = await SpotifyProvider.shared.seek(to: seconds)
            await MainActor.run { [weak self] in
                self?.elapsed = seconds
            }
        }
    }

    // MARK: - Apple Music Integration

    nonisolated static let appleMusicFetchScript = """
    if application "Music" is running then
        tell application "Music"
            set pState to player state as string
            if pState is "playing" or pState is "paused" then
                set trk to name of current track
                set art to artist of current track
                set alb to album of current track
                set dur to (duration of current track)
                set pos to (player position)
                return pState & "|||" & trk & "|||" & art & "|||" & alb & "|||" & dur & "|||" & pos
            else
                return pState & "|||||||||0|||0"
            end if
        end tell
    else
        return "stopped|||||||||0|||0"
    end if
    """

    nonisolated static let appleMusicPlayScript = """
    if application "Music" is running then
        tell application "Music" to play
    end if
    """

    nonisolated static let appleMusicPauseScript = """
    if application "Music" is running then
        tell application "Music" to pause
    end if
    """

    nonisolated static let appleMusicToggleScript = """
    if application "Music" is running then
        tell application "Music" to playpause
    end if
    """

    nonisolated static let appleMusicNextScript = """
    if application "Music" is running then
        tell application "Music" to next track
    end if
    """

    nonisolated static let appleMusicPreviousScript = """
    if application "Music" is running then
        tell application "Music" to previous track
    end if
    """

    nonisolated static func parseAppleMusicOutput(_ stringValue: String) -> AppleMusicTrack? {
        let parts = stringValue.components(separatedBy: "|||")
        guard parts.count >= 3 else { return nil }
        let state = parts[0]
        let title = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let art = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let alb = parts.count > 3 ? parts[3].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let dur = parts.count > 4 ? (Double(parts[4]) ?? 0) : 0
        let pos = parts.count > 5 ? (Double(parts[5]) ?? 0) : 0

        return AppleMusicTrack(
            title: title,
            artist: art,
            album: alb,
            duration: dur,
            position: pos,
            isPlaying: state == "playing"
        )
    }

    func refreshAppleMusicTrack() {
        guard isAppleMusicRunning else {
            if cachedAppleMusicTrack != nil {
                cachedAppleMusicTrack = nil
                checkCurrentTrack()
            }
            return
        }

        if isRefreshingAppleMusicTrack {
            hasPendingFollowupRefresh = true
            return
        }

        isRefreshingAppleMusicTrack = true
        Task { @MainActor [weak self] in
            await self?.refreshAppleMusicTrackInternal()
        }
    }

    @discardableResult
    func refreshAppleMusicTrackAsync() async -> AppleMusicTrack? {
        guard isAppleMusicRunning else {
            if cachedAppleMusicTrack != nil {
                cachedAppleMusicTrack = nil
                checkCurrentTrack()
            }
            return nil
        }

        if isRefreshingAppleMusicTrack {
            hasPendingFollowupRefresh = true
            return cachedAppleMusicTrack
        }

        isRefreshingAppleMusicTrack = true
        return await refreshAppleMusicTrackInternal()
    }

    @discardableResult
    private func refreshAppleMusicTrackInternal() async -> AppleMusicTrack? {
        refreshSequence += 1
        let currentSeq = refreshSequence
        let script = Self.appleMusicFetchScript

        let result = await scriptExecutor.execute(source: script, timeout: 1.5, isMutating: false)

        isRefreshingAppleMusicTrack = false

        defer {
            if hasPendingFollowupRefresh {
                hasPendingFollowupRefresh = false
                refreshAppleMusicTrack()
            }
        }

        guard currentSeq > latestAppliedRefreshSequence else {
            return cachedAppleMusicTrack
        }
        latestAppliedRefreshSequence = currentSeq

        switch result {
        case let .success(output):
            let parsed = Self.parseAppleMusicOutput(output)
            if cachedAppleMusicTrack != parsed {
                cachedAppleMusicTrack = parsed
                checkCurrentTrack()
            }
            return cachedAppleMusicTrack

        case .error, .timedOut, .cancelled, .scriptCreationFailed, .queryQuarantined:
            if cachedAppleMusicTrack != nil {
                cachedAppleMusicTrack = nil
                checkCurrentTrack()
            }
            return nil
        }
    }

    enum AppleMusicControlAction: Sendable {
        case play
        case pause
        case toggle
        case next
        case previous

        var script: String {
            switch self {
            case .play: return MusicService.appleMusicPlayScript
            case .pause: return MusicService.appleMusicPauseScript
            case .toggle: return MusicService.appleMusicToggleScript
            case .next: return MusicService.appleMusicNextScript
            case .previous: return MusicService.appleMusicPreviousScript
            }
        }

        var inProgressStatus: String? {
            switch self {
            case .play: return "Playing…"
            case .pause: return "Pausing…"
            case .toggle: return nil
            case .next: return "Next…"
            case .previous: return "Previous…"
            }
        }

        var successStatus: String? {
            switch self {
            case .play: return "Playing"
            case .pause: return "Paused"
            case .toggle: return nil
            case .next: return nil
            case .previous: return nil
            }
        }
    }

    @discardableResult
    func sendAppleMusicCommandAsync(_ action: AppleMusicControlAction) async -> (success: Bool, error: String?) {
        if Task.isCancelled {
            controlStatus = nil
            controlError = "Action cancelled."
            scheduleErrorClear(message: controlError)
            return (false, "Action cancelled.")
        }

        guard isAppleMusicRunning else {
            controlStatus = nil
            controlError = "Apple Music is not currently running."
            scheduleErrorClear(message: controlError)
            return (false, "Apple Music is not currently running.")
        }

        controlPending = true
        controlError = nil
        if action == .toggle {
            controlStatus = isPlaying ? "Pausing…" : "Playing…"
        } else {
            controlStatus = action.inProgressStatus
        }
        if action == .play {
            preferredSource = .appleMusic
        }

        let result = await scriptExecutor.execute(source: action.script, timeout: 2.0)

        controlPending = false
        switch result {
        case .success:
            if action == .toggle {
                controlStatus = isPlaying ? "Paused" : "Playing"
            } else {
                controlStatus = action.successStatus
            }
            if controlStatus != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.controlStatus = nil }
            }
            await refreshAppleMusicTrackAsync()
            checkCurrentTrack()
            return (true, nil)

        case let .error(_, message):
            controlStatus = nil
            let msg = message.isEmpty ? "Apple Music command failed." : message
            controlError = msg
            scheduleErrorClear(message: msg)
            checkCurrentTrack()
            return (false, msg)

        case .timedOut:
            controlStatus = nil
            let msg = "Apple Music did not respond in time."
            controlError = msg
            scheduleErrorClear(message: msg)
            checkCurrentTrack()
            return (false, msg)

        case .cancelled:
            controlStatus = nil
            let msg = "Action cancelled."
            controlError = msg
            scheduleErrorClear(message: msg)
            checkCurrentTrack()
            return (false, msg)

        case .scriptCreationFailed:
            controlStatus = nil
            let msg = "Apple Music script could not be initialized."
            controlError = msg
            scheduleErrorClear(message: msg)
            checkCurrentTrack()
            return (false, msg)

        case .queryQuarantined:
            controlStatus = nil
            let msg = "Apple Music is busy."
            controlError = msg
            scheduleErrorClear(message: msg)
            checkCurrentTrack()
            return (false, msg)
        }
    }

    private func playAppleMusic() {
        guard !controlPending else { return }
        Task { @MainActor [weak self] in
            await self?.sendAppleMusicCommandAsync(.play)
        }
    }

    private func pauseAppleMusic() {
        guard !controlPending else { return }
        Task { @MainActor [weak self] in
            await self?.sendAppleMusicCommandAsync(.pause)
        }
    }

    private func toggleAppleMusic() {
        guard !controlPending else { return }
        Task { @MainActor [weak self] in
            await self?.sendAppleMusicCommandAsync(.toggle)
        }
    }

    private func nextAppleMusic() {
        guard !controlPending else { return }
        Task { @MainActor [weak self] in
            await self?.sendAppleMusicCommandAsync(.next)
        }
    }

    private func previousAppleMusic() {
        guard !controlPending else { return }
        Task { @MainActor [weak self] in
            await self?.sendAppleMusicCommandAsync(.previous)
        }
    }

    func setCachedAppleMusicTrackForTesting(_ track: AppleMusicTrack?) {
        cachedAppleMusicTrack = track
    }

    func setControlPendingForTesting(_ pending: Bool) {
        controlPending = pending
    }

    private func scheduleErrorClear(message: String?) {
        guard let message else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            if self?.controlError == message {
                self?.controlError = nil
            }
        }
    }

    func resetControlStateForTesting() {
        controlPending = false
        controlError = nil
        controlStatus = nil
        preferredSource = nil
        cachedAppleMusicTrack = nil
        isRefreshingAppleMusicTrack = false
        hasPendingFollowupRefresh = false
        refreshSequence = 0
        latestAppliedRefreshSequence = 0
        isAppleMusicRunningOverride = nil
    }

    func setRefreshSequenceForTesting(sequence: UInt64, latestApplied: UInt64) {
        refreshSequence = sequence
        latestAppliedRefreshSequence = latestApplied
    }

    var isRefreshingAppleMusicTrackForTesting: Bool {
        isRefreshingAppleMusicTrack
    }

    var hasPendingFollowupRefreshForTesting: Bool {
        hasPendingFollowupRefresh
    }

    // MARK: - Browser / YouTube Integration

    func sendBrowserMediaCommandAsync(_ action: ChromeMediaAction) async -> (success: Bool, reason: String?) {
        if Task.isCancelled {
            controlStatus = nil
            controlError = Self.friendlyControlError("command_cancelled")
            scheduleErrorClear(message: controlError)
            return (false, "command_cancelled")
        }
        guard ChromeMessageBridge.shared.status == .connected else {
            controlStatus = nil
            controlError = Self.friendlyControlError("bridge_disconnected")
            scheduleErrorClear(message: controlError)
            return (false, "bridge_disconnected")
        }
        guard let state = ChromeMessageBridge.shared.state else {
            controlStatus = nil
            controlError = Self.friendlyControlError("no_media_target")
            scheduleErrorClear(message: controlError)
            return (false, "no_media_target")
        }
        let isSupported = action == .play ? state.capabilities.supportsPlay : state.capabilities.supportsPause
        guard isSupported else {
            controlStatus = nil
            controlError = Self.friendlyControlError("unsupported")
            scheduleErrorClear(message: controlError)
            return (false, "unsupported")
        }
        guard state.tabId != nil else {
            controlStatus = nil
            controlError = Self.friendlyControlError("missing_target_tab")
            scheduleErrorClear(message: controlError)
            return (false, "missing_target_tab")
        }

        controlError = nil
        controlPending = true
        controlStatus = action == .pause ? "Pausing…" : "Playing…"

        final class CommandState: @unchecked Sendable {
            var requestId: String?
        }
        let commandState = CommandState()

        let (success, reason): (Bool, String?) = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                commandState.requestId = ChromeMessageBridge.shared.sendMediaCommand(action) { success, reason in
                    continuation.resume(returning: (success, reason))
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let reqId = commandState.requestId {
                    ChromeMessageBridge.shared.cancelCommand(requestId: reqId)
                } else {
                    ChromeMessageBridge.shared.cancelPendingCommands()
                }
            }
        }

        controlPending = false
        if success {
            print("[AMORA Control] UI completion action=\(action.rawValue) success=true")
            controlStatus = action == .pause ? "Paused" : "Playing"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.controlStatus = nil }
        } else {
            print("[AMORA Control] UI completion action=\(action.rawValue) success=false reason=\(reason ?? "unknown")")
            controlStatus = nil
            controlError = Self.friendlyControlError(reason)
            scheduleErrorClear(message: self.controlError)
        }
        checkCurrentTrack()
        return (success, reason)
    }

    private func sendBrowserCommand(_ action: ChromeMediaAction) {
        guard source == .youtube, browserMediaState?.browser == .chrome else {
            print("[AMORA Control] UI dispatch rejected action=\(action.rawValue) reason=browser_not_selected")
            return
        }
        print("[AMORA Control] UI dispatch action=\(action.rawValue) provider=YouTube targetTabId=\(browserMediaState?.tabId.map(String.init) ?? "missing")")
        Task { @MainActor [weak self] in
            _ = await self?.sendBrowserMediaCommandAsync(action)
        }
    }

    func playActionAsync() async -> AmoraActionResult {
        checkCurrentTrack()
        let resolved = source == .none ? (preferredSource ?? .none) : source
        switch resolved {
        case .youtube:
            let (success, reason) = await sendBrowserMediaCommandAsync(.play)
            if success {
                let currentTrack = ChromeMessageBridge.shared.state?.title ?? trackTitle
                return .success(
                    actionId: "media.play",
                    message: "Music playback started.",
                    data: [
                        "source": "YouTube",
                        "track": currentTrack
                    ]
                )
            } else {
                let friendly = Self.friendlyControlError(reason)
                switch reason {
                case "command_cancelled":
                    return .notPermitted(
                        actionId: "media.play",
                        message: "Action cancelled by user.",
                        data: ["source": "YouTube", "reason": "command_cancelled"]
                    )
                case "target_tab_does_not_exist", "target_tab_not_found", "target_tab_not_youtube", "no_media_target", "bridge_disconnected", "unsupported":
                    return .unavailable(
                        actionId: "media.play",
                        message: friendly,
                        data: ["source": "YouTube", "reason": reason ?? "unknown"]
                    )
                default:
                    return .failed(
                        actionId: "media.play",
                        message: friendly,
                        data: ["source": "YouTube", "reason": reason ?? "unknown"]
                    )
                }
            }

        case .spotify:
            guard SpotifyProvider.shared.isRunning || SpotifyProvider.shared.isInstalled else {
                return .unavailable(
                    actionId: "media.play",
                    message: "Spotify is not installed on this Mac.",
                    data: ["source": "Spotify"]
                )
            }
            playSpotify()
            return .success(
                actionId: "media.play",
                message: "Music playback started.",
                data: [
                    "source": "Spotify",
                    "track": trackTitle
                ]
            )

        case .appleMusic:
            guard isAppleMusicRunning else {
                return .unavailable(
                    actionId: "media.play",
                    message: "Apple Music is not currently running.",
                    data: ["source": "Apple Music"]
                )
            }
            let (success, error) = await sendAppleMusicCommandAsync(.play)
            if success {
                let currentTrack = cachedAppleMusicTrack?.title ?? trackTitle
                return .success(
                    actionId: "media.play",
                    message: "Music playback started.",
                    data: [
                        "source": "Apple Music",
                        "track": currentTrack
                    ]
                )
            } else {
                if error == "Action cancelled." {
                    return .notPermitted(
                        actionId: "media.play",
                        message: "Action cancelled by user.",
                        data: ["source": "Apple Music", "reason": "command_cancelled"]
                    )
                } else if error == "Apple Music did not respond in time." {
                    return .failed(
                        actionId: "media.play",
                        message: "Apple Music did not respond in time.",
                        data: ["source": "Apple Music", "reason": "command_timeout"]
                    )
                } else {
                    return .failed(
                        actionId: "media.play",
                        message: error ?? "Apple Music command failed.",
                        data: ["source": "Apple Music", "reason": "command_failed"]
                    )
                }
            }

        case .none:
            if ChromeMessageBridge.shared.status == .connected, ChromeMessageBridge.shared.state != nil {
                return await playActionAsync()
            }
            if SpotifyProvider.shared.isRunning {
                playSpotify()
                return .success(
                    actionId: "media.play",
                    message: "Music playback started.",
                    data: [
                        "source": "Spotify",
                        "track": trackTitle
                    ]
                )
            } else if isAppleMusicRunning {
                let (success, error) = await sendAppleMusicCommandAsync(.play)
                if success {
                    let currentTrack = cachedAppleMusicTrack?.title ?? trackTitle
                    return .success(
                        actionId: "media.play",
                        message: "Music playback started.",
                        data: [
                            "source": "Apple Music",
                            "track": currentTrack
                        ]
                    )
                } else {
                    if error == "Action cancelled." {
                        return .notPermitted(
                            actionId: "media.play",
                            message: "Action cancelled by user.",
                            data: ["source": "Apple Music", "reason": "command_cancelled"]
                        )
                    } else if error == "Apple Music did not respond in time." {
                        return .failed(
                            actionId: "media.play",
                            message: "Apple Music did not respond in time.",
                            data: ["source": "Apple Music", "reason": "command_timeout"]
                        )
                    } else {
                        return .failed(
                            actionId: "media.play",
                            message: error ?? "Apple Music command failed.",
                            data: ["source": "Apple Music", "reason": "command_failed"]
                        )
                    }
                }
            } else if SpotifyProvider.shared.isInstalled {
                playSpotify()
                return .success(
                    actionId: "media.play",
                    message: "Music playback started.",
                    data: [
                        "source": "Spotify",
                        "track": trackTitle
                    ]
                )
            } else {
                return .unavailable(
                    actionId: "media.play",
                    message: "No active media player available.",
                    data: ["source": "None"]
                )
            }
        }
    }

    func pauseActionAsync() async -> AmoraActionResult {
        checkCurrentTrack()
        let resolved = source == .none ? (preferredSource ?? .none) : source
        switch resolved {
        case .youtube:
            let (success, reason) = await sendBrowserMediaCommandAsync(.pause)
            if success {
                return .success(
                    actionId: "media.pause",
                    message: "Music playback paused.",
                    data: ["source": "YouTube"]
                )
            } else {
                let friendly = Self.friendlyControlError(reason)
                switch reason {
                case "command_cancelled":
                    return .notPermitted(
                        actionId: "media.pause",
                        message: "Action cancelled by user.",
                        data: ["source": "YouTube", "reason": "command_cancelled"]
                    )
                case "target_tab_does_not_exist", "target_tab_not_found", "target_tab_not_youtube", "no_media_target", "bridge_disconnected", "unsupported":
                    return .unavailable(
                        actionId: "media.pause",
                        message: friendly,
                        data: ["source": "YouTube", "reason": reason ?? "unknown"]
                    )
                default:
                    return .failed(
                        actionId: "media.pause",
                        message: friendly,
                        data: ["source": "YouTube", "reason": reason ?? "unknown"]
                    )
                }
            }

        case .spotify:
            guard SpotifyProvider.shared.isRunning else {
                return .unavailable(
                    actionId: "media.pause",
                    message: "Spotify is not currently running.",
                    data: ["source": "Spotify"]
                )
            }
            pauseSpotify()
            return .success(
                actionId: "media.pause",
                message: "Music playback paused.",
                data: ["source": "Spotify"]
            )

        case .appleMusic:
            guard isAppleMusicRunning else {
                return .unavailable(
                    actionId: "media.pause",
                    message: "Apple Music is not currently running.",
                    data: ["source": "Apple Music"]
                )
            }
            let (success, error) = await sendAppleMusicCommandAsync(.pause)
            if success {
                return .success(
                    actionId: "media.pause",
                    message: "Music playback paused.",
                    data: ["source": "Apple Music"]
                )
            } else {
                if error == "Action cancelled." {
                    return .notPermitted(
                        actionId: "media.pause",
                        message: "Action cancelled by user.",
                        data: ["source": "Apple Music", "reason": "command_cancelled"]
                    )
                } else if error == "Apple Music did not respond in time." {
                    return .failed(
                        actionId: "media.pause",
                        message: "Apple Music did not respond in time.",
                        data: ["source": "Apple Music", "reason": "command_timeout"]
                    )
                } else {
                    return .failed(
                        actionId: "media.pause",
                        message: error ?? "Apple Music command failed.",
                        data: ["source": "Apple Music", "reason": "command_failed"]
                    )
                }
            }

        case .none:
            if ChromeMessageBridge.shared.status == .connected, ChromeMessageBridge.shared.state != nil {
                return await pauseActionAsync()
            }
            if SpotifyProvider.shared.isRunning {
                pauseSpotify()
                return .success(
                    actionId: "media.pause",
                    message: "Music playback paused.",
                    data: ["source": "Spotify"]
                )
            } else if isAppleMusicRunning {
                let (success, error) = await sendAppleMusicCommandAsync(.pause)
                if success {
                    return .success(
                        actionId: "media.pause",
                        message: "Music playback paused.",
                        data: ["source": "Apple Music"]
                    )
                } else {
                    if error == "Action cancelled." {
                        return .notPermitted(
                            actionId: "media.pause",
                            message: "Action cancelled by user.",
                            data: ["source": "Apple Music", "reason": "command_cancelled"]
                        )
                    } else if error == "Apple Music did not respond in time." {
                        return .failed(
                            actionId: "media.pause",
                            message: "Apple Music did not respond in time.",
                            data: ["source": "Apple Music", "reason": "command_timeout"]
                        )
                    } else {
                        return .failed(
                            actionId: "media.pause",
                            message: error ?? "Apple Music command failed.",
                            data: ["source": "Apple Music", "reason": "command_failed"]
                        )
                    }
                }
            } else {
                return .unavailable(
                    actionId: "media.pause",
                    message: "No active media player to pause.",
                    data: ["source": "None"]
                )
            }
        }
    }

    static func friendlyControlError(_ reason: String?) -> String {
        switch reason {
        case "target_tab_does_not_exist", "target_tab_not_found": return "The selected tab is no longer open."
        case "target_tab_not_youtube": return "The selected tab is not playing a YouTube video."
        case "youtube_tab_unavailable", "no_media_target": return "No controllable YouTube video is available."
        case "content_script_unavailable", "content_script_injection_failed", "content_script_injection_timeout", "content_ping_timeout": return "YouTube's control script is unavailable. Try reloading the YouTube tab."
        case "content_video_unavailable", "video_unavailable": return "No video player is loaded in the YouTube tab."
        case "video_play_failed", "play_failed", "play_rejected": return "YouTube did not allow playback to start."
        case "video_pause_failed", "pause_failed": return "YouTube did not pause the video."
        case "acknowledgement_not_returned", "content_response_timeout", "worker_command_deadline_exceeded": return "Chrome did not complete the YouTube control request in time."
        case "tabs_send_message_failed": return "Chrome could not deliver the command to YouTube. Try reloading the YouTube tab."
        case "native_host_forward_failed": return "AMORA could not communicate with Chrome."
        case "content_ack_mismatch", "content_ping_ack_mismatch", "ack_mismatch": return "Chrome returned a mismatched YouTube control response."
        case "ack_malformed": return "Chrome returned an incomplete YouTube control response."
        case "target_changed": return "The selected YouTube tab changed. Please try the control again."
        case "missing_target_tab": return "AMORA could not identify the selected YouTube tab."
        case "bridge_disconnected": return "Chrome is disconnected."
        case "command_timeout": return "Chrome did not respond in time."
        case "command_cancelled": return "Action cancelled."
        case "unsupported": return "This media action is not supported here."
        default: return "Chrome could not control this video."
        }
    }
}

enum BrowserMediaBrowser: String, Equatable, Sendable {
    case safari = "Safari"
    case chrome = "Chrome"
}

struct BrowserMediaState: Equatable, Sendable {
    let browser: BrowserMediaBrowser
    let provider: MediaSource
    let title: String
    let artistOrChannel: String
    let isPlaying: Bool
    let currentTime: Double
    let duration: Double
    let url: String
    let thumbnailURL: String?
    let lastUpdated: Date
    let controlAvailable: Bool
    let capabilities: BrowserMediaCapabilities
    let tabId: Int?
    let windowId: Int?
    let isActive: Bool
    let isInBackground: Bool
    let trackedMediaTabCount: Int
    let contentScriptReady: Bool
    let hasVideo: Bool

    var hasReliableProgress: Bool { duration > 0 && currentTime >= 0 }
}

protocol BrowserMediaProviderProtocol: Sendable {
    var browser: BrowserMediaBrowser { get }
    func currentState() -> BrowserMediaState?
    func togglePlayPause()
}

/// Browser media state comes from the Chrome extension's minimal tracked-tab
/// snapshots. No page body or browsing history is collected.
@MainActor
enum BrowserMediaProvider {
    static let providers: [any BrowserMediaProviderProtocol] = [SafariYouTubeProvider(), ChromeYouTubeProvider()]

    static func currentState() -> BrowserMediaState? {
        // Browser state is accepted only from the explicit native bridge.
        return ChromeMessageBridge.shared.state
    }

    static func currentYouTubeTab() -> BrowserMediaState? { currentState() }

    static func togglePlayPause() {
        currentState().map { state in
            providers.first { $0.browser == state.browser }?.togglePlayPause()
        }
    }
}

struct SafariYouTubeProvider: BrowserMediaProviderProtocol {
    let browser: BrowserMediaBrowser = .safari

    init() {}

    func currentState() -> BrowserMediaState? {
        let script = """
        if application "Safari" is running then
            tell application "Safari"
                if (count of windows) > 0 then
                    set t to current tab of front window
                    set pageURL to URL of t
                    if pageURL contains "youtube.com/watch" or pageURL contains "youtube.com/shorts" or pageURL contains "youtu.be/" then
                        try
                            set mediaState to do JavaScript "(function(){var v=document.querySelector('video');if(!v)return '';var title=(document.querySelector('meta[name=\\\"title\\\"]')||{}).content||document.title||'';var channel=((document.querySelector('ytd-channel-name a')||{}).textContent||'').trim();return [v.paused?'0':'1',v.currentTime,isFinite(v.duration)?v.duration:0,title,channel].join(String.fromCharCode(31));})()" in t
                            return pageURL & String.fromCharCode(30) & mediaState
                        on error
                            return pageURL & String.fromCharCode(30) & ""
                        end try
                    end if
                end if
            end tell
        end if
        return ""
        """
        return BrowserMediaAppleScript.parse(script, browser: browser)
    }

    func togglePlayPause() {
        BrowserMediaAppleScript.run("""
        if application "Safari" is running then
            tell application "Safari"
                if (count of windows) > 0 then
                    do JavaScript "(function(){var v=document.querySelector('video');if(v){v.paused?v.play():v.pause();}})()" in current tab of front window
                end if
            end tell
        end if
        """)
    }
}

struct ChromeYouTubeProvider: BrowserMediaProviderProtocol {
    let browser: BrowserMediaBrowser = .chrome

    init() {}

    func currentState() -> BrowserMediaState? {
        let script = """
        if application "Google Chrome" is running then
            tell application "Google Chrome"
                if (count of windows) > 0 then
                    set t to active tab of front window
                    set pageURL to URL of t
                    if pageURL contains "youtube.com/watch" or pageURL contains "youtube.com/shorts" or pageURL contains "youtu.be/" then
                        try
                            set mediaState to execute javascript "(function(){var v=document.querySelector('video');if(!v)return '';var title=(document.querySelector('meta[name=\\\"title\\\"]')||{}).content||document.title||'';var channel=((document.querySelector('ytd-channel-name a')||{}).textContent||'').trim();return [v.paused?'0':'1',v.currentTime,isFinite(v.duration)?v.duration:0,title,channel].join(String.fromCharCode(31));})()" in t
                            return pageURL & String.fromCharCode(30) & mediaState
                        on error
                            return pageURL & String.fromCharCode(30) & ""
                        end try
                    end if
                end if
            end tell
        end if
        return ""
        """
        return BrowserMediaAppleScript.parse(script, browser: browser)
    }

    func togglePlayPause() {
        BrowserMediaAppleScript.run("""
        if application "Google Chrome" is running then
            tell application "Google Chrome"
                if (count of windows) > 0 then
                    execute javascript "(function(){var v=document.querySelector('video');if(v){v.paused?v.play():v.pause();}})()" in active tab of front window
                end if
            end tell
        end if
        """)
    }
}

enum BrowserMediaAppleScript {
    static func parse(_ source: String, browser: BrowserMediaBrowser) -> BrowserMediaState? {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source),
              let value = script.executeAndReturnError(&error).stringValue,
              !value.isEmpty else { return nil }
        let outer = value.components(separatedBy: String(UnicodeScalar(30)))
        guard outer.count == 2, isSupportedYouTubeURL(outer[0]) else { return nil }
        let fields = outer[1].components(separatedBy: String(UnicodeScalar(31)))
        guard fields.count >= 5 else { return nil }
        let title = fields[3].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return BrowserMediaState(
            browser: browser,
            provider: .youtube,
            title: title,
            artistOrChannel: fields[4].trimmingCharacters(in: .whitespacesAndNewlines),
            isPlaying: fields[0] == "1",
            currentTime: Double(fields[1]) ?? 0,
            duration: Double(fields[2]) ?? 0,
            url: outer[0],
            thumbnailURL: nil,
            lastUpdated: Date(),
            controlAvailable: false,
            capabilities: .none,
            tabId: nil,
            windowId: nil,
            isActive: true,
            isInBackground: false,
            trackedMediaTabCount: 0,
            contentScriptReady: false,
            hasVideo: true
        )
    }

    static func isSupportedYouTubeURL(_ url: String) -> Bool {
        guard let components = URLComponents(string: url),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased() else { return false }
        let path = components.path.lowercased()
        if host == "youtube.com" || host == "www.youtube.com" {
            return path == "/watch" || path.hasPrefix("/shorts/")
        }
        return host == "youtu.be" && path.count > 1
    }

    static func run(_ source: String, executor: any AmoraAppleScriptExecuting = AmoraAppleScriptExecutor.shared) {
        Task {
            _ = await executor.execute(source: source, timeout: 2.0)
        }
    }
}
