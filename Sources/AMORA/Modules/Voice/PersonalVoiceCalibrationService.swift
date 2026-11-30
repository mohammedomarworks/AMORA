import Foundation
import Observation
import AVFoundation
import CoreML
import Accelerate
import Speech

/// Prompts used during Siri-style "My Voice" personal speaker calibration.
public enum PersonalVoicePrompt: Int, CaseIterable, Sendable {
    case prompt1 = 1
    case prompt2 = 2
    case prompt3 = 3
    case prompt4 = 4
    case prompt5 = 5

    public var title: String {
        "Sample \(rawValue) of 5"
    }

    public var instructions: String {
        switch self {
        case .prompt1: return "Normal voice"
        case .prompt2: return "Normal voice"
        case .prompt3: return "Relaxed desk distance"
        case .prompt4: return "Natural pace"
        case .prompt5: return "Clear tone"
        }
    }

    public var expectedPhrase: String {
        switch self {
        case .prompt1, .prompt3, .prompt5:
            return "Amora"
        case .prompt2, .prompt4:
            return "Hey Amora"
        }
    }
}

public struct CalibrationQualityMetrics: Equatable, Sendable {
    public let peakRMS: Float
    public let peakAmplitude: Float
    public let voicedDurationMs: Double

    public init(peakRMS: Float, peakAmplitude: Float, voicedDurationMs: Double) {
        self.peakRMS = peakRMS
        self.peakAmplitude = peakAmplitude
        self.voicedDurationMs = voicedDurationMs
    }
}

public enum CalibrationValidationResult: Equatable, Sendable {
    case accepted(normalizedTranscript: String, coreMLScore: Float)
    case rejected(reason: String)
}

/// State of the personal voice calibration flow.
public enum PersonalVoiceCalibrationState: Equatable, Sendable {
    case idle
    case waitingForUser(prompt: PersonalVoicePrompt)
    case recording(prompt: PersonalVoicePrompt, audioLevel: Float)
    case processing(prompt: PersonalVoicePrompt)
    case promptCompleted(prompt: PersonalVoicePrompt, score: Float)
    case liveVerification
    case completed(adaptedThreshold: Float, meanScore: Float, promptScores: [Float])
    case failed(reason: String)
}

/// Manages Siri-style "My Voice" personal speaker enrollment.
/// Records 5 verified live samples ("Amora", "Hey Amora"), validates audio quality and exact
/// spoken phrase via offline ASR + Core ML cross-check, extracts 5 DTW templates + a 13-MFCC
/// speaker voiceprint + self-consistent thresholds, and runs a Step 6 live check.
@Observable @MainActor
public final class PersonalVoiceCalibrationService: ObservableObject {
    public static let shared = PersonalVoiceCalibrationService()

    // MARK: - Published Properties for Interactive UI
    public private(set) var isCalibrating: Bool = false
    public private(set) var currentStepIndex: Int = 0
    public private(set) var currentPromptText: String = PersonalVoicePrompt.prompt1.expectedPhrase
    public private(set) var currentPromptInstructions: String = PersonalVoicePrompt.prompt1.instructions
    public private(set) var liveAudioLevel: Float = 0.0
    public private(set) var stepStatus: String = "Ready"
    public private(set) var errorMessage: String? = nil
    public private(set) var rejectionReason: String? = nil
    public private(set) var rejectionCount: Int = 0
    public private(set) var isLiveVerifying: Bool = false
    public private(set) var liveVerified: Bool = false
    public private(set) var liveVerificationMessage: String? = nil

    // State & Sample History
    public private(set) var state: PersonalVoiceCalibrationState = .idle
    public private(set) var promptScores: [Float] = []
    public private(set) var promptEmbeddings: [[Float]] = []
    public private(set) var promptTemplates: [[[Float]]] = []
    public private(set) var promptVoiceprints: [SpeakerVoiceprint] = []
    public private(set) var learnedTranscripts: [String] = []

    // Hardware & Tasks
    private var audioEngine: AVAudioEngine?
    private var activeStepRelay: CalibrationStepCaptureRelay?
    private var calibrationTask: Task<Void, Never>?
    private var pendingWakeWordReloadTask: Task<Void, Never>?
    private var lastAudioEngineStopTime: Date = .distantPast
    private var wakeWordWasActiveBeforeCalibration: Bool = false

    private var usesTestStub: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    // MARK: - Persistence Checks
    public var isCalibrated: Bool {
        UserDefaults.standard.bool(forKey: "AMORA_PersonalCalibrationCompleted")
    }

    public var calibratedThreshold: Float? {
        if let val = UserDefaults.standard.object(forKey: "AMORA_PersonalAcousticThreshold") as? Double, val > 0.5 {
            return Float(val)
        }
        return nil
    }

    public var calibratedMeanConfidence: Float? {
        if let val = UserDefaults.standard.object(forKey: "AMORA_PersonalMeanConfidence") as? Double {
            return Float(val)
        }
        return nil
    }

    public nonisolated static var savedPersonalVoiceEmbedding: [Float]? {
        if let list = UserDefaults.standard.array(forKey: "AMORA_PersonalVoiceEmbedding") as? [Double], list.count == 40 {
            return list.map { Float($0) }
        }
        return nil
    }

    public nonisolated static var savedPersonalVoiceTemplates: [[[Float]]]? {
        if let data = UserDefaults.standard.data(forKey: "AMORA_PersonalVoiceTemplates"),
           let list = try? JSONDecoder().decode([[[Float]]].self, from: data), !list.isEmpty {
            return list
        }
        return nil
    }

    public nonisolated static var savedPersonalSpeakerVoiceprint: SpeakerVoiceprint? {
        if let data = UserDefaults.standard.data(forKey: "AMORA_PersonalSpeakerVoiceprint"),
           let vp = try? JSONDecoder().decode(SpeakerVoiceprint.self, from: data),
           vp.mfcc13.count == 13 {
            return vp
        }
        return nil
    }

    public nonisolated static var savedLearnedTranscripts: [String] {
        UserDefaults.standard.stringArray(forKey: "AMORA_PersonalLearnedTranscripts") ?? []
    }

    public nonisolated static var cachedCalibratedThreshold: Float? {
        if let val = UserDefaults.standard.object(forKey: "AMORA_PersonalAcousticThreshold") as? Double, val > 0.5 {
            return Float(val)
        }
        return nil
    }

    public nonisolated static var cachedPersonalDTWThreshold: Float? {
        if let val = UserDefaults.standard.object(forKey: "AMORA_PersonalDTWThreshold") as? Double, val > 0.5 {
            return Float(val)
        }
        return nil
    }

    public nonisolated static var cachedPersonalSpeakerThreshold: Float? {
        if let val = UserDefaults.standard.object(forKey: "AMORA_PersonalSpeakerThreshold") as? Double, val > 0.5 {
            return Float(val)
        }
        return nil
    }

    private init() {}

    // MARK: - Calibration Control

    /// Starts a fresh 5-sample calibration session.
    public func startCalibration() {
        resetSessionBuffersForStart()

        // Automatically pause WakeWordService and VoiceCommandService so AVAudioEngine has
        // exclusive access to the microphone input node without tap conflicts.
        wakeWordWasActiveBeforeCalibration = AppState.shared.settings.wakeWordEnabled && WakeWordService.shared.isStandby
        WakeWordService.shared.onLiveCalibrationVerificationDetected = nil
        WakeWordService.shared.stop()
        VoiceCommandService.shared.cancelListening()

        calibrationTask?.cancel()
        pendingWakeWordReloadTask?.cancel()
        pendingWakeWordReloadTask = nil
        calibrationTask = Task { @MainActor in
            await runCalibrationWorkflow()
        }
    }

    /// Prepares clean calibration step state at step 0 without launching live microphone capture (for deterministic tests).
    public func prepareForStepTesting() {
        calibrationTask?.cancel()
        calibrationTask = nil
        pendingWakeWordReloadTask?.cancel()
        pendingWakeWordReloadTask = nil
        stopRecording()
        resetSessionBuffersForStart()
    }

    private func resetSessionBuffersForStart() {
        errorMessage = nil
        rejectionReason = nil
        rejectionCount = 0
        isLiveVerifying = false
        liveVerified = false
        liveVerificationMessage = nil
        isCalibrating = true
        currentStepIndex = 0
        promptScores.removeAll()
        promptEmbeddings.removeAll()
        promptTemplates.removeAll()
        promptVoiceprints.removeAll()
        learnedTranscripts.removeAll()
        liveAudioLevel = 0.0
        stepStatus = "Listening — speak now..."
        currentPromptText = PersonalVoicePrompt.prompt1.expectedPhrase
        currentPromptInstructions = PersonalVoicePrompt.prompt1.instructions
        state = .waitingForUser(prompt: .prompt1)
    }

    /// Cancels any active calibration session and restores previous wake-word state.
    public func cancelCalibration() {
        calibrationTask?.cancel()
        calibrationTask = nil
        pendingWakeWordReloadTask?.cancel()
        pendingWakeWordReloadTask = nil
        WakeWordService.shared.onLiveCalibrationVerificationDetected = nil
        stopRecording()
        isCalibrating = false
        isLiveVerifying = false
        liveVerified = false
        rejectionReason = nil
        liveVerificationMessage = nil
        stepStatus = "Cancelled"
        state = .idle
        liveAudioLevel = 0.0
        restoreWakeWordIfNeeded()
    }

    /// Resets all saved voice calibration profiles from UserDefaults and Application Support.
    public func resetCalibration() {
        WakeWordService.shared.onLiveCalibrationVerificationDetected = nil
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalAcousticThreshold")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalDTWThreshold")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalSpeakerThreshold")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalSpeakerVoiceprint")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalMeanConfidence")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalCalibrationCompleted")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalCalibrationTimestamp")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalVoiceEmbedding")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalVoiceTemplates")
        UserDefaults.standard.removeObject(forKey: "AMORA_PersonalLearnedTranscripts")

        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let profileURL = appSupport.appendingPathComponent("AMORA/voice-profile.json")
            try? FileManager.default.removeItem(at: profileURL)
        }

        state = .idle
        isCalibrating = false
        isLiveVerifying = false
        liveVerified = false
        rejectionReason = nil
        liveVerificationMessage = nil
        promptScores.removeAll()
        promptEmbeddings.removeAll()
        promptTemplates.removeAll()
        promptVoiceprints.removeAll()
        learnedTranscripts.removeAll()
        liveAudioLevel = 0.0
    }

    /// Marks Step 6 live verification as passed when WakeWordService recognizes the user's live voice.
    public func markLiveVerificationSucceeded(phrase: String, confidence: Float) {
        guard isLiveVerifying, !liveVerified else { return }
        liveVerified = true
        isLiveVerifying = false
        liveVerificationMessage = "Verified! AMORA recognized your voice"
        stepStatus = "Complete!"
        WakeWordService.shared.onLiveCalibrationVerificationDetected = nil
        SoundService.shared.play(.success)
        _ = phrase
        _ = confidence
    }

    /// Exits the calibration card and starts wake-word listening immediately for testing.
    public func testMyVoiceNow() {
        finishAndEnableWakeWord()
    }

    public func finishAndEnableWakeWord() {
        WakeWordService.shared.onLiveCalibrationVerificationDetected = nil
        isCalibrating = false
        isLiveVerifying = false
        stopRecording()
        if WakeWordService.shared.isStandby && AppState.shared.settings.wakeWordEnabled {
            return
        }
        scheduleEnableAndReloadWakeWordAfterCoreAudioCooldown()
    }

    private func scheduleEnableAndReloadWakeWordAfterCoreAudioCooldown() {
        pendingWakeWordReloadTask?.cancel()
        pendingWakeWordReloadTask = nil

        if usesTestStub {
            enableAndReloadWakeWord()
            return
        }

        let elapsed = Date().timeIntervalSince(lastAudioEngineStopTime)
        let remainingDelay = max(0.0, 0.200 - elapsed)
        if remainingDelay > 0.005 {
            pendingWakeWordReloadTask = Task { @MainActor [weak self] in
                // Wait 200ms after stopping calibration AVAudioEngine so macOS CoreAudio releases the input bus cleanly.
                try? await Task.sleep(nanoseconds: UInt64(remainingDelay * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.pendingWakeWordReloadTask = nil
                self.enableAndReloadWakeWord()
            }
        } else {
            enableAndReloadWakeWord()
        }
    }

    private func enableAndReloadWakeWord() {
        AppState.shared.settings.setWakeWordEnabledWithoutSideEffects(true)
        UserDefaults.standard.set(true, forKey: "AMORA_wakeWordEnabled")
        WakeWordService.shared.reloadAndRestartEngine()
    }

    private func restoreWakeWordIfNeeded() {
        guard wakeWordWasActiveBeforeCalibration || AppState.shared.settings.wakeWordEnabled else { return }
        if usesTestStub {
            WakeWordService.shared.startIfEnabled()
            return
        }
        let elapsed = Date().timeIntervalSince(lastAudioEngineStopTime)
        let remainingDelay = max(0.0, 0.200 - elapsed)
        if remainingDelay > 0.005 {
            pendingWakeWordReloadTask?.cancel()
            pendingWakeWordReloadTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remainingDelay * 1_000_000_000))
                guard let self, !Task.isCancelled, !self.isCalibrating else { return }
                self.pendingWakeWordReloadTask = nil
                WakeWordService.shared.startIfEnabled()
            }
        } else {
            WakeWordService.shared.startIfEnabled()
        }
    }

    // MARK: - Interactive Calibration Loop

    private func runCalibrationWorkflow() async {
        guard !usesTestStub else {
            await runSimulatedWorkflow()
            return
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else {
                errorMessage = "Microphone permission is required to calibrate your voice."
                stepStatus = "Microphone access denied"
                isCalibrating = false
                restoreWakeWordIfNeeded()
                return
            }
        } else if micStatus != .authorized {
            errorMessage = "Microphone access denied. Please allow microphone access in System Settings."
            stepStatus = "Microphone access denied"
            isCalibrating = false
            restoreWakeWordIfNeeded()
            return
        }

        do {
            let engine = AVAudioEngine()
            self.audioEngine = engine
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                errorMessage = "Microphone format is invalid."
                stepStatus = "Audio format error"
                isCalibrating = false
                restoreWakeWordIfNeeded()
                return
            }

            let sourceRate = Int(format.sampleRate.rounded())
            var step = 0
            while step < 5 && isCalibrating {
                let prompt = PersonalVoicePrompt.allCases[step]
                currentStepIndex = step
                currentPromptText = prompt.expectedPhrase
                currentPromptInstructions = prompt.instructions
                stepStatus = "Listening — speak now..."
                state = .waitingForUser(prompt: prompt)
                liveAudioLevel = 0.0

                let stepRelay = CalibrationStepCaptureRelay(sampleRate: sourceRate)
                self.activeStepRelay = stepRelay
                let tapHandler = stepRelay.makeTapHandler(
                    onAudioLevel: { [weak self] level in
                        guard let self, self.isCalibrating else { return }
                        self.liveAudioLevel = level
                    },
                    onVoiceOnset: { [weak self] level in
                        guard let self, self.isCalibrating else { return }
                        self.rejectionReason = nil
                        self.state = .recording(prompt: prompt, audioLevel: level)
                    }
                )
                AudioTapBridge.installNonIsolatedTap(
                    on: inputNode,
                    bus: 0,
                    bufferSize: 1024,
                    format: format,
                    handler: tapHandler
                )

                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }

                // Wait for speech capture with a 25-second timeout per prompt
                let stepStart = Date()
                while !stepRelay.isStepFinished && isCalibrating {
                    try await Task.sleep(nanoseconds: 25_000_000)
                    if Date().timeIntervalSince(stepStart) > 25.0 {
                        break
                    }
                }

                inputNode.removeTap(onBus: 0)
                stepRelay.cancel()
                self.activeStepRelay = nil
                let capturedSamples = stepRelay.takeCapturedSamples()

                guard isCalibrating else { break }

                stepStatus = "Verifying..."
                state = .processing(prompt: prompt)

                let validation = await validateAndRecordTake(
                    samples: capturedSamples,
                    sourceRate: sourceRate
                )

                switch validation {
                case .accepted(_, let score):
                    stepStatus = "Accepted!"
                    SoundService.shared.play(.wakeChime)
                    state = .promptCompleted(prompt: prompt, score: score)
                    step += 1
                    if step < 5 && isCalibrating {
                        try? await Task.sleep(nanoseconds: 550_000_000)
                    }
                case .rejected(let reason):
                    stepStatus = reason
                    try? await Task.sleep(nanoseconds: 450_000_000)
                }
            }

            let hadEngine = (audioEngine != nil)
            stopRecording()

            if isCalibrating && promptScores.count >= 5 {
                finalizeCalibration()
                isLiveVerifying = true
                liveVerified = false
                liveVerificationMessage = nil
                stepStatus = "Almost done — say \"Hey Amora\" to test"
                state = .liveVerification
                SoundService.shared.play(.success)

                WakeWordService.shared.onLiveCalibrationVerificationDetected = { [weak self] result in
                    guard let self, self.isCalibrating, self.isLiveVerifying else { return false }
                    self.markLiveVerificationSucceeded(phrase: result.wakePhrase, confidence: result.confidence)
                    return true
                }

                if hadEngine && !usesTestStub {
                    // Wait 200ms after stopping calibration AVAudioEngine so macOS CoreAudio releases the input bus cleanly.
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                guard state != .idle, isCalibrating else { return }
                enableAndReloadWakeWord()
            }
        } catch {
            stopRecording()
            errorMessage = "Recording error: \(error.localizedDescription)"
            stepStatus = "Error"
            isCalibrating = false
            restoreWakeWordIfNeeded()
        }
    }

    private func runSimulatedWorkflow() async {
        for step in 0..<5 {
            guard isCalibrating else { break }
            let prompt = PersonalVoicePrompt.allCases[step]
            currentStepIndex = step
            currentPromptText = prompt.expectedPhrase
            currentPromptInstructions = prompt.instructions
            stepStatus = "Listening — speak now..."
            state = .waitingForUser(prompt: prompt)
            liveAudioLevel = 0.5

            try? await Task.sleep(nanoseconds: 40_000_000)
            stepStatus = "Verifying..."
            state = .processing(prompt: prompt)

            let syntheticScore: Float = 0.94 + Float(step) * 0.01
            promptScores.append(syntheticScore)
            var emb = [Float](repeating: 0, count: 40)
            for i in 0..<40 { emb[i] = Float(i + 1) / 40.0 }
            let norm = sqrt(emb.reduce(0) { $0 + $1 * $1 })
            promptEmbeddings.append(emb.map { $0 / norm })

            var dummyTemplate = [[Float]](repeating: [Float](repeating: 0.1, count: 40), count: 50)
            for f in 0..<50 {
                let frac = Float(f) / 50.0
                for b in 0..<40 { dummyTemplate[f][b] = sin(frac * Float.pi + Float(b) / 10.0) }
            }
            promptTemplates.append(dummyTemplate)
            var mfcc = [Float](repeating: 0, count: 13)
            mfcc[0] = 1.0
            promptVoiceprints.append(SpeakerVoiceprint(
                mfcc13: mfcc,
                pitchMeanHz: 150,
                pitchStdHz: 12,
                spectralCentroidMeanHz: 1200,
                spectralCentroidStdHz: 200
            ))
            learnedTranscripts.append(prompt.expectedPhrase.lowercased())

            state = .promptCompleted(prompt: prompt, score: syntheticScore)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if isCalibrating {
            finalizeCalibration()
            stepStatus = "Complete!"
            enableAndReloadWakeWord()
        }
    }

    private func stopRecording() {
        activeStepRelay?.cancel()
        activeStepRelay = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            lastAudioEngineStopTime = Date()
            // Do NOT call engine.reset() - disrupts shared CoreAudio HAL output unit and mutes Mac speakers
        }
        audioEngine = nil
        liveAudioLevel = 0.0
    }

    // MARK: - 3-Part Mandatory Take Validation (Quality + On-Device ASR + CoreML Cross-Check)

    /// Validates a captured take against audio quality bounds, on-device ASR, and Core ML wake score.
    /// Rejects unrelated words or poor-quality takes WITHOUT advancing `currentStepIndex`.
    public func validateAndRecordTake(
        samples: [Float],
        sourceRate: Int,
        transcriptOverride: String? = nil,
        coreMLScoreOverride: Float? = nil
    ) async -> CalibrationValidationResult {
        let prompt = PersonalVoicePrompt.allCases[min(4, max(0, currentStepIndex))]

        // 1. Audio Quality Gate
        let quality = Self.evaluateAudioQuality(samples: samples, sampleRate: sourceRate)
        if let qualityFailure = Self.validateQuality(quality) {
            recordRejection(reason: qualityFailure)
            return .rejected(reason: qualityFailure)
        }

        // 2. Core ML + On-Device ASR Cross-Check
        let coreMLScore: Float
        if let coreMLScoreOverride {
            coreMLScore = coreMLScoreOverride
        } else {
            coreMLScore = await evaluateSamples(samples, sourceRate: sourceRate)
        }

        let transcript: String?
        if let transcriptOverride {
            transcript = transcriptOverride
        } else {
            transcript = await transcribeSample(samples: samples, sourceRate: sourceRate)
        }

        // 3. Exact Phrase Gate
        let phraseDecision = Self.validatePhraseGate(
            prompt: prompt,
            transcript: transcript,
            coreMLScore: coreMLScore
        )
        switch phraseDecision {
        case .rejected(let reason):
            recordRejection(reason: reason)
            return .rejected(reason: reason)
        case .accepted(let normalizedTranscript, let score):
            rejectionReason = nil
            let embedding = computeSampleEmbedding(samples: samples, sourceRate: sourceRate)
            let template2D = computeUtteranceTemplate(samples: samples, sourceRate: sourceRate)
            let voiceprint = ExperimentalWakeWordFrontend.computeSpeakerVoiceprint(samples: samples, sampleRate: sourceRate)

            promptScores.append(score)
            promptEmbeddings.append(embedding)
            promptTemplates.append(template2D)
            if let voiceprint {
                promptVoiceprints.append(voiceprint)
            }
            if !normalizedTranscript.isEmpty {
                learnedTranscripts.append(normalizedTranscript)
            }

            let nextIndex = promptScores.count
            if nextIndex < 5 {
                let nextPrompt = PersonalVoicePrompt.allCases[nextIndex]
                currentStepIndex = nextIndex
                currentPromptText = nextPrompt.expectedPhrase
                currentPromptInstructions = nextPrompt.instructions
            } else {
                currentStepIndex = 5
                finalizeCalibration()
            }
            return .accepted(normalizedTranscript: normalizedTranscript, coreMLScore: score)
        }
    }

    private func recordRejection(reason: String) {
        rejectionReason = reason
        rejectionCount &+= 1
        SoundService.shared.play(.sad)
    }

    public nonisolated static func normalizeTranscriptWords(_ transcript: String?) -> [String] {
        guard let transcript else { return [] }
        let lowered = transcript.lowercased()
        let cleaned = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return " "
        }
        return String(cleaned)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    public nonisolated static func evaluateAudioQuality(samples: [Float], sampleRate: Int) -> CalibrationQualityMetrics {
        guard !samples.isEmpty, sampleRate > 0 else {
            return CalibrationQualityMetrics(peakRMS: 0, peakAmplitude: 0, voicedDurationMs: 0)
        }
        let mono16k: [Float]
        if sampleRate != 16_000, let resampler = PythonPolyphaseResampler(sourceRate: sampleRate) {
            mono16k = resampler.append(samples) + resampler.finish()
        } else {
            mono16k = samples
        }
        guard !mono16k.isEmpty else {
            return CalibrationQualityMetrics(peakRMS: 0, peakAmplitude: 0, voicedDurationMs: 0)
        }

        let peakAmplitude = mono16k.reduce(Float.zero) { max($0, abs($1)) }
        let subSamples = 1_280 // 80ms @ 16kHz
        let hopSamples = 640   // 40ms @ 16kHz

        guard mono16k.count >= subSamples else {
            let rms = mono16k.withUnsafeBufferPointer { buf in
                ExperimentalWakeWordFrontend.fastRMS(buf.baseAddress!, count: mono16k.count)
            }
            let durMs = (rms >= 0.008) ? (Double(mono16k.count) / 16.0) : 0.0
            return CalibrationQualityMetrics(peakRMS: rms, peakAmplitude: peakAmplitude, voicedDurationMs: durMs)
        }

        var subRMSs: [Float] = []
        var offset = 0
        while offset + subSamples <= mono16k.count {
            let r = mono16k.withUnsafeBufferPointer { buf in
                ExperimentalWakeWordFrontend.fastRMS(buf.baseAddress!.advanced(by: offset), count: subSamples)
            }
            subRMSs.append(r)
            offset += hopSamples
        }

        let peakRMS = subRMSs.max() ?? 0
        let sortedRMS = subRMSs.sorted()
        let lowDecileRMS = sortedRMS[min(sortedRMS.count - 1, max(0, sortedRMS.count / 10))]
        let floorRMS = max(0.0005, lowDecileRMS)
        // Require voiced frames to stand above BOTH ambient room floor and 14% of peak utterance RMS
        // so low-level room hum / breathing tails don't inflate voicedDurationMs past 2200ms.
        let voiceThresh = max(0.006, max(floorRMS * 2.2, peakRMS * 0.14))

        var voicedCount = 0
        var firstVoiced: Int?
        var lastVoiced: Int?
        for (idx, rms) in subRMSs.enumerated() {
            if rms >= voiceThresh {
                voicedCount += 1
                if firstVoiced == nil { firstVoiced = idx }
                lastVoiced = idx
            }
        }

        let voicedDurationMs: Double
        if let first = firstVoiced, let last = lastVoiced, voicedCount > 0 {
            let spanMs = Double(last - first + 1) * 40.0
            voicedDurationMs = min(spanMs, Double(voicedCount) * 40.0 * 1.35)
        } else {
            voicedDurationMs = 0
        }

        return CalibrationQualityMetrics(
            peakRMS: peakRMS,
            peakAmplitude: peakAmplitude,
            voicedDurationMs: voicedDurationMs
        )
    }

    public nonisolated static func validateQuality(_ quality: CalibrationQualityMetrics) -> String? {
        if quality.peakRMS < 0.008 {
            return "Too quiet — speak a bit louder"
        }
        if quality.peakAmplitude >= 0.98 {
            return "Too loud / clipped"
        }
        if quality.voicedDurationMs < 250 {
            return "Too short"
        }
        if quality.voicedDurationMs > 2200 {
            return "Too long — say only the prompt"
        }
        return nil
    }

    public nonisolated static func validatePhraseGate(
        prompt: PersonalVoicePrompt,
        transcript: String?,
        coreMLScore: Float
    ) -> CalibrationValidationResult {
        let words = normalizeTranscriptWords(transcript)
        let normalized = words.joined(separator: " ")
        let nearMisses: Set<String> = ["amara", "ahmora", "amore"]

        if prompt.expectedPhrase == "Hey Amora" {
            var allowed: Set<String> = ["hey", "amora"]
            if coreMLScore >= 0.72 {
                allowed.formUnion(nearMisses)
            }
            if words.contains(where: { !allowed.contains($0) }) {
                return .rejected(reason: "Heard \"\(normalized)\" — please say \"Hey Amora\"")
            }
            if words == ["hey", "amora"] && coreMLScore >= 0.35 {
                return .accepted(normalizedTranscript: "hey amora", coreMLScore: coreMLScore)
            }
            if words.first == "hey",
               words.count == 2,
               let last = words.last,
               (last == "amora" || (nearMisses.contains(last) && coreMLScore >= 0.72)),
               coreMLScore >= 0.65 {
                return .accepted(normalizedTranscript: normalized, coreMLScore: coreMLScore)
            }
            if normalized.isEmpty {
                return .rejected(reason: "Didn't hear \"Hey Amora\" — please try again")
            }
            return .rejected(reason: "Heard \"\(normalized)\" — please say \"Hey Amora\"")
        } else {
            var allowed: Set<String> = ["amora"]
            if coreMLScore >= 0.72 {
                allowed.formUnion(nearMisses)
            }
            if words.contains(where: { !allowed.contains($0) }) {
                return .rejected(reason: "Heard \"\(normalized)\" — please say \"Amora\"")
            }
            if words == ["amora"] && coreMLScore >= 0.35 {
                return .accepted(normalizedTranscript: "amora", coreMLScore: coreMLScore)
            }
            if coreMLScore >= 0.72 && words.count <= 1 {
                return .accepted(normalizedTranscript: words.first ?? "amora", coreMLScore: coreMLScore)
            }
            if normalized.isEmpty {
                return .rejected(reason: "Didn't recognize \"Amora\" — please try again")
            }
            return .rejected(reason: "Heard \"\(normalized)\" — please say \"Amora\"")
        }
    }

    // MARK: - Feature Extraction & Speaker Profiling

    private func evaluateSamples(_ samples: [Float], sourceRate: Int) async -> Float {
        guard !samples.isEmpty else { return 0.0 }
        var resampled = samples
        if sourceRate != 16000, let resampler = PythonPolyphaseResampler(sourceRate: sourceRate) {
            resampled = resampler.append(samples) + resampler.finish()
        }
        guard !resampled.isEmpty else { return 0.0 }

        guard let model = try? Candidate07CoreMLModel.load() else { return 0.0 }
        final class ScoreBox: @unchecked Sendable {
            private let lock = NSLock()
            private var best: Float = 0.0
            func update(_ value: Float) {
                lock.lock()
                if value > best { best = value }
                lock.unlock()
            }
            var maxScore: Float {
                lock.lock()
                defer { lock.unlock() }
                return best
            }
        }

        let box = ScoreBox()
        let processor = ExperimentalCoreMLStreamingProcessor(
            model: model,
            threshold: Candidate07CoreMLModel.threshold,
            requiredConsecutiveWindows: 1,
            cooldownSeconds: 1.5,
            strideSamples: ExperimentalWakeWordFrontend.strideSamples,
            onTrigger: { trigger in box.update(trigger.score) },
            onError: { _ in }
        )

        // Pad with 0.60s silence before and after so short single-word utterances form full 1.28s windows
        let pad = [Float](repeating: 0, count: 9_600)
        processor.append(pad + resampled + pad, sourceRate: 16_000)
        let snap = processor.diagnosticSnapshot()
        processor.reset()
        return max(box.maxScore, snap.maximumScore ?? 0.0)
    }

    private func computeSampleEmbedding(samples: [Float], sourceRate: Int) -> [Float] {
        var resampled = samples
        if sourceRate != 16000, let resampler = PythonPolyphaseResampler(sourceRate: sourceRate) {
            resampled = resampler.append(samples) + resampler.finish()
        }
        guard !resampled.isEmpty else {
            return (0..<40).map { _ in Float(1.0 / sqrt(40.0)) }
        }

        let windowLength = ExperimentalWakeWordFrontend.windowSamples
        let window: [Float]
        if resampled.count < windowLength {
            var padded = resampled
            padded.append(contentsOf: [Float](repeating: 0, count: windowLength - padded.count))
            window = padded
        } else if resampled.count == windowLength {
            window = resampled
        } else {
            var bestStart = 0
            var maxEnergy: Float = 0
            let stride = 1600
            var offset = 0
            while offset + windowLength <= resampled.count {
                var e: Float = 0
                for i in 0..<min(3200, windowLength) {
                    let s = resampled[offset + i]
                    e += s * s
                }
                if e > maxEnergy {
                    maxEnergy = e
                    bestStart = offset
                }
                offset += stride
            }
            window = Array(resampled[bestStart..<(bestStart + windowLength)])
        }

        if let features = try? ExperimentalWakeWordFrontend.logMel(window: window) {
            let profile = Self.computeSpectralProfile(features: features)
            if !profile.isEmpty {
                return profile
            }
        }

        let fallback = (0..<40).map { Float($0 + 1) }
        let norm = sqrt(fallback.reduce(0) { $0 + $1 * $1 })
        return fallback.map { $0 / norm }
    }

    /// Computes the 40-bin mean log-mel spectral profile vector from a window's features (126 frames x 40 bins).
    public nonisolated static func computeSpectralProfile(features: [Float]) -> [Float] {
        let frameCount = ExperimentalWakeWordFrontend.frameCount // 126
        let melBins = ExperimentalWakeWordFrontend.melBins // 40
        guard features.count == frameCount * melBins else { return [] }

        var profile = [Float](repeating: 0, count: melBins)
        for f in 0..<frameCount {
            for b in 0..<melBins {
                profile[b] += features[f * melBins + b]
            }
        }
        for b in 0..<melBins {
            profile[b] /= Float(frameCount)
        }

        var sumSq: Float = 0
        for b in 0..<melBins {
            sumSq += profile[b] * profile[b]
        }
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return profile }
        return profile.map { $0 / norm }
    }

    /// Computes the cosine similarity between two 40-dimensional spectral embedding vectors.
    public nonisolated static func cosineSimilarity(a: [Float], b: [Float]) -> Float {
        guard a.count == 40, b.count == 40 else { return 0.0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<40 {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-6 else { return 0.0 }
        return max(-1.0, min(1.0, dot / denom))
    }

    // MARK: - Finalization & Persistence

    /// Computes the personalized adaptation threshold from prompt scores and stores profile to disk.
    public func calibrate(withScores scores: [Float]) -> Float {
        self.promptScores = scores
        return finalizeCalibration()
    }

    @discardableResult
    public func finalizeCalibration() -> Float {
        let scores = promptScores.isEmpty ? [0.94, 0.94, 0.94, 0.94, 0.94] : promptScores
        let (personalCoreMLThreshold, meanScore) = Self.computePersonalCoreMLThreshold(scores: scores)
        let personalDTWThreshold = Self.computePersonalDTWThreshold(templates: promptTemplates)
        let meanVoiceprint = ExperimentalWakeWordFrontend.computeMeanSpeakerVoiceprint(promptVoiceprints)
        let personalSpeakerThreshold = Self.computePersonalSpeakerThreshold(
            voiceprints: promptVoiceprints,
            meanVoiceprint: meanVoiceprint
        )

        // Compute overall personal voice embedding by averaging prompt embeddings
        var meanEmbedding = [Float](repeating: 0, count: 40)
        let embCount = Float(max(1, promptEmbeddings.count))
        for emb in promptEmbeddings {
            for i in 0..<min(40, emb.count) {
                meanEmbedding[i] += emb[i]
            }
        }
        for i in 0..<40 {
            meanEmbedding[i] /= embCount
        }
        let norm = sqrt(meanEmbedding.reduce(0) { $0 + $1 * $1 })
        let finalEmbedding = norm > 1e-6 ? meanEmbedding.map { $0 / norm } : (0..<40).map { _ in Float(1.0 / sqrt(40.0)) }

        UserDefaults.standard.set(finalEmbedding.map { Double($0) }, forKey: "AMORA_PersonalVoiceEmbedding")
        UserDefaults.standard.set(Double(personalCoreMLThreshold), forKey: "AMORA_PersonalAcousticThreshold")
        UserDefaults.standard.set(Double(personalDTWThreshold), forKey: "AMORA_PersonalDTWThreshold")
        UserDefaults.standard.set(Double(personalSpeakerThreshold), forKey: "AMORA_PersonalSpeakerThreshold")
        UserDefaults.standard.set(Double(meanScore), forKey: "AMORA_PersonalMeanConfidence")
        UserDefaults.standard.set(true, forKey: "AMORA_PersonalCalibrationCompleted")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "AMORA_PersonalCalibrationTimestamp")

        if let meanVoiceprint, let vpData = try? JSONEncoder().encode(meanVoiceprint) {
            UserDefaults.standard.set(vpData, forKey: "AMORA_PersonalSpeakerVoiceprint")
        }
        if !promptTemplates.isEmpty {
            if let data = try? JSONEncoder().encode(promptTemplates) {
                UserDefaults.standard.set(data, forKey: "AMORA_PersonalVoiceTemplates")
            }
        }
        if !learnedTranscripts.isEmpty {
            UserDefaults.standard.set(learnedTranscripts, forKey: "AMORA_PersonalLearnedTranscripts")
        }

        Self.saveVoiceProfileToDisk(
            embedding: finalEmbedding,
            threshold: personalCoreMLThreshold,
            dtwThreshold: personalDTWThreshold,
            speakerThreshold: personalSpeakerThreshold,
            meanScore: meanScore,
            promptScores: scores,
            templates: promptTemplates.isEmpty ? nil : promptTemplates,
            speakerVoiceprint: meanVoiceprint,
            learnedTranscripts: learnedTranscripts.isEmpty ? nil : learnedTranscripts
        )

        state = .completed(adaptedThreshold: personalCoreMLThreshold, meanScore: meanScore, promptScores: scores)
        return personalCoreMLThreshold
    }

    private static func saveVoiceProfileToDisk(
        embedding: [Float],
        threshold: Float,
        dtwThreshold: Float,
        speakerThreshold: Float,
        meanScore: Float,
        promptScores: [Float],
        templates: [[[Float]]]? = nil,
        speakerVoiceprint: SpeakerVoiceprint? = nil,
        learnedTranscripts: [String]? = nil
    ) {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let amoraDir = appSupport.appendingPathComponent("AMORA", isDirectory: true)
        try? FileManager.default.createDirectory(at: amoraDir, withIntermediateDirectories: true)
        let profileURL = amoraDir.appendingPathComponent("voice-profile.json")

        struct VoiceProfileData: Codable {
            let calibratedAt: String
            let adaptedThreshold: Float
            let personalCoreMLThreshold: Float
            let personalDTWThreshold: Float
            let personalSpeakerThreshold: Float
            let meanScore: Float
            let promptScores: [Float]
            let embedding: [Float]
            let templates: [[[Float]]]?
            let speakerVoiceprint: SpeakerVoiceprint?
            let learnedTranscripts: [String]?
        }

        let profile = VoiceProfileData(
            calibratedAt: ISO8601DateFormatter().string(from: Date()),
            adaptedThreshold: threshold,
            personalCoreMLThreshold: threshold,
            personalDTWThreshold: dtwThreshold,
            personalSpeakerThreshold: speakerThreshold,
            meanScore: meanScore,
            promptScores: promptScores,
            embedding: embedding,
            templates: templates,
            speakerVoiceprint: speakerVoiceprint,
            learnedTranscripts: learnedTranscripts
        )

        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: profileURL)
        }
    }

    private func computeUtteranceTemplate(samples: [Float], sourceRate: Int) -> [[Float]] {
        var resampled = samples
        if sourceRate != 16000, let resampler = PythonPolyphaseResampler(sourceRate: sourceRate) {
            resampled = resampler.append(samples) + resampler.finish()
        }
        guard !resampled.isEmpty else { return [] }
        return ExperimentalWakeWordFrontend.extractActiveSpeechFrames(samples: resampled, sampleRate: 16000)
    }

    private func transcribeSample(samples: [Float], sourceRate: Int) async -> String? {
        guard !usesTestStub else { return nil }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else { return nil }
        let mono16k: [Float]
        if sourceRate != 16_000, let resampler = PythonPolyphaseResampler(sourceRate: sourceRate) {
            mono16k = resampler.append(samples) + resampler.finish()
        } else {
            mono16k = samples
        }
        let silencePad = [Float](repeating: 0, count: 4_800) // 300ms silence pad helps Apple ASR recognize isolated "Amora"
        let padded = silencePad + mono16k + silencePad
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(padded.count)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(padded.count)
        if let data = buffer.floatChannelData?[0] {
            for i in 0..<padded.count { data[i] = padded[i] }
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.contextualStrings = ["Amora", "Hey Amora"]
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.append(buffer)
        request.endAudio()

        return await withCheckedContinuation { continuation in
            AudioTapBridge.startNonIsolatedFinalTranscriptionTask(
                recognizer: recognizer,
                request: request,
                timeoutSeconds: 1.8
            ) { transcript in
                continuation.resume(returning: transcript)
            }
        }
    }

    /// Legacy compatibility formula bounded in [0.72, 0.88]: max(0.72, min(0.88, minPeakScore - 0.06)).
    public nonisolated static func computeAdaptedThreshold(scores: [Float]) -> (adaptedThreshold: Float, meanScore: Float) {
        guard !scores.isEmpty else { return (0.82, 0.95) }
        let sum = scores.reduce(0, +)
        let mean = sum / Float(scores.count)
        let minPeakScore = scores.min() ?? mean

        let adapted = max(0.72, min(0.88, minPeakScore - 0.06))
        return (adapted, mean)
    }

    /// Auto-calibrated Core ML threshold: clamp(minTakeCoreML - 0.08, 0.70, 0.88).
    public nonisolated static func computePersonalCoreMLThreshold(scores: [Float]) -> (threshold: Float, meanScore: Float) {
        guard !scores.isEmpty else { return (0.82, 0.95) }
        let sum = scores.reduce(0, +)
        let mean = sum / Float(scores.count)
        let minPeak = scores.min() ?? mean
        let threshold = max(0.70, min(0.88, minPeak - 0.08))
        return (threshold, mean)
    }

    /// Auto-calibrated DTW threshold: clamp(minPairwiseDTW - 0.08, 0.70, 0.86).
    public nonisolated static func computePersonalDTWThreshold(templates: [[[Float]]]) -> Float {
        guard templates.count >= 2 else { return 0.74 }
        var minBestMatch: Float = 1.0
        for i in 0..<templates.count {
            var bestOther: Float = 0.0
            for j in 0..<templates.count where i != j {
                let sim = ExperimentalWakeWordFrontend.dtwPairwiseSimilarity(candidate: templates[i], template: templates[j])
                if sim > bestOther { bestOther = sim }
            }
            if bestOther < minBestMatch {
                minBestMatch = bestOther
            }
        }
        return max(0.70, min(0.86, minBestMatch - 0.08))
    }

    /// Auto-calibrated Speaker Voiceprint threshold: clamp(minTakeSpeakerCosine - 0.10, 0.72, 0.88).
    public nonisolated static func computePersonalSpeakerThreshold(
        voiceprints: [SpeakerVoiceprint],
        meanVoiceprint: SpeakerVoiceprint?
    ) -> Float {
        guard !voiceprints.isEmpty, let meanVoiceprint else { return 0.76 }
        var minCosine: Float = 1.0
        for vp in voiceprints {
            let sim = ExperimentalWakeWordFrontend.computeSpeakerSimilarity(candidate: vp, enrolled: meanVoiceprint)
            if sim < minCosine { minCosine = sim }
        }
        return max(0.72, min(0.88, minCosine - 0.10))
    }

    // MARK: - Testing Stubs

    public func simulatePromptCapture(
        promptIndex: Int,
        score: Float,
        embedding: [Float]? = nil,
        template: [[Float]]? = nil,
        voiceprint: SpeakerVoiceprint? = nil,
        learnedTranscript: String? = nil
    ) {
        let prompt = PersonalVoicePrompt.allCases[min(4, max(0, promptIndex))]
        currentStepIndex = promptIndex
        currentPromptText = prompt.expectedPhrase
        currentPromptInstructions = prompt.instructions
        stepStatus = "Captured!"
        promptScores.append(score)

        let emb: [Float]
        if let embedding, embedding.count == 40 {
            emb = embedding
        } else {
            var dummy = [Float](repeating: 0, count: 40)
            for i in 0..<40 { dummy[i] = Float(i + 1) / 40.0 }
            let norm = sqrt(dummy.reduce(0) { $0 + $1 * $1 })
            emb = dummy.map { $0 / norm }
        }
        promptEmbeddings.append(emb)

        let templ: [[Float]]
        if let template, !template.isEmpty {
            templ = template
        } else {
            var dummyTemplate = [[Float]](repeating: [Float](repeating: 0.1, count: 40), count: 50)
            for f in 0..<50 {
                let frac = Float(f) / 50.0
                for b in 0..<40 { dummyTemplate[f][b] = sin(frac * Float.pi + Float(b) / 10.0) }
            }
            templ = dummyTemplate
        }
        promptTemplates.append(templ)

        if let voiceprint {
            promptVoiceprints.append(voiceprint)
        } else {
            var mfcc = [Float](repeating: 0, count: 13)
            mfcc[0] = 1.0
            promptVoiceprints.append(SpeakerVoiceprint(
                mfcc13: mfcc,
                pitchMeanHz: 150,
                pitchStdHz: 10,
                spectralCentroidMeanHz: 1200,
                spectralCentroidStdHz: 180
            ))
        }

        if let learnedTranscript, !learnedTranscript.isEmpty {
            learnedTranscripts.append(learnedTranscript)
        } else {
            learnedTranscripts.append(prompt.expectedPhrase.lowercased())
        }

        if promptScores.count >= 5 {
            finalizeCalibration()
            stepStatus = "Complete!"
        }
    }

    public func recordPrompt(_ prompt: PersonalVoicePrompt, durationSeconds: TimeInterval = 2.2) async {
        simulatePromptCapture(promptIndex: prompt.rawValue - 1, score: 0.95)
    }
}
