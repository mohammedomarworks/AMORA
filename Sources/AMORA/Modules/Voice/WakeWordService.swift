import Foundation
import Observation
import AVFoundation

@Observable @MainActor
final class WakeWordService {
    static let shared = WakeWordService()

    private(set) var state: WakeWordState = .disabled
    private(set) var lastDetectionTime: Date?
    private(set) var lastDismissalTime: Date = .distantPast
    private(set) var lastErrorMessage: String?
    private(set) var activeEngine: any AmoraWakeWordEngine

    var eventSink: any AmoraEventSinking
    var onWakeWordActivated: (@MainActor (WakeWordDetectionResult) async -> Void)?
    var presentAssistant: @MainActor () -> Void
    /// Optional hook used during Step 6 calibration live verification so saying "Hey Amora"
    /// verifies the live pipeline inside Settings without collapsing Settings or opening the Notch.
    var onLiveCalibrationVerificationDetected: (@MainActor (WakeWordDetectionResult) -> Bool)?
    private var isManuallyPaused: Bool = false
    private var wakeWordWasEnabled: Bool = false
    private var pendingRestartTask: Task<Void, Never>?
    private var shadowCoreMLEngine: ExperimentalCoreMLWakeWordEngine?
    private var manualCoreMLEngine: ExperimentalCoreMLWakeWordEngine?
    private(set) var experimentalShadowDetectionCount = 0
    private(set) var experimentalShadowLastConfidence: Float?
    private(set) var experimentalManualDetectionCount = 0
    private(set) var experimentalManualLastConfidence: Float?
    private(set) var experimentalManualDiagnostics: ExperimentalWakeWordLiveDiagnostics?
    private(set) var experimentalManualInputFormat: String?
    private(set) var experimentalManualInputDevice: String?

    var isStandby: Bool {
        if case .standby = state { return true }
        return false
    }

    var isCapturingAudio: Bool {
        state.isCapturingAudio
    }

    static func resolveDefaultEngine() -> any AmoraWakeWordEngine {
        switch WakeWordEngineMode.current {
        case .productionHeuristic:
            return NativeAcousticWakeWordEngine()
        case .coreML:
            return CoreMLAcousticWakeWordEngine()
        case .appleSpeechFallback:
            return AppleSpeechWakeWordEngine()
        case .hybrid:
            return HybridWakeWordEngine()
        }
    }

    init(
        engine: (any AmoraWakeWordEngine)? = nil,
        eventSink: any AmoraEventSinking = MacOSAmoraEventSink(),
        onWakeWordActivated: (@MainActor (WakeWordDetectionResult) async -> Void)? = nil,
        presentAssistant: (@MainActor () -> Void)? = nil
    ) {
        self.activeEngine = engine ?? Self.resolveDefaultEngine()
        self.eventSink = eventSink
        self.presentAssistant = presentAssistant ?? { WindowManager.shared.expandIsland() }
        self.onWakeWordActivated = onWakeWordActivated ?? { result in
            await VoiceCommandService.shared.startListening(
                initialBuffers: [],
                isWakeWordActivation: true
            )
        }
    }

    func configure(engine: any AmoraWakeWordEngine) {
        clearExperimentalShadowMode()
        let wasRunning = isStandby
        let shouldRestart = wasRunning || (wakeWordWasEnabled && !isManuallyPaused)
        if wasRunning {
            activeEngine.stop()
        }
        self.activeEngine = engine
        if shouldRestart {
            startIfEnabled()
        }
    }

    func reloadAndRestartEngine() {
        pendingRestartTask?.cancel()
        pendingRestartTask = nil
        let hadActiveCapture = activeEngine.isListening || isCapturingAudio
        stop()
        let newEngine = Self.resolveDefaultEngine()
        configure(engine: newEngine)
        AppState.shared.settings.setWakeWordEnabledWithoutSideEffects(true)
        UserDefaults.standard.set(true, forKey: "AMORA_wakeWordEnabled")

        if hadActiveCapture && NSClassFromString("XCTestCase") == nil {
            pendingRestartTask = Task { @MainActor [weak self] in
                // Allow macOS CoreAudio 200ms to cleanly release the previous input bus before starting a new tap.
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, !Task.isCancelled else { return }
                self.pendingRestartTask = nil
                self.startAfterReload()
            }
        } else {
            startAfterReload()
        }
    }

    private func startAfterReload() {
        startIfEnabled()
        let threshold = PersonalVoiceCalibrationService.cachedCalibratedThreshold ?? 0.88
        let mode = WakeWordEngineMode.current.rawValue
        if isStandby {
            if VoiceDebugLog.isEnabled {
                print("[WakeWord] Active & Listening (threshold=\(String(format: "%.2f", threshold)), mode=\(mode))")
            }
        } else {
            print("[WakeWord] ERROR: WakeWordService failed to reach standby after reload (state=\(state), error=\(lastErrorMessage ?? "none"))")
        }
    }

    func start() {
        startIfEnabled()
        if VoiceDebugLog.isEnabled {
            let threshold = PersonalVoiceCalibrationService.cachedCalibratedThreshold ?? 0.88
            let mode = WakeWordEngineMode.current.rawValue
            print("[WakeWord] Active & Listening (threshold=\(String(format: "%.2f", threshold)), mode=\(mode))")
        }
    }

    func startIfEnabled() {
        let settings = AppState.shared.settings
        wakeWordWasEnabled = settings.wakeWordEnabled
        guard settings.wakeWordEnabled else {
            stop()
            return
        }

        guard !isManuallyPaused else {
            state = .paused
            return
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        guard micStatus == .authorized else {
            if micStatus == .denied {
                state = .unauthorized(description: "Microphone permission is denied. Enable access in System Settings > Privacy & Security > Microphone.")
            } else if micStatus == .restricted {
                state = .unauthorized(description: "Microphone access is restricted on this Mac.")
            } else {
                state = .unauthorized(description: "Microphone permission required for hands-free wake word.")
            }
            return
        }

        guard activeEngine.isAvailable else {
            state = .unavailable(reason: "\(activeEngine.engineName) is currently unavailable.")
            return
        }

        activeEngine.sensitivity = settings.wakeWordSensitivity

        do {
            try activeEngine.start(
                onWakeWordDetected: { [weak self] result in
                    self?.handleWakeWordDetected(result)
                },
                onError: { [weak self] error in
                    self?.handleError(error)
                }
            )
            guard activeEngine.isListening else {
                let reason = "\(activeEngine.engineName) returned without starting microphone capture."
                print("[WakeWord] ERROR: \(reason)")
                activeEngine.stop()
                state = .unavailable(reason: reason)
                lastErrorMessage = reason
                return
            }
            configureExperimentalShadowModeIfRequested()
            state = .standby(engineName: activeEngine.engineName)
            lastErrorMessage = nil
        } catch {
            print("[WakeWord] ERROR: engine.start() failed for '\(activeEngine.engineName)': \(error.localizedDescription)")
            activeEngine.stop()
            state = .failed(message: error.localizedDescription)
            lastErrorMessage = error.localizedDescription
            eventSink.emit(.aiFailed)
        }
    }

    func stop() {
        pendingRestartTask?.cancel()
        pendingRestartTask = nil
        clearExperimentalShadowMode()
        stopExperimentalManualMicrophoneTest()
        activeEngine.stop()
        state = .disabled
        isManuallyPaused = false
        wakeWordWasEnabled = false
    }

    func pause() {
        isManuallyPaused = true
        activeEngine.pause()
        state = .paused
    }

    func resume() {
        isManuallyPaused = false
        if AppState.shared.settings.wakeWordEnabled {
            activeEngine.resume()
            if activeEngine.isListening {
                state = .standby(engineName: activeEngine.engineName)
            } else {
                startIfEnabled()
            }
        } else {
            state = .disabled
        }
    }

    /// Fully stops the wake word engine's microphone tap before a voice command session starts.
    func prepareForVoiceCommandSession() {
        state = .activeVoiceSession
        activeEngine.stop()
    }

    func handleWakeWordDetected(_ result: WakeWordDetectionResult) {
        guard isStandby else { return }
        if let calibrationHook = onLiveCalibrationVerificationDetected, calibrationHook(result) {
            SoundService.shared.play(.wakeChime)
            activeEngine.flushBuffers(cooldownSeconds: 2.0)
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastDismissalTime) >= 3.0 else { return }
        lastDetectionTime = result.timestamp
        state = .detecting(timestamp: result.timestamp)

        // Subtle Siri-like activation chime
        SoundService.shared.play(.wakeChime)

        // Reveal the existing island window before handing audio to speech recognition.
        // The default uses WindowManager's existing presentation path.
        presentAssistant()
        IslandNavigationModel.shared.navigateTo(.aiTalk)
        AppState.shared.stateManager.transition(to: .listening)
        AMORARobot.shared.updateExpression(for: .listening)

        // a) Fully stop the wake engine so inputNode.removeTap(onBus: 0) and audioEngine.stop() complete FIRST
        activeEngine.pause()
        activeEngine.stop()
        state = .activeVoiceSession

        Task { @MainActor [weak self] in
            guard let self else { return }
            // b) Wait a clean 120ms async handoff delay after stopping wake tap before calling startListening
            try? await Task.sleep(nanoseconds: 120_000_000)

            // c) Do NOT append raw initialBuffers from wake engine to prevent format/timestamp discontinuities
            if let onWakeWordActivated = self.onWakeWordActivated {
                await onWakeWordActivated(result)
            } else {
                await VoiceCommandService.shared.startListening(
                    initialBuffers: [],
                    isWakeWordActivation: true
                )
            }
        }
    }

    func handleNotchDismissed(cooldownSeconds: Double = 3.0) {
        lastDismissalTime = Date()
        activeEngine.flushBuffers(cooldownSeconds: cooldownSeconds)
    }

    func notifyVoiceSessionEnded() {
        activeEngine.flushBuffers(cooldownSeconds: 3.0)
        guard AppState.shared.settings.wakeWordEnabled, !isManuallyPaused else {
            if isManuallyPaused {
                state = .paused
            } else {
                state = .disabled
            }
            return
        }

        activeEngine.resume()
        if activeEngine.isListening {
            state = .standby(engineName: activeEngine.engineName)
        } else {
            startIfEnabled()
        }
    }

    func handleError(_ error: Error) {
        activeEngine.stop()
        state = .failed(message: error.localizedDescription)
        lastErrorMessage = error.localizedDescription
        eventSink.emit(.aiFailed)
    }

    func updateSensitivity(_ sensitivity: Double) {
        activeEngine.sensitivity = sensitivity
    }

    /// Starts an explicit diagnostic-only microphone capture. Detection events are
    /// counted in memory and never passed to handleWakeWordDetected or voice actions.
    /// The caller must set AMORA_EXPERIMENTAL_WAKEWORD_MODE=manualMicrophone (or the
    /// equivalent UserDefaults key); normal app startup never enables this path.
    @discardableResult
    func startExperimentalManualMicrophoneTest() -> Bool {
        guard ExperimentalWakeWordMode.configured == .manualMicrophone else {
            lastErrorMessage = "Manual microphone mode is not enabled for this process."
            return false
        }
        guard !activeEngine.isListening, manualCoreMLEngine == nil else {
            lastErrorMessage = "Stop the existing wake-word engine before starting the manual microphone test."
            return false
        }
        let microphoneAuthorization = AVCaptureDevice.authorizationStatus(for: .audio)
        guard microphoneAuthorization == .authorized else {
            lastErrorMessage = "AMORA microphone permission is not authorized (status \(microphoneAuthorization.rawValue))."
            return false
        }
        experimentalManualDiagnostics = nil
        experimentalManualInputFormat = nil
        experimentalManualInputDevice = nil
        experimentalManualDetectionCount = 0
        experimentalManualLastConfidence = nil
        do {
            let engine = ExperimentalCoreMLWakeWordEngine()
            try engine.start(onWakeWordDetected: { [weak self] result in
                self?.experimentalManualDetectionCount += 1
                self?.experimentalManualLastConfidence = result.confidence
            }, onError: { [weak self] error in
                self?.lastErrorMessage = error.localizedDescription
            })
            manualCoreMLEngine = engine
            experimentalManualInputFormat = engine.inputFormatDescription
            experimentalManualInputDevice = engine.inputDeviceDescription
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func stopExperimentalManualMicrophoneTest() {
        if let manualCoreMLEngine {
            experimentalManualDiagnostics = manualCoreMLEngine.stopWithDiagnostics()
        }
        manualCoreMLEngine = nil
        experimentalManualInputDevice = nil
    }

    #if DEBUG
    @discardableResult
    func markExperimentalManualTest(kind: String, phase: String) -> String {
        guard let engine = manualCoreMLEngine else { return "marker unavailable: manual microphone test is not active" }
        return engine.markDiagnostic(kind: kind, phase: phase)
    }

    func liveExperimentalManualDiagnostics(includeMarkerDetails: Bool = false) -> ExperimentalWakeWordLiveDiagnostics? {
        manualCoreMLEngine?.liveDiagnostics(includeMarkerDetails: includeMarkerDetails)
    }
    #endif

    private func configureExperimentalShadowModeIfRequested() {
        guard ExperimentalWakeWordMode.configured == .shadow,
              let native = activeEngine as? NativeAcousticWakeWordEngine else { return }
        do {
            let shadow = ExperimentalCoreMLWakeWordEngine()
            try shadow.prepareShadowMode { [weak self] trigger in
                self?.experimentalShadowDetectionCount += 1
                self?.experimentalShadowLastConfidence = trigger.score
            }
            native.shadowAudioBufferObserver = { [weak shadow] buffer in shadow?.consumeShadowBuffer(buffer) }
            shadowCoreMLEngine = shadow
        } catch {
            lastErrorMessage = "Experimental shadow model unavailable: \(error.localizedDescription)"
        }
    }

    private func clearExperimentalShadowMode() {
        (activeEngine as? NativeAcousticWakeWordEngine)?.shadowAudioBufferObserver = nil
        shadowCoreMLEngine?.stop()
        shadowCoreMLEngine = nil
    }
}
