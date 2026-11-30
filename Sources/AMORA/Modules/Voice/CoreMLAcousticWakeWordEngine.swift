import Foundation
import AVFoundation
import CoreML

@MainActor
final class CoreMLAcousticWakeWordEngine: AmoraWakeWordEngine {
    let engineName: String
    let wakePhrase = "AMORA"
    var sensitivity: Double = 0.94
    private(set) var isListening = false
    private(set) var isPaused = false

    private var captureEngine: AVAudioEngine?
    private var pipeline: WakeWordAudioPipeline?
    private var configChangeObserver: NSObjectProtocol?
    private var routeRestartTask: Task<Void, Never>?
    private var onWakeWordDetected: (@MainActor (WakeWordDetectionResult) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?
    private var usesTestAudioStub = false
    private var lastTriggerTime: Date = .distantPast
    private var cooldownUntil: Date = .distantPast

    var isAvailable: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13
    }

    init(useCandidate08: Bool = false) {
        if useCandidate08 || ProcessInfo.processInfo.environment["AMORA_COREML_MODEL"] == "candidate08" {
            self.engineName = "Core ML Acoustic (Candidate-08 Clean Cohort)"
        } else {
            self.engineName = "Core ML Acoustic (Candidate-07 Holdout Champion)"
        }
    }

    func start(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        stop()
        self.onWakeWordDetected = onWakeWordDetected
        self.onError = onError
        self.usesTestAudioStub = NSClassFromString("XCTestCase") != nil

        if usesTestAudioStub {
            isListening = true
            return
        }

        try startPipeline()
    }

    private func startPipeline() throws {
        let model: MLModel
        let threshold: Float
        if engineName.contains("Candidate-08") {
            model = try Candidate08CoreMLModel.load()
            threshold = Candidate08CoreMLModel.threshold
        } else {
            model = try Candidate07CoreMLModel.load()
            threshold = Candidate07CoreMLModel.threshold
        }

        let audioPipeline = WakeWordAudioPipeline(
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
                self.fireDetection(confidence: score, bufferedAudio: bufferedAudio)
            },
            onPipelineError: { [weak self] error in
                self?.onError?(error)
            }
        )
        self.pipeline = audioPipeline

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw WakeWordError.microphoneUnavailable
        }

        audioPipeline.configure(sampleRate: Int(format.sampleRate.rounded()))
        AudioTapBridge.installNonIsolatedTap(
            on: input,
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
            self.captureEngine = engine
            self.isListening = true
            self.isPaused = false
        } catch {
            print("[WakeWord] ERROR: CoreMLAcousticWakeWordEngine failed to start AVAudioEngine: \(error.localizedDescription)")
            if let observer = configChangeObserver {
                NotificationCenter.default.removeObserver(observer)
                configChangeObserver = nil
            }
            input.removeTap(onBus: 0)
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
        if let engine = captureEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        captureEngine = nil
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
                print("[WakeWord] ERROR: CoreMLAcousticWakeWordEngine failed to restart after route change: \(error.localizedDescription)")
                self.onError?(error)
            }
        }
    }

    private func fireDetection(confidence: Float, bufferedAudio: [AVAudioPCMBuffer]) {
        let now = Date()
        guard now >= cooldownUntil else { return }
        guard now.timeIntervalSince(lastTriggerTime) >= 3.0 else { return }
        lastTriggerTime = now
        cooldownUntil = now.addingTimeInterval(3.0)

        onWakeWordDetected?(WakeWordDetectionResult(
            wakePhrase: "AMORA",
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
        if let captureEngine {
            captureEngine.inputNode.removeTap(onBus: 0)
            captureEngine.stop()
            // Do NOT call captureEngine.reset() - disrupts shared CoreAudio HAL output unit and mutes Mac speakers
        }
        self.captureEngine = nil
        self.pipeline?.stop()
        self.pipeline = nil
        self.isListening = false
        self.isPaused = false
        self.onWakeWordDetected = nil
        self.onError = nil
    }

    func pause() {
        guard isListening else { return }
        isPaused = true
        captureEngine?.pause()
        pipeline?.setPaused(true)
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        pipeline?.setPaused(false)
        if captureEngine == nil && !usesTestAudioStub {
            do {
                try startPipeline()
            } catch {
                print("[WakeWord] ERROR: CoreMLAcousticWakeWordEngine failed to restart on resume: \(error.localizedDescription)")
                onError?(error)
            }
            return
        }
        do {
            try captureEngine?.start()
        } catch {
            print("[WakeWord] ERROR: CoreMLAcousticWakeWordEngine failed to resume AVAudioEngine: \(error.localizedDescription)")
            onError?(error)
        }
    }

    func flushBuffers(cooldownSeconds: Double = 3.0) {
        cooldownUntil = Date().addingTimeInterval(cooldownSeconds)
        pipeline?.flushBuffers(cooldownSeconds: cooldownSeconds)
    }
}
