import Foundation
import AVFoundation

@MainActor
protocol AmoraWakeWordEngine: AnyObject {
    var isAvailable: Bool { get }
    var isListening: Bool { get }
    var engineName: String { get }
    var wakePhrase: String { get }
    var sensitivity: Double { get set }

    func start(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws

    func stop()
    func pause()
    func resume()
    func flushBuffers(cooldownSeconds: Double)
}

extension AmoraWakeWordEngine {
    func flushBuffers(cooldownSeconds: Double = 3.0) {}
}

// MARK: - Experimental On-Device Acoustic Heuristic for "AMORA"

@MainActor
final class NativeAcousticWakeWordEngine: AmoraWakeWordEngine {
    let engineName: String = "Native Acoustic (Experimental)"
    let wakePhrase: String = "AMORA"

    private var audioEngine: AVAudioEngine?
    // Keep enough local history for the wake phrase and the start of a longer
    // command spoken in one breath while the speech recognizer is being created.
    private let ringBuffer = RingAudioBuffer(maxDurationSeconds: 5.0)

    private(set) var isListening: Bool = false
    private var isPaused: Bool = false
    var sensitivity: Double = 0.7
    private var usesTestAudioStub = false

    private var onWakeWordDetectedHandler: (@MainActor (WakeWordDetectionResult) -> Void)?
    private var onErrorHandler: (@MainActor (Error) -> Void)?
    /// Optional read-only observer used only when the explicit experimental shadow flag is set.
    var shadowAudioBufferObserver: (@MainActor (AVAudioPCMBuffer) -> Void)?

    // Acoustic contour state machine for "A-MO-RA"
    private var recognitionState: Int = 0
    private var stateStartTime: Date = Date()
    private var lastDetectionTime: Date = .distantPast

    // VAD dynamic noise floor
    private var noiseFloor: Float = 0.015
    private var speechFramesCount: Int = 0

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
        self.isPaused = false
        self.recognitionState = 0
        self.usesTestAudioStub = NSClassFromString("XCTestCase") != nil

        // In test environments without interactive audio hardware, skip AVAudioEngine tap to prevent SIGABRT
        if usesTestAudioStub {
            isListening = true
            return
        }

        try startAudioCapture()
    }

    private func startAudioCapture() throws {
        guard audioEngine == nil else { return }

        let engine = AVAudioEngine()
        self.audioEngine = engine

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw WakeWordError.microphoneUnavailable
        }

        let tapHandler = Self.makeNonIsolatedTapHandler(ringBuffer: ringBuffer) { [weak self] copiedBuffer in
            guard let self else { return }
            self.shadowAudioBufferObserver?(copiedBuffer)
            self.processAudioBuffer(copiedBuffer)
        }
        AudioTapBridge.installNonIsolatedTap(
            on: inputNode,
            bus: 0,
            bufferSize: 1024,
            format: format,
            handler: tapHandler
        )

        engine.prepare()
        do {
            try engine.start()
            isListening = true
        } catch {
            inputNode.removeTap(onBus: 0)
            self.audioEngine = nil
            throw WakeWordError.audioEngineError(error.localizedDescription)
        }
    }

    private nonisolated static func makeNonIsolatedTapHandler(
        ringBuffer: RingAudioBuffer,
        onBuffer: @escaping @MainActor @Sendable (AVAudioPCMBuffer) -> Void
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { buffer, _ in
            guard let copy = RingAudioBuffer.copyBuffer(buffer) else { return }
            ringBuffer.appendCopied(copy)
            let box = SendablePCMBufferBox(buffer: copy)
            Task { @MainActor in
                onBuffer(box.buffer)
            }
        }
    }

    func stop() {
        stopAudioCapture()
        onWakeWordDetectedHandler = nil
        onErrorHandler = nil
        shadowAudioBufferObserver = nil
        ringBuffer.clear()
        recognitionState = 0
        usesTestAudioStub = false
    }

    private func stopAudioCapture() {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            // Do NOT call engine.reset() - disrupts shared CoreAudio HAL output unit and mutes Mac speakers
        }
        audioEngine = nil
        isListening = false
    }

    func pause() {
        isPaused = true
        stopAudioCapture()
        ringBuffer.clear()
        recognitionState = 0
    }

    func resume() {
        isPaused = false
        recognitionState = 0
        guard !isListening else { return }
        if usesTestAudioStub {
            isListening = true
            return
        }
        do {
            try startAudioCapture()
        } catch {
            onErrorHandler?(error)
        }
    }

    func flushBuffers(cooldownSeconds: Double = 3.0) {
        ringBuffer.clear()
        recognitionState = 0
        lastDetectionTime = Date()
    }

    // MARK: - Internal Acoustic Feature Analysis

    func processAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isListening, !isPaused else { return }

        // Cooldown guard (at least 1.5s between wake triggers)
        let now = Date()
        guard now.timeIntervalSince(lastDetectionTime) > 1.5 else { return }

        guard let channelData = buffer.floatChannelData?[0] else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }

        // 1. RMS Energy Calculation
        var sumSquares: Float = 0.0
        for i in 0..<frameLength {
            let s = channelData[i]
            sumSquares += s * s
        }
        let rms = sqrt(sumSquares / Float(frameLength))

        // Update noise floor slowly during silence
        if rms < noiseFloor * 1.5 {
            noiseFloor = noiseFloor * 0.95 + rms * 0.05
        }

        // VAD Silence Gate: if below speech threshold, reset contour if quiet for > 400ms
        let normalizedSensitivity = min(1.0, max(0.1, sensitivity))
        let speechThreshold = Float(0.027 - normalizedSensitivity * 0.014)
        let isSpeech = rms > max(0.008, noiseFloor * Float(2.6 - normalizedSensitivity * 1.2))
        if !isSpeech {
            if now.timeIntervalSince(stateStartTime) > 0.4 {
                recognitionState = 0
            }
            return
        }

        // 2. Frequency Band Analysis (Filterbank Approximation)
        // Band 1: Low (vowel formant F1 ~300-800Hz)
        // Band 2: Mid (nasal /m/ and approximant /r/ ~800-2200Hz)
        // Band 3: High (vocalic harmonics ~2200-4500Hz)
        var lowEnergy: Float = 0.0
        var midEnergy: Float = 0.0
        var highEnergy: Float = 0.0

        let sampleRate = Float(buffer.format.sampleRate)
        let nyquist = sampleRate / 2.0
        guard nyquist > 0 else { return }

        // Simple zero-crossing rate and spectral slope estimation
        var zeroCrossings = 0
        for i in 1..<frameLength {
            if (channelData[i] >= 0 && channelData[i - 1] < 0) || (channelData[i] < 0 && channelData[i - 1] >= 0) {
                zeroCrossings += 1
            }
            let diff = abs(channelData[i] - channelData[i - 1])
            if diff > 0.01 {
                highEnergy += diff
            } else {
                lowEnergy += abs(channelData[i])
            }
        }
        let zcr = Float(zeroCrossings) / Float(frameLength)
        midEnergy = rms * (1.0 - zcr)

        // 3. Syllabic Pattern Matching for "A-MO-RA"
        // State 0 -> 1: Onset vowel "A" (open vowel, low+mid energy with low ZCR)
        if recognitionState == 0 {
            if zcr > 0.03 && zcr < 0.28 && rms > speechThreshold {
                recognitionState = 1
                stateStartTime = now
            }
        }
        // State 1 -> 2: Nasal "MO" (energy dip in high, prominent mid/low, duration 80-350ms)
        else if recognitionState == 1 {
            let elapsed = now.timeIntervalSince(stateStartTime)
            if elapsed >= 0.07 && elapsed <= 0.45 {
                if (lowEnergy + midEnergy) > highEnergy * 0.8 && rms > speechThreshold {
                    recognitionState = 2
                    stateStartTime = now
                }
            } else if elapsed > 0.45 {
                recognitionState = 0
            }
        }
        // State 2 -> 3: Approximant + Final Vowel "RA" (transition, duration 80-450ms)
        else if recognitionState == 2 {
            let elapsed = now.timeIntervalSince(stateStartTime)
            if elapsed >= 0.08 && elapsed <= 0.50 {
                if zcr > 0.04 && rms > speechThreshold {
                    // WAKE WORD DETECTED!
                    recognitionState = 0
                    lastDetectionTime = now

                    let snapshot = ringBuffer.snapshot()
                    let result = WakeWordDetectionResult(
                        wakePhrase: "AMORA",
                        confidence: 0.88,
                        timestamp: now,
                        bufferedAudio: snapshot
                    )
                    onWakeWordDetectedHandler?(result)
                }
            } else if elapsed > 0.50 {
                recognitionState = 0
            }
        }
    }
}

// MARK: - Picovoice Porcupine Wake Word Engine Provider

@MainActor
final class PorcupineWakeWordEngine: AmoraWakeWordEngine {
    let engineName: String = "Picovoice Porcupine"
    let wakePhrase: String = "AMORA"

    var accessKey: String
    var keywordPath: String?
    var sensitivity: Double = 0.7

    private(set) var isListening: Bool = false
    private var isPaused: Bool = false

    init(accessKey: String = "", keywordPath: String? = nil) {
        self.accessKey = accessKey
        self.keywordPath = keywordPath
    }

    var isAvailable: Bool {
        false // No Porcupine SDK is linked; credentials alone do not provide detection.
    }

    func start(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        throw WakeWordError.engineNotAvailable(
            "The Porcupine runtime is not included in this build. Selecting it cannot start wake detection."
        )
    }

    func stop() {
        isListening = false
        isPaused = false
    }

    func pause() {
        isPaused = true
    }

    func resume() {
        isPaused = false
    }
}

// MARK: - Mock Wake Word Engine for Deterministic Testing

@MainActor
final class MockWakeWordEngine: AmoraWakeWordEngine {
    var engineName: String = "Mock Wake Word Engine"
    var wakePhrase: String = "AMORA"
    var sensitivity: Double = 0.7

    var isAvailable: Bool = true
    var isListening: Bool = false
    var isPaused: Bool = false

    var wasStartCalled: Bool = false
    var wasStopCalled: Bool = false
    var wasPauseCalled: Bool = false
    var wasResumeCalled: Bool = false
    var shouldThrowOnStart: Error? = nil

    var onWakeWordDetectedHandler: (@MainActor (WakeWordDetectionResult) -> Void)?
    var onErrorHandler: (@MainActor (Error) -> Void)?

    init(isAvailable: Bool = true) {
        self.isAvailable = isAvailable
    }

    func start(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        if let err = shouldThrowOnStart { throw err }
        wasStartCalled = true
        isListening = true
        isPaused = false
        self.onWakeWordDetectedHandler = onWakeWordDetected
        self.onErrorHandler = onError
    }

    func stop() {
        wasStopCalled = true
        isListening = false
        isPaused = false
    }

    func pause() {
        wasPauseCalled = true
        isPaused = true
    }

    func resume() {
        wasResumeCalled = true
        isPaused = false
    }

    func simulateWakeWordDetected(
        wakePhrase: String = "AMORA",
        confidence: Float = 0.95,
        bufferedAudio: [AVAudioPCMBuffer] = []
    ) {
        let result = WakeWordDetectionResult(
            wakePhrase: wakePhrase,
            confidence: confidence,
            timestamp: Date(),
            bufferedAudio: bufferedAudio
        )
        onWakeWordDetectedHandler?(result)
    }

    func simulateError(_ error: Error) {
        onErrorHandler?(error)
    }
}
