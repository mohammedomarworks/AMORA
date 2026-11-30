import Foundation
import AVFoundation
import CoreML
import Speech

@MainActor
final class HybridWakeWordEngine: AmoraWakeWordEngine {
    let engineName = "Hybrid (Core ML Acoustic + Burst-Gated VAD)"
    let wakePhrase = "AMORA / Hey Amora"
    var sensitivity: Double = 0.94
    private(set) var isListening = false
    private(set) var isPaused = false

    private var audioEngine: AVAudioEngine?
    private var pipeline: WakeWordAudioPipeline?
    private var configChangeObserver: NSObjectProtocol?
    private var routeRestartTask: Task<Void, Never>?

    private var onWakeWordDetectedHandler: (@MainActor (WakeWordDetectionResult) -> Void)?
    private var onErrorHandler: (@MainActor (Error) -> Void)?
    private var usesTestAudioStub = false
    private var lastTriggerTime: Date = .distantPast
    private var cooldownUntil: Date = .distantPast

    var isAvailable: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13
    }

    init() {}

    func start(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        stop()
        self.onWakeWordDetectedHandler = onWakeWordDetected
        self.onErrorHandler = onError
        self.usesTestAudioStub = NSClassFromString("XCTestCase") != nil

        if usesTestAudioStub {
            isListening = true
            return
        }

        try startPipeline()
    }

    func makeAudioPipeline(model: MLModel, threshold: Float) -> WakeWordAudioPipeline {
        let newPipeline = WakeWordAudioPipeline(
            model: model,
            threshold: threshold,
            rmsThreshold: 0.005,
            hangoverSeconds: 1.8,
            preRollSeconds: 0.60,
            requiredConsecutiveWindows: 2,
            cooldownSeconds: 1.5,
            strideSamples: ExperimentalWakeWordFrontend.strideSamples,
            ringBufferDurationSeconds: 5.0,
            onConfirmedTrigger: { [weak self] score, bufferedAudio in
                guard let self, self.isListening, !self.isPaused else { return }
                self.fireDetection(phrase: "AMORA", confidence: score, bufferedAudio: bufferedAudio)
            },
            onPipelineError: { [weak self] error in
                self?.onErrorHandler?(error)
            }
        )
        self.pipeline = newPipeline
        return newPipeline
    }

    private func startPipeline() throws {
        // 1. Setup Core ML model (80ms stride during active speech bursts; circular 0.60s pre-roll in standby)
        let model: MLModel
        let threshold: Float
        let selected = ProcessInfo.processInfo.environment["AMORA_COREML_MODEL"]
        if selected == "candidate08" {
            model = try Candidate08CoreMLModel.load()
            threshold = Candidate08CoreMLModel.threshold
        } else if selected != "candidate07" && (selected == "candidate09" || Candidate09CoreMLModel.isBundled) {
            model = try Candidate09CoreMLModel.load()
            threshold = Candidate09CoreMLModel.threshold
        } else {
            model = try Candidate07CoreMLModel.load()
            threshold = Candidate07CoreMLModel.threshold
        }

        let audioPipeline = makeAudioPipeline(model: model, threshold: threshold)

        // 2. Setup Audio Engine with 4096-sample buffer & non-isolated WakeWordAudioPipeline tap bridge.
        // SFSpeechRecognizer is NEVER run during silent standby to avoid pegging speechrecognitiond.
        let engine = AVAudioEngine()
        self.audioEngine = engine

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw WakeWordError.microphoneUnavailable
        }

        let sourceRate = Int(format.sampleRate.rounded())
        audioPipeline.configure(sampleRate: sourceRate)

        AudioTapBridge.installNonIsolatedTap(
            on: inputNode,
            bus: 0,
            bufferSize: 4096,
            format: format,
            handler: audioPipeline.makeTapHandler()
        )

        configChangeObserver = AudioTapBridge.installConfigurationChangeObserver(for: engine) { [weak self] in
            self?.handleAudioConfigurationChange()
        }

        engine.prepare()
        do {
            try engine.start()
            isListening = true
            isPaused = false
        } catch {
            print("[WakeWord] ERROR: HybridWakeWordEngine failed to start AVAudioEngine: \(error.localizedDescription)")
            if let observer = configChangeObserver {
                NotificationCenter.default.removeObserver(observer)
                configChangeObserver = nil
            }
            inputNode.removeTap(onBus: 0)
            self.audioEngine = nil
            self.pipeline?.stop()
            self.pipeline = nil
            throw WakeWordError.audioEngineError(error.localizedDescription)
        }
    }

    private func handleAudioConfigurationChange() {
        guard isListening, !usesTestAudioStub else { return }
        let wasPaused = isPaused

        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        pipeline?.stop()
        pipeline = nil

        routeRestartTask?.cancel()
        guard !wasPaused else { return }

        routeRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled, self.isListening, !self.isPaused else { return }
            do {
                try self.startPipeline()
            } catch {
                print("[WakeWord] ERROR: HybridWakeWordEngine failed to restart after route change: \(error.localizedDescription)")
                self.onErrorHandler?(error)
            }
        }
    }

    private func fireDetection(phrase: String, confidence: Float, bufferedAudio: [AVAudioPCMBuffer]) {
        let now = Date()
        guard now >= cooldownUntil else { return }
        guard now.timeIntervalSince(lastTriggerTime) >= 3.0 else { return }
        lastTriggerTime = now
        cooldownUntil = now.addingTimeInterval(3.0)

        onWakeWordDetectedHandler?(WakeWordDetectionResult(
            wakePhrase: phrase,
            confidence: confidence,
            timestamp: now,
            bufferedAudio: bufferedAudio
        ))

        pipeline?.resetState()
    }

    func stop() {
        routeRestartTask?.cancel()
        routeRestartTask = nil
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            // Do NOT call engine.reset() - disrupts shared CoreAudio HAL output unit and mutes Mac speakers
        }
        audioEngine = nil
        pipeline?.stop()
        pipeline = nil
        isListening = false
        isPaused = false
        onWakeWordDetectedHandler = nil
        onErrorHandler = nil
    }

    func pause() {
        guard isListening else { return }
        isPaused = true
        pipeline?.setPaused(true)
        audioEngine?.pause()
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        pipeline?.setPaused(false)
        if audioEngine == nil && !usesTestAudioStub {
            do {
                try startPipeline()
            } catch {
                print("[WakeWord] ERROR: HybridWakeWordEngine failed to restart on resume: \(error.localizedDescription)")
                onErrorHandler?(error)
            }
            return
        }
        do {
            try audioEngine?.start()
        } catch {
            print("[WakeWord] ERROR: HybridWakeWordEngine failed to resume AVAudioEngine: \(error.localizedDescription)")
            onErrorHandler?(error)
        }
    }

    func flushBuffers(cooldownSeconds: Double = 3.0) {
        cooldownUntil = Date().addingTimeInterval(cooldownSeconds)
        pipeline?.flushBuffers(cooldownSeconds: cooldownSeconds)
    }
}
