import AVFoundation
import CoreML
import Foundation
@preconcurrency import Speech

/// Sendable snapshot of an `SFSpeechRecognitionTask` callback payload so speech results
/// can be safely hopped to `@MainActor` from non-isolated Speech framework queues.
struct SpeechRecognitionCallbackPayload: Sendable {
    let transcript: String?
    let isFinal: Bool
    let errorMessage: String?
    let errorDomain: String?
    let errorCode: Int?
    let rawError: (any Error)?

    nonisolated init(result: SFSpeechRecognitionResult?, error: (any Error)?) {
        self.transcript = result?.bestTranscription.formattedString
        self.isFinal = result?.isFinal ?? false
        self.rawError = error
        if let nsError = error as NSError? {
            self.errorMessage = nsError.localizedDescription
            self.errorDomain = nsError.domain
            self.errorCode = nsError.code
        } else {
            self.errorMessage = nil
            self.errorDomain = nil
            self.errorCode = nil
        }
    }
}

/// Thread-safe transfer wrapper for freshly copied `AVAudioPCMBuffer` values handed to `@MainActor`.
struct SendablePCMBufferBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// Thread-safe transfer wrapper for freshly snapshotted `[AVAudioPCMBuffer]` arrays handed to `@MainActor`.
struct SendablePCMBufferArrayBox: @unchecked Sendable {
    let buffers: [AVAudioPCMBuffer]
}

/// Non-isolated bridge helpers for installing `AVAudioEngine` taps and `SFSpeechRecognizer` tasks
/// without inheriting `@MainActor` isolation from caller contexts in Swift 6.
enum AudioTapBridge {
    nonisolated static func installNonIsolatedTap(
        on inputNode: AVAudioInputNode,
        bus: AVAudioNodeBus = 0,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        inputNode.removeTap(onBus: bus)
        inputNode.installTap(onBus: bus, bufferSize: bufferSize, format: format) { buffer, when in
            handler(buffer, when)
        }
    }

    nonisolated static func startNonIsolatedRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechRecognitionRequest,
        onUpdate: @escaping @MainActor @Sendable (SpeechRecognitionCallbackPayload) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let payload = SpeechRecognitionCallbackPayload(result: result, error: error)
            Task { @MainActor in
                onUpdate(payload)
            }
        }
    }

    nonisolated static func startNonIsolatedFinalTranscriptionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechRecognitionRequest,
        timeoutSeconds: Double = 1.8,
        completion: @escaping @Sendable (String?) -> Void
    ) {
        final class TranscriptionStateBox: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var latestPartial: String?
            var task: SFSpeechRecognitionTask?
        }

        let state = TranscriptionStateBox()

        let completeOnce: @Sendable (String?) -> Void = { text in
            state.lock.lock()
            let shouldComplete = !state.finished
            if shouldComplete { state.finished = true }
            let runningTask = state.task
            state.task = nil
            state.lock.unlock()
            guard shouldComplete else { return }
            runningTask?.cancel()
            completion(text)
        }

        let createdTask = recognizer.recognitionTask(with: request) { result, error in
            if let transcript = result?.bestTranscription.formattedString {
                state.lock.lock()
                state.latestPartial = transcript
                state.lock.unlock()
            }
            let isFinal = result?.isFinal == true
            guard isFinal || error != nil else { return }
            let text = result?.bestTranscription.formattedString.lowercased()
            completeOnce(text)
        }

        state.lock.lock()
        if state.finished {
            state.lock.unlock()
            createdTask.cancel()
        } else {
            state.task = createdTask
            state.lock.unlock()
        }

        let timeoutNanos = UInt64(max(0.2, timeoutSeconds) * 1_000_000_000)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .nanoseconds(Int(timeoutNanos))) {
            state.lock.lock()
            let fallback = state.latestPartial?.lowercased()
            state.lock.unlock()
            completeOnce(fallback)
        }
    }

    /// Registers an `.AVAudioEngineConfigurationChange` observer off `@MainActor` so CoreAudio
    /// route-change notifications hop safely onto `@MainActor` without Swift 6 isolation traps.
    nonisolated static func installConfigurationChangeObserver(
        for engine: AVAudioEngine,
        onChange: @escaping @MainActor @Sendable () -> Void
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            Task { @MainActor in
                onChange()
            }
        }
    }
}

/// Opt-in voice diagnostics logger (`AMORA_VOICE_DEBUG=1`); high-frequency traces stay quiet
/// in release/default runs while genuine `[WakeWord] ERROR:` logs remain visible.
enum VoiceDebugLog {
    nonisolated static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["AMORA_VOICE_DEBUG"] == "1"
    }

    nonisolated static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        print(message())
    }
}

/// Dedicated non-`@MainActor` real-time audio worker for Core ML / Hybrid wake-word detection.
/// Owns `StandbyAcousticGate`, `RingAudioBuffer`, and `ExperimentalCoreMLStreamingProcessor`
/// synchronized by a private serial DSP queue (`com.amora.wakeword.dsp`), keeping all
/// CoreAudio tap callbacks completely off `@MainActor`.
final class WakeWordAudioPipeline: @unchecked Sendable {
    private let dspQueue = DispatchQueue(label: "com.amora.wakeword.dsp", qos: .userInteractive)
    private let acousticGate: StandbyAcousticGate
    private let ringBuffer: RingAudioBuffer
    private let processor: ExperimentalCoreMLStreamingProcessor
    private let stateLock = NSLock()
    private var isStopped = false
    private var isPaused = false

    nonisolated init(
        model: MLModel,
        threshold: Float,
        rmsThreshold: Float = 0.005,
        hangoverSeconds: TimeInterval = 1.8,
        preRollSeconds: TimeInterval = 0.60,
        requiredConsecutiveWindows: Int = 2,
        cooldownSeconds: Double = 1.5,
        strideSamples: Int = ExperimentalWakeWordFrontend.strideSamples,
        ringBufferDurationSeconds: Double = 5.0,
        onConfirmedTrigger: @escaping @MainActor @Sendable (Float, [AVAudioPCMBuffer]) -> Void,
        onPipelineError: @escaping @MainActor @Sendable (Error) -> Void
    ) {
        let ring = RingAudioBuffer(maxDurationSeconds: ringBufferDurationSeconds)
        self.ringBuffer = ring
        self.acousticGate = StandbyAcousticGate(
            rmsThreshold: rmsThreshold,
            hangoverSeconds: hangoverSeconds,
            preRollSeconds: preRollSeconds
        )
        self.processor = ExperimentalCoreMLStreamingProcessor(
            model: model,
            threshold: threshold,
            requiredConsecutiveWindows: requiredConsecutiveWindows,
            cooldownSeconds: cooldownSeconds,
            strideSamples: strideSamples,
            onTrigger: { trigger in
                let box = SendablePCMBufferArrayBox(buffers: ring.snapshot())
                let score = trigger.score
                Task { @MainActor in
                    onConfirmedTrigger(score, box.buffers)
                }
            },
            onError: { errorMsg in
                let error = WakeWordError.audioEngineError(errorMsg)
                Task { @MainActor in
                    onPipelineError(error)
                }
            }
        )
    }

    nonisolated func configure(sampleRate: Int) {
        acousticGate.reset()
        acousticGate.configure(sampleRate: sampleRate)
    }

    /// Returns a genuinely non-`@MainActor` `@Sendable` tap block safe to run on CoreAudio's real-time thread.
    nonisolated func makeTapHandler() -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { [weak self] buffer, when in
            self?.processTapBuffer(buffer, sampleTime: when.isSampleTimeValid ? when.sampleTime : nil)
        }
    }

    nonisolated func processTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        sampleTime: Int64?,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        guard !isInactive() else { return }

        let (decision, activeSamples) = acousticGate.process(buffer: buffer, now: now)
        if decision.justEnteredSilence {
            dspQueue.async { [weak self] in
                guard let self, !self.isInactive() else { return }
                self.processor.endSpeechBurst()
            }
            return
        }
        guard decision.shouldProcess else {
            // Silent standby: circular pre-roll updated in-place, zero allocations, zero Core ML work
            return
        }

        let bufferBox = RingAudioBuffer.copyBuffer(buffer).map(SendablePCMBufferBox.init)
        let bufferRate = Int(buffer.format.sampleRate.rounded())

        dspQueue.async { [weak self] in
            guard let self, !self.isInactive() else { return }
            if let bufferCopy = bufferBox?.buffer {
                self.ringBuffer.appendCopied(bufferCopy)
            }
            guard let samples = activeSamples ?? (bufferBox.flatMap { try? ExperimentalPCMConverter.monoSamples(from: $0.buffer) }),
                  !samples.isEmpty else {
                return
            }

            if decision.justWokeUp {
                self.processor.beginSpeechBurst(gateRMS: decision.rms, preRollSamples: decision.preRollSamples.count)
                if !decision.preRollSamples.isEmpty {
                    let preRollTime = sampleTime.map { $0 - Int64(decision.preRollSamples.count) }
                    self.processor.append(
                        decision.preRollSamples,
                        sourceRate: sourceRateOrDefault(bufferRate),
                        sampleTime: preRollTime,
                        channels: nil
                    )
                }
            }

            let measurement = bufferBox.map { ExperimentalPCMConverter.measurement(from: $0.buffer, mono: samples) }
            self.processor.append(
                samples,
                sourceRate: sourceRateOrDefault(bufferRate),
                sampleTime: sampleTime,
                channels: measurement
            )
        }
    }

    private nonisolated func sourceRateOrDefault(_ rate: Int) -> Int {
        rate > 0 ? rate : 16_000
    }

    nonisolated func setPaused(_ paused: Bool) {
        stateLock.lock()
        isPaused = paused
        stateLock.unlock()
        if paused {
            resetState()
        }
    }

    nonisolated func resetState() {
        acousticGate.reset()
        dspQueue.async { [weak self] in
            self?.processor.reset()
        }
    }

    nonisolated func flushBuffers(cooldownSeconds: Double = 3.0) {
        ringBuffer.clear()
        acousticGate.reset()
        dspQueue.async { [weak self] in
            self?.processor.flushBuffers(cooldownSeconds: cooldownSeconds)
        }
    }

    nonisolated func stop() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
        acousticGate.reset()
        ringBuffer.clear()
        dspQueue.sync {
            processor.reset()
        }
    }

    nonisolated func diagnosticSnapshot() -> ExperimentalWakeWordLiveDiagnostics {
        dspQueue.sync {
            processor.diagnosticSnapshot()
        }
    }

    private nonisolated func isInactive() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStopped || isPaused
    }
}

/// Non-isolated speech request relay so CoreAudio tap callbacks can append audio buffers
/// to the active `SFSpeechAudioBufferRecognitionRequest` without accessing `@MainActor` properties.
final class SpeechRequestRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private let limiter: AudioCallbackRateLimiter

    nonisolated init(limiter: AudioCallbackRateLimiter) {
        self.limiter = limiter
    }

    nonisolated func setRequest(_ newRequest: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        request = newRequest
        lock.unlock()
    }

    nonisolated func makeTapHandler(
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock()
            let activeRequest = self.request
            self.lock.unlock()

            activeRequest?.append(buffer)

            guard self.limiter.shouldEmit() else { return }
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            let rms = ExperimentalWakeWordFrontend.fastRMS(channelData, count: frameLength)
            let level = min(1.0, max(0.0, rms * 4.5))
            Task { @MainActor in
                onAudioLevel(level)
            }
        }
    }
}

/// Non-isolated tap relay for `AppleSpeechWakeWordEngine`, keeping `StandbyAcousticGate`,
/// `RingAudioBuffer`, and `SFSpeechAudioBufferRecognitionRequest` off `@MainActor`.
final class AppleSpeechWakeTapRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let gate: StandbyAcousticGate
    private let ringBuffer: RingAudioBuffer
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recentRMSValue: Float = 0.0
    private var lastSpeechDate: Date = .distantPast

    nonisolated init(gate: StandbyAcousticGate, ringBuffer: RingAudioBuffer) {
        self.gate = gate
        self.ringBuffer = ringBuffer
    }

    nonisolated func setRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        recognitionRequest = request
        lock.unlock()
    }

    nonisolated func recentSpeechMetrics() -> (rms: Float, lastSpeechTime: Date) {
        lock.lock()
        defer { lock.unlock() }
        return (recentRMSValue, lastSpeechDate)
    }

    nonisolated func resetMetrics() {
        lock.lock()
        recentRMSValue = 0.0
        lastSpeechDate = .distantPast
        lock.unlock()
    }

    nonisolated func makeTapHandler(
        onEnterSilence: @escaping @MainActor @Sendable () -> Void,
        onStartRecognition: @escaping @MainActor @Sendable () -> Void
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { [weak self] buffer, _ in
            guard let self else { return }
            let rms: Float
            if let channelData = buffer.floatChannelData?[0] {
                rms = ExperimentalWakeWordFrontend.fastRMS(channelData, count: Int(buffer.frameLength))
            } else {
                rms = 0.0
            }

            let decision = self.gate.evaluate(rms: rms)
            if decision.justEnteredSilence {
                Task { @MainActor in
                    onEnterSilence()
                }
                return
            }
            guard decision.shouldProcess else { return }

            self.ringBuffer.append(buffer)

            self.lock.lock()
            let activeRequest = self.recognitionRequest
            self.recentRMSValue = rms
            if rms >= 0.006 {
                self.lastSpeechDate = Date()
            }
            self.lock.unlock()

            if let activeRequest {
                activeRequest.append(buffer)
            } else if rms >= 0.008 {
                Task { @MainActor in
                    onStartRecognition()
                }
            }
        }
    }
}

/// Non-isolated calibration capture worker that collects microphone frames off `@MainActor`
/// (with a 0.35s pre-roll so soft "A-" onsets are preserved) and dispatches throttled UI
/// audio-level / onset notifications to `@MainActor`.
final class CalibrationStepCaptureRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let limiter = AudioCallbackRateLimiter(maxHz: 16.0)
    private let preRollCapacity: Int
    private var preRollRing: [Float]
    private var preRollWriteIndex = 0
    private var preRollCount = 0
    private var capturedSamples: [Float] = []
    private var voiceOnsetDetected = false
    private var speechStartTime = Date.distantPast
    private var lastVoiceSampleTime = Date.distantPast
    private var stepFinished = false
    private var isCancelled = false

    nonisolated init(sampleRate: Int = 48_000) {
        let cap = max(1, Int((0.35 * Double(max(8_000, sampleRate))).rounded()))
        self.preRollCapacity = cap
        self.preRollRing = [Float](repeating: 0, count: cap)
    }

    nonisolated var isStepFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stepFinished
    }

    nonisolated func cancel() {
        lock.lock()
        isCancelled = true
        lock.unlock()
    }

    nonisolated func takeCapturedSamples() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return capturedSamples
    }

    nonisolated func makeTapHandler(
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onVoiceOnset: @escaping @MainActor @Sendable (Float) -> Void
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { [weak self] buffer, _ in
            guard let self else { return }
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }

            let rms = ExperimentalWakeWordFrontend.fastRMS(channelData, count: frames)
            let level = min(1.0, max(0.0, rms * 5.0))
            let shouldEmitUI = self.limiter.shouldEmit()

            self.lock.lock()
            if self.isCancelled || self.stepFinished {
                self.lock.unlock()
                return
            }

            var becameRecording = false
            if !self.voiceOnsetDetected {
                if rms >= 0.006 {
                    self.voiceOnsetDetected = true
                    let now = Date()
                    self.speechStartTime = now
                    self.lastVoiceSampleTime = now
                    // Drain 0.35s circular pre-roll so soft "A-" onset is captured intact
                    if self.preRollCount > 0 {
                        let startIdx = (self.preRollWriteIndex - self.preRollCount + self.preRollCapacity) % self.preRollCapacity
                        for i in 0..<self.preRollCount {
                            self.capturedSamples.append(self.preRollRing[(startIdx + i) % self.preRollCapacity])
                        }
                        self.preRollCount = 0
                        self.preRollWriteIndex = 0
                    }
                    self.capturedSamples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: frames))
                    becameRecording = true
                } else {
                    for i in 0..<frames {
                        self.preRollRing[self.preRollWriteIndex] = channelData[i]
                        self.preRollWriteIndex = (self.preRollWriteIndex + 1) % self.preRollCapacity
                        self.preRollCount = min(self.preRollCapacity, self.preRollCount + 1)
                    }
                }
            } else {
                self.capturedSamples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: frames))
                if rms >= 0.005 {
                    self.lastVoiceSampleTime = Date()
                }
                let now = Date()
                let utteranceDuration = now.timeIntervalSince(self.speechStartTime)
                let trailingSilence = now.timeIntervalSince(self.lastVoiceSampleTime)
                if (trailingSilence >= 0.50 && utteranceDuration >= 0.65) || utteranceDuration >= 2.60 {
                    self.stepFinished = true
                }
            }
            self.lock.unlock()

            if shouldEmitUI || becameRecording {
                Task { @MainActor in
                    if shouldEmitUI {
                        onAudioLevel(level)
                    }
                    if becameRecording {
                        onVoiceOnset(level)
                    }
                }
            }
        }
    }
}
