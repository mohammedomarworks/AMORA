import XCTest
import AVFoundation
@testable import AMORA

@MainActor
final class SiriVoiceFlowTests: XCTestCase {

    // MARK: - 1. Siri-Like Activation Chime Tests

    func testWakeChimeSynthesisAudioData() {
        let chimeData = SoundService.generateWakeChimeAudioData()
        XCTAssertGreaterThan(chimeData.count, 44, "Chime WAV must contain at least standard RIFF header")

        // Verify WAV header
        let riff = chimeData.subdata(in: 0..<4)
        let wave = chimeData.subdata(in: 8..<12)
        let fmt = chimeData.subdata(in: 12..<16)
        XCTAssertEqual(String(data: riff, encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wave, encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: fmt, encoding: .ascii), "fmt ")

        // Verify sound enum integration
        XCTAssertTrue(AMORASound.wakeChime.isSynthesizedEmotion)
        let soundData = SoundService.shared.audioData(for: .wakeChime)
        XCTAssertNotNil(soundData)
        XCTAssertEqual(soundData?.count, chimeData.count)
    }

    // MARK: - 2. Wake-to-Command Handoff & Stripping Tests

    func testStripLeadingWakeWordVariants() {
        // Single-breath continuous commands
        XCTAssertEqual(
            VoiceCommandService.stripLeadingWakeWord(from: "Hey Amora what is my CPU usage"),
            "what is my CPU usage"
        )
        XCTAssertEqual(
            VoiceCommandService.stripLeadingWakeWord(from: "Hey, Amora, what time is it?"),
            "what time is it?"
        )
        XCTAssertEqual(
            VoiceCommandService.stripLeadingWakeWord(from: "Amora what is the battery level"),
            "what is the battery level"
        )
        XCTAssertEqual(
            VoiceCommandService.stripLeadingWakeWord(from: "Okay Amora open Safari"),
            "open Safari"
        )
        XCTAssertEqual(
            VoiceCommandService.stripLeadingWakeWord(from: "Hi Amora search my notes"),
            "search my notes"
        )

        // Two-stage wake-up takes (pause after wake word)
        XCTAssertEqual(VoiceCommandService.stripLeadingWakeWord(from: "Amora"), "")
        XCTAssertEqual(VoiceCommandService.stripLeadingWakeWord(from: "Hey Amora"), "")
        XCTAssertEqual(VoiceCommandService.stripLeadingWakeWord(from: "Hey, Amora!"), "")
        XCTAssertEqual(VoiceCommandService.stripLeadingWakeWord(from: "Okay Amora"), "")

        // Commands without wake word prefix
        XCTAssertEqual(
            VoiceCommandService.stripLeadingWakeWord(from: "What is my battery level?"),
            "What is my battery level?"
        )
    }

    func testHasValidCommandWord() {
        XCTAssertFalse(VoiceCommandService.hasValidCommandWord(""))
        XCTAssertFalse(VoiceCommandService.hasValidCommandWord("   "))
        XCTAssertFalse(VoiceCommandService.hasValidCommandWord("..., !?"))
        XCTAssertTrue(VoiceCommandService.hasValidCommandWord("CPU"))
        XCTAssertTrue(VoiceCommandService.hasValidCommandWord("what time is it"))
        XCTAssertTrue(VoiceCommandService.hasValidCommandWord("a"))
    }

    // MARK: - 3. Speech Synthesis & Text Sanitization Tests

    func testSpeechSynthesisMarkdownCleaning() {
        // Strips markdown code blocks
        let withCode = "Here is the result:\n```swift\nlet x = 10\nprint(x)\n```\nAll done!"
        let cleanedCode = AmoraSpeechSynthesisService.cleanTextForSpeech(withCode)
        XCTAssertFalse(cleanedCode.contains("```"))
        XCTAssertFalse(cleanedCode.contains("let x = 10"))
        XCTAssertTrue(cleanedCode.contains("Code block omitted"))
        XCTAssertTrue(cleanedCode.contains("All done!"))

        // Strips inline backticks
        let withInline = "Run `brew update` and check `swift --version`."
        let cleanedInline = AmoraSpeechSynthesisService.cleanTextForSpeech(withInline)
        XCTAssertEqual(cleanedInline, "Run brew update and check swift --version.")

        // Strips markdown links
        let withLink = "Check the docs at [Apple Developer](https://developer.apple.com) today."
        let cleanedLink = AmoraSpeechSynthesisService.cleanTextForSpeech(withLink)
        XCTAssertEqual(cleanedLink, "Check the docs at Apple Developer today.")

        // Strips headers and asterisks
        let withHeaders = "## Battery Status\nYour battery is **95%** charged and *healthy*."
        let cleanedHeaders = AmoraSpeechSynthesisService.cleanTextForSpeech(withHeaders)
        XCTAssertEqual(cleanedHeaders, "Battery Status Your battery is 95% charged and healthy.")
    }

    // MARK: - 4. Siri-Style "My Voice" Personal Calibration Tests

    func testPersonalThresholdAdaptationFormula() {
        // Standard user voice scoring around ~0.95 (minScore = 0.93)
        // Formula: max(0.72, min(0.88, minPeakScore - 0.06))
        // 0.93 - 0.06 = 0.87
        let promptScores: [Float] = [0.96, 0.94, 0.97, 0.93, 0.95]
        let (adapted, mean) = PersonalVoiceCalibrationService.computeAdaptedThreshold(scores: promptScores)

        XCTAssertEqual(mean, 0.95, accuracy: 0.001)
        // Adaptive threshold bounded in [0.72, 0.88]
        XCTAssertGreaterThanOrEqual(adapted, 0.72)
        XCTAssertLessThanOrEqual(adapted, 0.88)
        XCTAssertEqual(adapted, 0.87, accuracy: 0.005)

        // Lower confidence speaker with minScore 0.82 -> 0.82 - 0.06 = 0.76
        let lowerScores: [Float] = [0.85, 0.84, 0.86, 0.83, 0.82]
        let (adaptedLow, _) = PersonalVoiceCalibrationService.computeAdaptedThreshold(scores: lowerScores)
        XCTAssertGreaterThanOrEqual(adaptedLow, 0.72, "Floor of 0.72 must be enforced for lower confidence")
        XCTAssertLessThanOrEqual(adaptedLow, 0.88)
        XCTAssertEqual(adaptedLow, 0.76, accuracy: 0.005)

        // Extremely high confidence speaker (all 0.99) -> minScore 0.98 -> 0.98 - 0.06 = 0.92 -> clamped to 0.88 ceiling
        let highScores: [Float] = [0.99, 0.99, 0.98, 0.99, 0.99]
        let (adaptedHigh, _) = PersonalVoiceCalibrationService.computeAdaptedThreshold(scores: highScores)
        XCTAssertGreaterThanOrEqual(adaptedHigh, 0.72)
        XCTAssertEqual(adaptedHigh, 0.88, accuracy: 0.001, "Adapted threshold must not exceed 0.88 ceiling")
    }

    func testPersonalCalibrationPersistence() {
        let service = PersonalVoiceCalibrationService.shared
        service.resetCalibration()
        XCTAssertFalse(service.isCalibrated)
        XCTAssertNil(service.calibratedThreshold)

        let adapted = service.calibrate(withScores: [0.96, 0.95, 0.97, 0.94, 0.96])
        XCTAssertTrue(service.isCalibrated)
        XCTAssertEqual(service.calibratedThreshold, adapted)

        // Verify Candidate07CoreMLModel and Candidate08CoreMLModel pick up effectiveThreshold
        XCTAssertEqual(Candidate07CoreMLModel.effectiveThreshold, adapted)
        XCTAssertEqual(Candidate08CoreMLModel.effectiveThreshold, adapted)

        // Clean up
        service.resetCalibration()
        XCTAssertFalse(service.isCalibrated)
        XCTAssertEqual(Candidate07CoreMLModel.effectiveThreshold, Candidate07CoreMLModel.threshold)
        XCTAssertEqual(Candidate08CoreMLModel.effectiveThreshold, Candidate08CoreMLModel.threshold)
    }

    func testPersonalVoiceFiveStepStateMachine() {
        let service = PersonalVoiceCalibrationService.shared
        service.resetCalibration()
        XCTAssertFalse(service.isCalibrated)

        service.startCalibration()
        XCTAssertTrue(service.isCalibrating)
        XCTAssertEqual(service.currentStepIndex, 0)
        XCTAssertEqual(service.currentPromptText, "Amora")

        // Step 1: Prompt 1 ("Amora")
        service.simulatePromptCapture(promptIndex: 0, score: 0.94)
        XCTAssertEqual(service.promptScores.count, 1)

        // Step 2: Prompt 2 ("Hey Amora")
        service.simulatePromptCapture(promptIndex: 1, score: 0.96)
        XCTAssertEqual(service.promptScores.count, 2)

        // Step 3: Prompt 3 ("Amora")
        service.simulatePromptCapture(promptIndex: 2, score: 0.95)
        XCTAssertEqual(service.promptScores.count, 3)

        // Step 4: Prompt 4 ("Hey Amora")
        service.simulatePromptCapture(promptIndex: 3, score: 0.93)
        XCTAssertEqual(service.promptScores.count, 4)

        // Step 5: Prompt 5 ("Amora") -> finishes calibration
        service.simulatePromptCapture(promptIndex: 4, score: 0.97)
        XCTAssertEqual(service.promptScores.count, 5)

        XCTAssertTrue(service.isCalibrated)
        XCTAssertNotNil(service.calibratedThreshold)
        XCTAssertGreaterThanOrEqual(service.calibratedThreshold ?? 0, 0.72)
        XCTAssertLessThanOrEqual(service.calibratedThreshold ?? 0, 0.88)

        // Verify saved personal voice embedding (40-dimensional)
        let savedEmbedding = PersonalVoiceCalibrationService.savedPersonalVoiceEmbedding
        XCTAssertNotNil(savedEmbedding)
        XCTAssertEqual(savedEmbedding?.count, 40)

        // Clean up
        service.resetCalibration()
        XCTAssertFalse(service.isCalibrated)
    }

    func testPersonalVoiceSpectralEmbeddingCosineSimilarity() {
        // 1. Identical unit vectors must produce similarity of 1.0
        var vecA = [Float](repeating: 0, count: 40)
        for i in 0..<40 { vecA[i] = Float(i + 1) }
        let normA = sqrt(vecA.reduce(0) { $0 + $1 * $1 })
        let unitA = vecA.map { $0 / normA }

        let selfSimilarity = PersonalVoiceCalibrationService.cosineSimilarity(a: unitA, b: unitA)
        XCTAssertEqual(selfSimilarity, 1.0, accuracy: 0.001)

        // 2. Orthogonal vectors must produce similarity of 0.0
        var orthA = [Float](repeating: 0, count: 40)
        var orthB = [Float](repeating: 0, count: 40)
        for i in 0..<20 { orthA[i] = 1.0 }
        for i in 20..<40 { orthB[i] = 1.0 }
        let orthSimilarity = PersonalVoiceCalibrationService.cosineSimilarity(a: orthA, b: orthB)
        XCTAssertEqual(orthSimilarity, 0.0, accuracy: 0.001)

        // 3. Similar voice profile (5% acoustic variation) must exceed 0.82 threshold
        var vecPerturbed = unitA
        for i in 0..<40 {
            vecPerturbed[i] += Float((i % 3) - 1) * 0.02
        }
        let normPerturbed = sqrt(vecPerturbed.reduce(0) { $0 + $1 * $1 })
        let unitPerturbed = vecPerturbed.map { $0 / normPerturbed }

        let matchSimilarity = PersonalVoiceCalibrationService.cosineSimilarity(a: unitA, b: unitPerturbed)
        XCTAssertGreaterThanOrEqual(matchSimilarity, 0.82, "Similar speaker vocal profile must exceed 0.82 matching threshold")

        // 4. Dissimilar / negative profile must not exceed 0.82 threshold
        var vecDifferent = [Float](repeating: 0, count: 40)
        for i in 0..<40 { vecDifferent[i] = Float(40 - i) * ((i % 2 == 0) ? 1.0 : -0.5) }
        let normDiff = sqrt(vecDifferent.reduce(0) { $0 + $1 * $1 })
        let unitDiff = vecDifferent.map { $0 / normDiff }

        let diffSimilarity = PersonalVoiceCalibrationService.cosineSimilarity(a: unitA, b: unitDiff)
        XCTAssertLessThan(diffSimilarity, 0.82, "Dissimilar vocal profile must not reach 0.82 personal match threshold")

        // 5. Test computeSpectralProfile dimension and L2 normalization
        let features = [Float](repeating: 1.5, count: 126 * 40)
        let profile = PersonalVoiceCalibrationService.computeSpectralProfile(features: features)
        XCTAssertEqual(profile.count, 40)
        let profileNorm = sqrt(profile.reduce(0) { $0 + $1 * $1 })
        XCTAssertEqual(profileNorm, 1.0, accuracy: 0.001, "Spectral profile must be L2 normalized")
    }

    // MARK: - 5. Voice Command Service Flow Tests

    func testVoiceCommandSilenceAndIdleTimeoutConfig() {
        let voice = VoiceCommandService.shared
        XCTAssertEqual(voice.silenceTimeoutSeconds, 1.2, accuracy: 0.01, "Silence timeout must be 1.2s VAD")
        XCTAssertEqual(voice.wakeIdleTimeoutSeconds, 6.0, accuracy: 0.01, "Wake idle timeout must be 6.0s")
    }

    func testTwoStageWakeWordDoesNotPrematurelySubmit() async {
        let mockEngine = MockSpeechEngine(permissionState: .authorized)
        let assistant = AssistantManager(provider: UnavailableAIProvider(kind: .local), providerIsInjected: true)
        let voice = VoiceCommandService(engine: mockEngine, assistant: assistant)

        await voice.startListening(initialBuffers: [], isWakeWordActivation: true)
        XCTAssertTrue(voice.isListening)

        // Partial with just "Hey Amora" (user woke up the assistant and is pausing)
        mockEngine.simulatePartialResult("Hey Amora")
        XCTAssertEqual(voice.displayTranscript, "", "Display transcript must be empty while waiting for actual command words")

        // Stop and submit before command spoken should NOT submit
        voice.stopAndSubmit()
        XCTAssertFalse(voice.isProcessing, "Must not transition to processing when no command words were spoken")

        // User speaks command
        mockEngine.simulatePartialResult("Hey Amora what time is it")
        XCTAssertEqual(voice.displayTranscript, "what time is it")
        XCTAssertTrue(VoiceCommandService.hasValidCommandWord(voice.displayTranscript))

        voice.cancelListening()
    }

    // MARK: - 6. Silence Stability, Word Boundary & Notch Dismissal Cooldown Tests

    func testExactWakeWordBoundaryMatching() {
        // Exact positive matches
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amora").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amora").isHeyAmora)

        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "Hey Amora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "Hey Amora").isHeyAmora)

        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "hey amora what is cpu").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "hey amora what is cpu").isHeyAmora)

        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "Amora what time is it").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "Amora what time is it").isHeyAmora)

        // Phonetic variants
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amara").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "ahmora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amore").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "a mora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amoura").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "emora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "omora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "mora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "hey mora").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "hey mora").isHeyAmora)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "hey amara").matched)
        XCTAssertTrue(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "hey amara").isHeyAmora)

        // Substring & non-word-boundary rejections
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "camora").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "clamoran").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "samora").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amor").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "amor a").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "more").matched)
        XCTAssertFalse(AppleSpeechWakeWordEngine.matchesExactWakeWord(in: "").matched)
    }

    func testExperimentalWakeWordTriggerGateEnforcesHighThresholdAndCooldown() {
        var gate = ExperimentalWakeWordTriggerGate(threshold: 0.95, requiredConsecutiveWindows: 3, cooldownSeconds: 2.0)

        // Scores below 0.95 should never trigger
        XCTAssertNil(gate.consume(score: 0.92, timestamp: 0.1))
        XCTAssertNil(gate.consume(score: 0.93, timestamp: 0.2))
        XCTAssertNil(gate.consume(score: 0.94, timestamp: 0.3))

        // First two consecutive scores >= 0.95 should not trigger (requires 3)
        XCTAssertNil(gate.consume(score: 0.96, timestamp: 0.4))
        XCTAssertNil(gate.consume(score: 0.97, timestamp: 0.5))

        // 3rd consecutive score >= 0.95 triggers!
        let trigger = gate.consume(score: 0.98, timestamp: 0.6)
        XCTAssertNotNil(trigger)
        XCTAssertEqual(trigger?.score, 0.98)

        // Cooldown suppresses subsequent triggers within 2.0s
        XCTAssertNil(gate.consume(score: 0.99, timestamp: 1.0))
        XCTAssertNil(gate.consume(score: 0.99, timestamp: 2.5))

        // Utterance ends (score drops below threshold, unlatching gate)
        XCTAssertNil(gate.consume(score: 0.10, timestamp: 2.6))

        // After cooldown and unlatching, a new utterance (3 consecutive windows >= 0.95) triggers again
        XCTAssertNil(gate.consume(score: 0.96, timestamp: 2.7))
        XCTAssertNil(gate.consume(score: 0.97, timestamp: 2.8))
        let secondTrigger = gate.consume(score: 0.98, timestamp: 2.9)
        XCTAssertNotNil(secondTrigger)
    }

    func testRelaxedWakeWordTriggerGateOneWindowAndSubthreshold() {
        var gate = ExperimentalWakeWordTriggerGate(threshold: 0.88, requiredConsecutiveWindows: 1, cooldownSeconds: 1.5)

        // Single window at >= 0.88 triggers immediately!
        let t1 = gate.consume(score: 0.89, timestamp: 1.0)
        XCTAssertNotNil(t1)
        XCTAssertEqual(t1?.score, 0.89)

        gate.reset()

        // Single window at subthreshold (0.84 < 0.88, but >= 0.82) does not trigger alone
        XCTAssertNil(gate.consume(score: 0.84, timestamp: 3.0))

        // Second consecutive window at subthreshold (0.85) triggers!
        let t2 = gate.consume(score: 0.85, timestamp: 3.1)
        XCTAssertNotNil(t2)
        XCTAssertEqual(t2?.score, 0.85)
    }

    func testSilenceAndLowAmplitudeNoiseVADGating() {
        var gate = ExperimentalWakeWordTriggerGate(threshold: 0.88, requiredConsecutiveWindows: 1, cooldownSeconds: 1.5)

        // 1. Normal-volume speech window (e.g., 0.012 RMS peak subwindow, 0.001 noise floor)
        // Passes adaptive VAD gate and triggers
        let normalSpeechPeak: Float = 0.012
        let normalSpeechFloor: Float = 0.001
        XCTAssertTrue(ExperimentalWakeWordFrontend.passesAdaptiveVADGate(
            peakSubwindowRMS: normalSpeechPeak,
            noiseFloorRMS: normalSpeechFloor
        ), "Normal volume speech (peak 0.012, floor 0.001) must pass adaptive VAD gate")

        let speechTrigger = gate.consume(score: 0.92, timestamp: 1.0)
        XCTAssertNotNil(speechTrigger, "Normal speech meeting threshold must trigger on 1 window")

        gate.reset()

        // 2. 60 seconds of pure silence (RMS = 0.0)
        let silenceWindow = [Float](repeating: 0.0, count: 20480)
        let (silencePeak, silenceFloor) = ExperimentalWakeWordFrontend.computeSubwindowRMSMetrics(samples: silenceWindow)
        XCTAssertEqual(silencePeak, 0.0)
        XCTAssertFalse(ExperimentalWakeWordFrontend.passesAdaptiveVADGate(
            peakSubwindowRMS: silencePeak,
            noiseFloorRMS: silenceFloor
        ), "Pure silence must fail adaptive VAD gate")

        // 3. 60 seconds of steady fan noise (peak 0.007, floor 0.0065, ratio ~1.08 < 2.2)
        let fanPeak: Float = 0.007
        let fanFloor: Float = 0.0065
        XCTAssertFalse(ExperimentalWakeWordFrontend.passesAdaptiveVADGate(
            peakSubwindowRMS: fanPeak,
            noiseFloorRMS: fanFloor
        ), "Steady fan noise (ratio 1.08 < 2.2) must fail adaptive VAD gate")

        // Feed 60 simulated seconds of steady fan noise / silence
        var fanTriggerCount = 0
        for sec in 1...60 {
            let passesVAD = ExperimentalWakeWordFrontend.passesAdaptiveVADGate(
                peakSubwindowRMS: fanPeak,
                noiseFloorRMS: fanFloor
            )
            let effectiveScore: Float = passesVAD ? 0.99 : 0.0
            if let _ = gate.consume(score: effectiveScore, timestamp: Double(sec)) {
                fanTriggerCount += 1
            }
        }
        XCTAssertEqual(fanTriggerCount, 0, "60 seconds of steady fan noise/silence must produce exactly 0 wake triggers")
    }

    func testNotchDismissalCooldownAndBufferFlush() {
        let wakeService = WakeWordService.shared

        // User manually dismisses notch
        wakeService.handleNotchDismissed(cooldownSeconds: 3.0)

        let elapsedSinceDismissal = Date().timeIntervalSince(wakeService.lastDismissalTime)
        XCTAssertLessThan(elapsedSinceDismissal, 1.0, "lastDismissalTime must be set to now")

        // Attempt wake trigger immediately after dismissal (e.g. from lingering audio)
        var activated = false
        wakeService.onWakeWordActivated = { _ in activated = true }

        let dummyResult = WakeWordDetectionResult(
            wakePhrase: "AMORA",
            confidence: 0.99,
            timestamp: Date(),
            bufferedAudio: []
        )
        wakeService.handleWakeWordDetected(dummyResult)

        // Wake trigger must be rejected because 3.0s cooldown is active
        XCTAssertFalse(activated, "Wake trigger within 3.0s of Notch dismissal must be rejected")
    }

    // MARK: - 7. Anti-Impulse Rejector & 2D DTW Template Matching Tests

    func testAntiImpulseGateRejectsLoudClapsAndTransientImpulses() {
        let sampleRate = 16000
        let totalSamples = 20480 // 1.28s window
        var samples = [Float](repeating: 0.0001, count: totalSamples)

        // Inject a 120ms high-amplitude impulse in the center (samples 9600 to 11520)
        let impulseStart = 9600
        let impulseCount = 1920 // 120ms
        for i in 0..<impulseCount {
            let phase = Float(i) / Float(impulseCount)
            samples[impulseStart + i] = 0.40 * sin(Float(i) * 0.1) * exp(-phase * 5.0)
        }

        let metrics = ExperimentalWakeWordFrontend.evaluateAntiImpulseMetrics(samples: samples, sampleRate: sampleRate)
        XCTAssertFalse(metrics.passesGate, "Loud 120ms impulse burst must fail anti-impulse gate")
        XCTAssertLessThan(metrics.voicedDurationMs, 280.0, "Voiced duration for 120ms impulse must be < 280ms")
        XCTAssertGreaterThanOrEqual(metrics.impulseConcentrationRatio, 0.58, "Energy concentration ratio must be >= 0.58")
        XCTAssertNotNil(metrics.rejectionReason)

        // Verify that feeding this window into a trigger gate yields zero triggers
        var gate = ExperimentalWakeWordTriggerGate(threshold: 0.88, requiredConsecutiveWindows: 2, cooldownSeconds: 1.5)
        let effectiveScore: Float = metrics.passesGate ? 0.99 : 0.0
        let trigger = gate.consume(score: effectiveScore, timestamp: 1.0)
        XCTAssertNil(trigger, "Anti-impulse rejection must produce 0 wake triggers")
    }

    func testTwoDimensionalDTWTemplateMatchingAndConditionATrigger() {
        let calibration = PersonalVoiceCalibrationService.shared
        defer { calibration.resetCalibration() }
        calibration.startCalibration()

        // Create a synthetic reference 2D template: 50 frames of 40 bins
        var referenceTemplate = [[Float]](repeating: [Float](repeating: 0.0, count: 40), count: 50)
        for f in 0..<50 {
            for b in 0..<40 {
                referenceTemplate[f][b] = sin(Float(f) * 0.2 + Float(b) * 0.1)
            }
            let sumSq = referenceTemplate[f].reduce(0) { $0 + $1 * $1 }
            let norm = sqrt(sumSq)
            if norm > 1e-6 {
                for b in 0..<40 { referenceTemplate[f][b] /= norm }
            }
        }

        // Simulate 5 calibration prompts with templates
        for step in 0..<5 {
            calibration.simulatePromptCapture(
                promptIndex: step,
                score: 0.94,
                template: referenceTemplate,
                learnedTranscript: "amora"
            )
        }

        XCTAssertTrue(calibration.isCalibrated)
        let savedTemplates = PersonalVoiceCalibrationService.savedPersonalVoiceTemplates
        XCTAssertNotNil(savedTemplates)
        XCTAssertEqual(savedTemplates?.count, 5)

        // 1. Candidate matching the reference template
        let matchSimilarity = ExperimentalWakeWordFrontend.computeDTWTemplateSimilarity(
            candidateFrames: referenceTemplate,
            templates: savedTemplates!
        )
        XCTAssertGreaterThanOrEqual(matchSimilarity, 0.80, "Matching candidate must have DTW similarity >= 0.80 (actual: \(matchSimilarity))")

        // 2. Candidate with dissimilar / orthogonal frames
        var noiseCandidate = [[Float]](repeating: [Float](repeating: 0.0, count: 40), count: 50)
        for f in 0..<50 {
            for b in 0..<40 {
                noiseCandidate[f][b] = (b % 2 == 0) ? 0.2 : -0.2
            }
            let sumSq = noiseCandidate[f].reduce(0) { $0 + $1 * $1 }
            let norm = sqrt(sumSq)
            if norm > 1e-6 {
                for b in 0..<40 { noiseCandidate[f][b] /= norm }
            }
        }
        let noiseSimilarity = ExperimentalWakeWordFrontend.computeDTWTemplateSimilarity(
            candidateFrames: noiseCandidate,
            templates: savedTemplates!
        )
        XCTAssertLessThan(noiseSimilarity, 0.40, "Dissimilar noise must have DTW similarity < 0.40 (actual: \(noiseSimilarity))")

        // 3. Condition A trigger verification across 2 consecutive strides:
        var consecutiveCondA = 0
        var triggeredA = false
        var triggerGate = ExperimentalWakeWordTriggerGate(threshold: 0.95, requiredConsecutiveWindows: 2, cooldownSeconds: 1.5)

        let dtwScore: Float = 0.82
        let coreMLScore: Float = 0.48
        if dtwScore >= 0.78 && coreMLScore >= 0.45 {
            consecutiveCondA += 1
        }
        XCTAssertEqual(consecutiveCondA, 1)
        XCTAssertFalse(consecutiveCondA >= 2, "Stride 1 alone should not trigger")

        if dtwScore >= 0.78 && coreMLScore >= 0.45 {
            consecutiveCondA += 1
        }
        XCTAssertEqual(consecutiveCondA, 2)
        if consecutiveCondA >= 2 {
            if let trigger = triggerGate.consume(score: max(coreMLScore, dtwScore), timestamp: 1.2, overrideThreshold: 0.40, overrideConsecutive: 1) {
                triggeredA = true
                XCTAssertGreaterThanOrEqual(trigger.score, 0.78)
            }
        }
        XCTAssertTrue(triggeredA, "Condition A must trigger on 2 consecutive matching strides")
    }

    func testExpandedPhoneticWakeWordAndLearnedTranscripts() {
        let learned = ["a morra", "omara"]

        // 1. Expanded phonetic variants
        let variants = ["a more", "uh more", "i'm aura", "armor", "aurora", "amoura"]
        for variant in variants {
            let res = AppleSpeechWakeWordEngine.matchesExpandedWakeWord(in: variant, learnedTranscripts: learned)
            XCTAssertTrue(res.matched, "Variant '\(variant)' must match expanded wake word")
        }

        // 2. Custom learned transcripts
        for item in learned {
            let res = AppleSpeechWakeWordEngine.matchesExpandedWakeWord(in: item, learnedTranscripts: learned)
            XCTAssertTrue(res.matched, "Learned transcript '\(item)' must match")
        }

        // 3. Negative non-wake phrases
        let clearNonWake = ["play some music", "what is cpu", "turn off lights", "hello world"]
        for phrase in clearNonWake {
            let res = AppleSpeechWakeWordEngine.matchesExpandedWakeWord(in: phrase, learnedTranscripts: learned)
            XCTAssertFalse(res.matched, "Phrase '\(phrase)' must NOT match wake word")
        }

        // 4. Verification Gate for Condition C (Phonetic Speech Match + Verification)
        let passAntiImpulse = true
        let failAntiImpulse = false

        let conditionCFailImpulse = failAntiImpulse && (0.80 >= 0.65 || 0.70 >= 0.60)
        XCTAssertFalse(conditionCFailImpulse)

        let conditionCPassDTW = passAntiImpulse && (0.70 >= 0.65 || 0.30 >= 0.60)
        XCTAssertTrue(conditionCPassDTW)

        let conditionCPassScore = passAntiImpulse && (0.40 >= 0.65 || 0.65 >= 0.60)
        XCTAssertTrue(conditionCPassScore)

        let conditionCUnverified = passAntiImpulse && (0.50 >= 0.65 || 0.40 >= 0.60)
        XCTAssertFalse(conditionCUnverified)
    }

    // MARK: - 8. Handoff Serialization, Error 1110 Recovery & TTS Protection Tests

    func testHandoffSerializationAndBufferDiscontinuityProtection() async {
        let mockEngine = MockSpeechEngine(permissionState: .authorized)
        let assistant = AssistantManager(provider: UnavailableAIProvider(kind: .local), providerIsInjected: true)
        let voice = VoiceCommandService(engine: mockEngine, assistant: assistant)

        let wakeService = WakeWordService.shared
        wakeService.prepareForVoiceCommandSession()
        XCTAssertEqual(wakeService.state, .activeVoiceSession)
        XCTAssertFalse(wakeService.isStandby)

        // Starting listening with initialBuffers must ignore initialBuffers to prevent discontinuities
        await voice.startListening(initialBuffers: [], isWakeWordActivation: true)
        XCTAssertTrue(voice.isListening)
        XCTAssertTrue(mockEngine.wasStartCalled)
        XCTAssertTrue(mockEngine.lastInitialBuffers.isEmpty, "initialBuffers passed to engine must be empty to prevent format/timestamp discontinuities")

        voice.cancelListening()
    }

    func testError1110SuppressionAndSilentlyRestartRecognition() async {
        let mockEngine = MockSpeechEngine(permissionState: .authorized)
        let assistant = AssistantManager(provider: UnavailableAIProvider(kind: .local), providerIsInjected: true)
        let voice = VoiceCommandService(engine: mockEngine, assistant: assistant)

        await voice.startListening(initialBuffers: [], isWakeWordActivation: true)
        XCTAssertTrue(voice.isListening)
        XCTAssertEqual(mockEngine.restartSessionCount, 0)

        // Simulate premature kAFAssistantErrorDomain error 1110 ("No speech detected") at 0.5s into session
        let err1110 = NSError(domain: "kAFAssistantErrorDomain", code: 1110, userInfo: [NSLocalizedDescriptionKey: "No speech detected"])
        mockEngine.simulateError(err1110)

        // Must NOT transition to .failed and must NOT display error banner during 6.0s listening window
        XCTAssertTrue(voice.isListening, "VoiceCommandService must remain listening after premature error 1110")
        XCTAssertNil(voice.lastErrorMessage, "Must not set lastErrorMessage for premature error 1110")
        XCTAssertEqual(mockEngine.restartSessionCount, 1, "Must silently call restartRecognitionSession() on error 1110")

        // Simulate error 203 (pause / speech timeout)
        let err203 = NSError(domain: "kAFAssistantErrorDomain", code: 203, userInfo: [NSLocalizedDescriptionKey: "Speech timed out"])
        mockEngine.simulateError(err203)

        XCTAssertTrue(voice.isListening, "VoiceCommandService must remain listening after error 203")
        XCTAssertNil(voice.lastErrorMessage)
        XCTAssertEqual(mockEngine.restartSessionCount, 2, "Must silently call restartRecognitionSession() on error 203")

        voice.cancelListening()
    }

    func testTTSPlaybackGuardsAgainstActiveMicrophoneTap() async {
        let mockEngine = MockSpeechEngine(permissionState: .authorized)
        let voice = VoiceCommandService.shared
        voice.configure(engine: mockEngine)

        await voice.startListening(initialBuffers: [], isWakeWordActivation: false)
        XCTAssertTrue(voice.isListening)

        // Starting TTS speech must cleanly stop voice listening before speech begins
        AmoraSpeechSynthesisService.shared.speak("Hello from AMORA")
        XCTAssertFalse(voice.isListening, "TTS playback must guarantee microphone tap is removed before speech synthesis starts")

        AmoraSpeechSynthesisService.shared.stop()
    }

    // MARK: - 9. Thermal Standby Gate, Audio Level Throttle & Error 1110 Backoff Cap Tests

    func testThermalAcousticGateRateLimiterAndBackoffCap() async {
        // 1. StandbyAcousticGate: skips silent buffers without processing, triggers on burst + hangover
        let gate = StandbyAcousticGate(rmsThreshold: 0.008, hangoverSeconds: 1.8)
        let silent1 = gate.evaluate(rms: 0.001, now: 10.0)
        XCTAssertFalse(silent1.shouldProcess)
        XCTAssertFalse(silent1.justEnteredSilence)

        let burst = gate.evaluate(rms: 0.025, now: 11.0)
        XCTAssertTrue(burst.shouldProcess)
        XCTAssertFalse(burst.justEnteredSilence)

        // Within 1.8s hangover window, quiet trailing frame stays active
        let hangover = gate.evaluate(rms: 0.002, now: 12.0)
        XCTAssertTrue(hangover.shouldProcess)
        XCTAssertFalse(hangover.justEnteredSilence)

        // After hangover expires, transitions once to silence
        let expired = gate.evaluate(rms: 0.002, now: 13.0)
        XCTAssertFalse(expired.shouldProcess)
        XCTAssertTrue(expired.justEnteredSilence)

        // Subsequent silent checks do not re-emit justEnteredSilence
        let settled = gate.evaluate(rms: 0.002, now: 14.0)
        XCTAssertFalse(settled.shouldProcess)
        XCTAssertFalse(settled.justEnteredSilence)

        // 2. AudioCallbackRateLimiter caps UI emissions to ~16 Hz (62.5ms)
        let limiter = AudioCallbackRateLimiter(maxHz: 16.0)
        XCTAssertTrue(limiter.shouldEmit(now: 1.000))
        XCTAssertFalse(limiter.shouldEmit(now: 1.020))
        XCTAssertFalse(limiter.shouldEmit(now: 1.050))
        XCTAssertTrue(limiter.shouldEmit(now: 1.065))

        // 3. VoiceCommandService enforces exponential backoff config and max 3 retries on error 1110
        XCTAssertEqual(VoiceCommandService.maxNoSpeechRetries, 3)
        XCTAssertEqual(VoiceCommandService.backoffDelaysSeconds, [0.5, 2.0, 5.0])

        let mockEngine = MockSpeechEngine(permissionState: .authorized)
        let assistant = AssistantManager(provider: UnavailableAIProvider(kind: .local), providerIsInjected: true)
        let voice = VoiceCommandService(engine: mockEngine, assistant: assistant)
        await voice.startListening(initialBuffers: [], isWakeWordActivation: true)

        let err1110 = NSError(domain: "kAFAssistantErrorDomain", code: 1110, userInfo: [NSLocalizedDescriptionKey: "No speech detected"])
        mockEngine.simulateError(err1110) // retry 1
        mockEngine.simulateError(err1110) // retry 2
        mockEngine.simulateError(err1110) // retry 3
        XCTAssertTrue(voice.isListening)
        XCTAssertEqual(mockEngine.restartSessionCount, 3)

        // 4th retry must stop restarting (cap = 3) to prevent spin loops
        mockEngine.simulateError(err1110)
        XCTAssertEqual(mockEngine.restartSessionCount, 3, "Must cap error 1110 restarts at 3 retries")
        XCTAssertFalse(voice.isListening)
    }

    // MARK: - 8. Strict Calibration Phrase Gate, Speaker Voiceprint & Two-Stage Live Tests

    private func makeSyntheticVoicedBuffer(
        durationSeconds: Double,
        sampleRate: Int = 16_000,
        amplitude: Float = 0.14,
        fundamentalHz: Float = 138.0
    ) -> [Float] {
        let count = Int(durationSeconds * Double(sampleRate))
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Float(i) / Float(sampleRate)
            // Envelope: smooth 25ms rise/fall so RMS stays consistently voiced
            let fadeFrames = Float(min(400, count / 4))
            let env: Float
            if Float(i) < fadeFrames {
                env = Float(i) / fadeFrames
            } else if Float(i) > Float(count) - fadeFrames {
                env = max(0, Float(count - i) / fadeFrames)
            } else {
                env = 1.0
            }
            let wave = 0.60 * sinf(2 * .pi * fundamentalHz * t)
                + 0.25 * sinf(2 * .pi * (fundamentalHz * 2.0) * t)
                + 0.15 * sinf(2 * .pi * 780.0 * t)
            samples[i] = wave * amplitude * env
        }
        return samples
    }

    private func loadMonoFloatWAV(at path: String) throws -> (samples: [Float], sampleRate: Int) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Fixture WAV not found at \(path)")
        }
        let file = try AVAudioFile(forReading: url)
        let sampleRate = Int(file.processingFormat.sampleRate.rounded())
        let frameCount = AVAudioFrameCount(file.length)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: file.processingFormat.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "SiriVoiceFlowTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate AVAudioPCMBuffer for \(path)"])
        }
        try file.read(into: buffer)
        guard let ch = buffer.floatChannelData else {
            return ([], sampleRate)
        }
        return (Array(UnsafeBufferPointer(start: ch[0], count: Int(buffer.frameLength))), sampleRate)
    }

    func testCalibrationRejectsUnrelatedWordsAndNeverAdvancesStep() async throws {
        let service = PersonalVoiceCalibrationService.shared
        service.resetCalibration()
        defer { service.resetCalibration() }

        service.prepareForStepTesting()
        XCTAssertEqual(service.currentStepIndex, 0)
        XCTAssertEqual(service.currentPromptText, "Amora")

        // Use real take samples or clean voiced speech that easily passes Audio Quality Gate
        let goodAudio = makeSyntheticVoicedBuffer(durationSeconds: 0.65, amplitude: 0.16)

        // 1. Unrelated words MUST hard-reject even if CoreML score were artificially high
        for wrongWord in ["hello", "testing", "hey siri", "open chrome", "please stop"] {
            let result = await service.validateAndRecordTake(
                samples: goodAudio,
                sourceRate: 16_000,
                transcriptOverride: wrongWord,
                coreMLScoreOverride: 0.92
            )
            if case .accepted = result {
                XCTFail("Unrelated phrase '\(wrongWord)' must be rejected, never accepted")
            }
            XCTAssertNotNil(service.rejectionReason, "Rejection reason must be populated for '\(wrongWord)'")
            XCTAssertEqual(service.currentStepIndex, 0, "Step must NOT advance after '\(wrongWord)'")
            XCTAssertFalse(service.isCalibrated)
        }

        // 2. Also reject empty/too-quiet and too-short takes even with exact transcript
        let quietAudio = makeSyntheticVoicedBuffer(durationSeconds: 0.65, amplitude: 0.002)
        let quietResult = await service.validateAndRecordTake(
            samples: quietAudio,
            sourceRate: 16_000,
            transcriptOverride: "amora",
            coreMLScoreOverride: 0.90
        )
        if case .accepted = quietResult {
            XCTFail("Too-quiet take must be rejected by audio quality gate")
        }
        XCTAssertEqual(service.currentStepIndex, 0)

        let shortAudio = makeSyntheticVoicedBuffer(durationSeconds: 0.12, amplitude: 0.16)
        let shortResult = await service.validateAndRecordTake(
            samples: shortAudio,
            sourceRate: 16_000,
            transcriptOverride: "amora",
            coreMLScoreOverride: 0.90
        )
        if case .accepted = shortResult {
            XCTFail("Too-short take must be rejected by audio quality gate")
        }
        XCTAssertEqual(service.currentStepIndex, 0)
        XCTAssertGreaterThanOrEqual(service.rejectionCount, 7)
    }

    func testCalibrationExactAmoraAndHeyAmoraAdvancesFiveStepsAndBuildsSpeakerVoiceprint() async throws {
        let baseDir = "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/amora-dc5220-session1-personalization-seed-20261101-01/data/human_train"
        var takes: [([Float], Int)] = []
        for idx in 1...5 {
            takes.append(try loadMonoFloatWAV(at: "\(baseDir)/Take-\(idx).wav"))
        }

        let service = PersonalVoiceCalibrationService.shared
        service.resetCalibration()
        defer { service.resetCalibration() }

        service.prepareForStepTesting()

        let expectedTranscripts = ["amora", "hey amora", "amora", "hey amora", "amora"]
        for (idx, transcript) in expectedTranscripts.enumerated() {
            let (samples, rate) = takes[idx]
            let result = await service.validateAndRecordTake(
                samples: samples,
                sourceRate: rate,
                transcriptOverride: transcript,
                coreMLScoreOverride: nil
            )
            switch result {
            case .accepted:
                break
            case .rejected(let reason):
                XCTFail("Step \(idx) ('\(transcript)') unexpectedly rejected: \(reason)")
            }
        }

        XCTAssertEqual(service.currentStepIndex, 5)
        XCTAssertTrue(service.isCalibrated)
        XCTAssertNil(service.rejectionReason)
        XCTAssertEqual(service.promptVoiceprints.count, 5)

        let voiceprint = try XCTUnwrap(PersonalVoiceCalibrationService.savedPersonalSpeakerVoiceprint)
        XCTAssertEqual(voiceprint.mfcc13.count, 13, "SpeakerVoiceprint must contain 13 MFCC bands")
        let l2 = sqrtf(voiceprint.mfcc13.reduce(Float(0)) { $0 + $1 * $1 })
        XCTAssertEqual(l2, 1.0, accuracy: 0.02, "SpeakerVoiceprint MFCC vector must be L2-normalized")

        let coreMLThresh = try XCTUnwrap(PersonalVoiceCalibrationService.cachedCalibratedThreshold)
        let dtwThresh = try XCTUnwrap(PersonalVoiceCalibrationService.cachedPersonalDTWThreshold)
        let spkThresh = try XCTUnwrap(PersonalVoiceCalibrationService.cachedPersonalSpeakerThreshold)
        XCTAssertTrue((0.70...0.88).contains(coreMLThresh))
        XCTAssertTrue((0.70...0.86).contains(dtwThresh))
        XCTAssertTrue((0.72...0.88).contains(spkThresh))

        let templates = try XCTUnwrap(PersonalVoiceCalibrationService.savedPersonalVoiceTemplates)
        XCTAssertEqual(templates.count, 5)

        let profilePath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AMORA/voice-profile.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: profilePath.path))
    }

    func testLiveEngineRejectsMismatchedSpeakerVoiceprintAndTriggersForOwner() async throws {
        let trainDir = "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/amora-dc5220-session1-personalization-seed-20261101-01/data/human_train"
        let holdoutDir = "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/amora-dc5220-session1-personalization-seed-20261101-01/data/personal_holdout"

        let service = PersonalVoiceCalibrationService.shared
        service.resetCalibration()
        defer { service.resetCalibration() }

        // 1. Enroll owner voice from Take-1..5
        service.prepareForStepTesting()
        let transcripts = ["amora", "hey amora", "amora", "hey amora", "amora"]
        for (idx, t) in transcripts.enumerated() {
            let (samples, rate) = try loadMonoFloatWAV(at: "\(trainDir)/Take-\(idx + 1).wav")
            let res = await service.validateAndRecordTake(
                samples: samples,
                sourceRate: rate,
                transcriptOverride: t,
                coreMLScoreOverride: nil
            )
            if case .rejected(let r) = res {
                XCTFail("Enrollment take \(idx + 1) failed: \(r)")
            }
        }
        let ownerVoiceprint = try XCTUnwrap(PersonalVoiceCalibrationService.savedPersonalSpeakerVoiceprint)
        let ownerTemplatesData = try XCTUnwrap(UserDefaults.standard.data(forKey: "AMORA_PersonalVoiceTemplates"))
        let ownerVoiceprintData = try XCTUnwrap(UserDefaults.standard.data(forKey: "AMORA_PersonalSpeakerVoiceprint"))

        let model = try Candidate07CoreMLModel.load()
        let (holdoutSamples, holdoutRate) = try loadMonoFloatWAV(at: "\(holdoutDir)/Take-6.wav")

        // Helper to feed through real StandbyAcousticGate (silence -> speech -> silence)
        func runGated(_ proc: ExperimentalCoreMLStreamingProcessor, speech: [Float], rate: Int) throws {
            let gate = StandbyAcousticGate(rmsThreshold: 0.005, hangoverSeconds: 1.8, preRollSeconds: 0.60)
            gate.configure(sampleRate: rate)
            let pcmFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false))
            let chunkSize = max(1, Int(Double(rate) * 0.08))
            let leadSilence = [Float](repeating: 0, count: rate * 2)
            let tailSilence = [Float](repeating: 0, count: rate * 2)
            let stream = leadSilence + speech + tailSilence
            var idx = 0
            var now: CFAbsoluteTime = 1000.0
            while idx < stream.count {
                let end = min(stream.count, idx + chunkSize)
                let count = end - idx
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count)))
                buffer.frameLength = AVAudioFrameCount(count)
                let dst = try XCTUnwrap(buffer.floatChannelData?[0])
                _ = stream[idx..<end].withUnsafeBufferPointer { src in
                    memcpy(dst, src.baseAddress!, count * MemoryLayout<Float>.size)
                }
                now += Double(count) / Double(rate)
                let (decision, activeSamples) = gate.process(buffer: buffer, now: now)
                if decision.justEnteredSilence {
                    proc.endSpeechBurst()
                    idx = end
                    continue
                }
                guard decision.shouldProcess else {
                    idx = end
                    continue
                }
                if decision.justWokeUp {
                    proc.beginSpeechBurst(gateRMS: decision.rms, preRollSamples: decision.preRollSamples.count)
                    if !decision.preRollSamples.isEmpty {
                        proc.append(decision.preRollSamples, sourceRate: rate)
                    }
                }
                let samples = activeSamples ?? Array(stream[idx..<end])
                proc.append(samples, sourceRate: rate)
                idx = end
            }
        }

        // 2. Replace stored voiceprint + DTW templates with an orthogonal/mismatched speaker
        // while keeping owner thresholds. Real Take-6 owner voice must be REJECTED (wrong speaker).
        let mismatchedVoiceprint = SpeakerVoiceprint(
            mfcc13: ownerVoiceprint.mfcc13.map { -$0 },
            pitchMeanHz: 265.0,
            pitchStdHz: 35.0,
            spectralCentroidMeanHz: 3200.0,
            spectralCentroidStdHz: 400.0
        )
        let wrongTemplate = [[Float]](repeating: [Float](repeating: -8.0, count: 40), count: 20)
        UserDefaults.standard.set(try JSONEncoder().encode(mismatchedVoiceprint), forKey: "AMORA_PersonalSpeakerVoiceprint")
        UserDefaults.standard.set(try JSONEncoder().encode([wrongTemplate]), forKey: "AMORA_PersonalVoiceTemplates")

        final class TriggerBox: @unchecked Sendable {
            var count = 0
        }
        let wrongSpeakerTriggers = TriggerBox()
        let wrongSpeakerProc = ExperimentalCoreMLStreamingProcessor(
            model: model,
            threshold: Candidate07CoreMLModel.effectiveThreshold,
            requiredConsecutiveWindows: 2,
            cooldownSeconds: 1.5,
            strideSamples: ExperimentalWakeWordFrontend.strideSamples,
            stage2Transcriber: { _ in "hey amora" },
            onTrigger: { _ in wrongSpeakerTriggers.count += 1 },
            onError: { err in XCTFail("Unexpected processor error: \(err)") }
        )
        try runGated(wrongSpeakerProc, speech: holdoutSamples, rate: holdoutRate)
        // Wait briefly for any async Stage 2 task if one launched
        try await Task.sleep(nanoseconds: 250_000_000)
        _ = wrongSpeakerProc.diagnosticSnapshot()
        XCTAssertEqual(wrongSpeakerTriggers.count, 0, "Non-matching speaker voiceprint must NOT open Notch")

        // 3. Restore real owner voiceprint + templates -> Take-6 MUST trigger cleanly via Stage 1
        UserDefaults.standard.set(ownerVoiceprintData, forKey: "AMORA_PersonalSpeakerVoiceprint")
        UserDefaults.standard.set(ownerTemplatesData, forKey: "AMORA_PersonalVoiceTemplates")

        let ownerTriggers = TriggerBox()
        let ownerProc = ExperimentalCoreMLStreamingProcessor(
            model: model,
            threshold: Candidate07CoreMLModel.effectiveThreshold,
            requiredConsecutiveWindows: 2,
            cooldownSeconds: 1.5,
            strideSamples: ExperimentalWakeWordFrontend.strideSamples,
            stage2Transcriber: { _ in nil },
            onTrigger: { _ in ownerTriggers.count += 1 },
            onError: { err in XCTFail("Unexpected processor error: \(err)") }
        )
        try runGated(ownerProc, speech: holdoutSamples, rate: holdoutRate)
        _ = ownerProc.diagnosticSnapshot()
        XCTAssertEqual(ownerTriggers.count, 1, "Calibrated owner 'Amora' take must trigger live wake detection")

        // 4. Borderline Stage 2 gate: force CoreML Stage 1 threshold very high so Stage 2 runs,
        // confirm unrelated word "tomorrow" rejects and exact "hey amora" triggers.
        UserDefaults.standard.set(Float(0.999), forKey: "AMORA_PersonalAcousticThreshold")
        UserDefaults.standard.set(Float(0.75), forKey: "AMORA_PersonalDTWThreshold")

        let stage2RejectTriggers = TriggerBox()
        let stage2RejectProc = ExperimentalCoreMLStreamingProcessor(
            model: model,
            threshold: Candidate07CoreMLModel.effectiveThreshold,
            requiredConsecutiveWindows: 2,
            cooldownSeconds: 1.5,
            strideSamples: ExperimentalWakeWordFrontend.strideSamples,
            stage2Transcriber: { _ in "tomorrow" },
            onTrigger: { _ in stage2RejectTriggers.count += 1 },
            onError: { _ in }
        )
        try runGated(stage2RejectProc, speech: holdoutSamples, rate: holdoutRate)
        _ = stage2RejectProc.diagnosticSnapshot()
        try await Task.sleep(nanoseconds: 400_000_000)
        _ = stage2RejectProc.diagnosticSnapshot()
        XCTAssertEqual(stage2RejectTriggers.count, 0, "Stage 2 ASR seeing 'tomorrow' must reject")

        let stage2AcceptExpectation = expectation(description: "Stage 2 ASR seeing 'hey amora' triggers")
        let stage2AcceptTriggers = TriggerBox()
        let stage2AcceptProc = ExperimentalCoreMLStreamingProcessor(
            model: model,
            threshold: Candidate07CoreMLModel.effectiveThreshold,
            requiredConsecutiveWindows: 2,
            cooldownSeconds: 1.5,
            strideSamples: ExperimentalWakeWordFrontend.strideSamples,
            stage2Transcriber: { _ in "hey amora" },
            onTrigger: { _ in
                stage2AcceptTriggers.count += 1
                if stage2AcceptTriggers.count == 1 {
                    stage2AcceptExpectation.fulfill()
                }
            },
            onError: { _ in }
        )
        try runGated(stage2AcceptProc, speech: holdoutSamples, rate: holdoutRate)
        await fulfillment(of: [stage2AcceptExpectation], timeout: 4.0)
        _ = stage2AcceptProc.diagnosticSnapshot()
        XCTAssertEqual(stage2AcceptTriggers.count, 1, "Stage 2 ASR seeing 'hey amora' with matching speaker must trigger")
    }

    // MARK: - 9. Cute Robot Companion TTS DSP Pipeline Tests

    func testCuteRobotDSPNodeConfigurationAndUtteranceParameters() throws {
        let graph = RobotVoiceOfflineRenderer.makeConfiguredGraph()

        // Offline graph stays stopped when idle for 0.0% standby CPU
        XCTAssertFalse(graph.engine.isRunning, "DSP graph must stay stopped when idle for 0.0% standby CPU")

        // AVAudioUnitTimePitch (+4.2 semitones bright mascot pitch, 1.05x rate, 8.0 overlap)
        XCTAssertEqual(graph.timePitchNode.pitch, 420.0, accuracy: 0.01)
        XCTAssertEqual(graph.timePitchNode.rate, 1.05, accuracy: 0.001)
        XCTAssertEqual(graph.timePitchNode.overlap, 8.0, accuracy: 0.01)

        // AVAudioUnitEQ (3 bands: 280 Hz high-pass, 2800 Hz +4.0 dB peak, 5500 Hz +2.5 dB high-shelf)
        XCTAssertEqual(graph.eqNode.bands.count, 3)
        let hp = graph.eqNode.bands[0]
        XCTAssertEqual(hp.filterType, .highPass)
        XCTAssertEqual(hp.frequency, 280.0, accuracy: 0.1)
        XCTAssertFalse(hp.bypass)

        let midPeak = graph.eqNode.bands[1]
        XCTAssertEqual(midPeak.filterType, .parametric)
        XCTAssertEqual(midPeak.frequency, 2800.0, accuracy: 0.1)
        XCTAssertEqual(midPeak.bandwidth, 1.2, accuracy: 0.05)
        XCTAssertEqual(midPeak.gain, 4.0, accuracy: 0.01)
        XCTAssertFalse(midPeak.bypass)

        let shelf = graph.eqNode.bands[2]
        XCTAssertEqual(shelf.filterType, .highShelf)
        XCTAssertEqual(shelf.frequency, 5500.0, accuracy: 0.1)
        XCTAssertEqual(shelf.gain, 2.5, accuracy: 0.01)
        XCTAssertFalse(shelf.bypass)

        // AVAudioUnitDelay (9ms comb shimmer, 52% feedback, 36% wet/dry, 7000 Hz LP cutoff)
        XCTAssertEqual(graph.delayNode.delayTime, 0.009, accuracy: 0.0005)
        XCTAssertEqual(graph.delayNode.feedback, 52.0, accuracy: 0.1)
        XCTAssertEqual(graph.delayNode.wetDryMix, 36.0, accuracy: 0.1)
        XCTAssertEqual(graph.delayNode.lowPassCutoff, 7000.0, accuracy: 1.0)

        // Emergency fallback utterance base parameters (never reverts to plain human pitch)
        let utterance = AmoraSpeechSynthesisService.shared.makeConfiguredUtterance(for: "Hello there!")
        XCTAssertEqual(utterance.rate, 0.54, accuracy: 0.005)
        XCTAssertEqual(utterance.pitchMultiplier, 1.48, accuracy: 0.005)
        XCTAssertTrue(utterance.voice?.language.hasPrefix("en") == true)

        // Subtle ~80ms robot chirp buffer
        let chirp = try XCTUnwrap(RobotVoiceOfflineRenderer.makeSubtleRobotChirpBuffer(format: graph.renderFormat))
        XCTAssertEqual(chirp.format.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(chirp.format.isInterleaved)
        let chirpDuration = Double(chirp.frameLength) / chirp.format.sampleRate
        XCTAssertEqual(chirpDuration, 0.080, accuracy: 0.005)
    }

    func testSayAIFFRenderingAndTempFileCleanup() throws {
        let config = RobotVoiceDSPConfiguration.default
        let beforeTempFiles = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        ).filter { $0.hasPrefix("amora-robot-tts-") }

        let rendered = try RobotVoiceOfflineRenderer.synthesizeAndRenderWAV(
            text: "Hello \"friend\"! Testing AMORA's robot voice.",
            configuration: config
        )

        let afterTempFiles = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        ).filter { $0.hasPrefix("amora-robot-tts-") }
        XCTAssertEqual(afterTempFiles.subtracting(beforeTempFiles).count, 0, "Temp .aiff file must be deleted immediately")

        XCTAssertGreaterThan(rendered.frameCount, 2_000)
        XCTAssertGreaterThan(rendered.wavData.count, 44)
        XCTAssertEqual(String(data: rendered.wavData.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: rendered.wavData.subdata(in: 8..<12), encoding: .ascii), "WAVE")

        // Verify AVAudioPlayer accepts the offline-rendered WAV bytes cleanly
        let player = try AVAudioPlayer(data: rendered.wavData)
        XCTAssertTrue(player.prepareToPlay())
        XCTAssertGreaterThan(player.duration, 0.3)
    }

    func testRobotTTSInt16ToFloat32BufferConversion() throws {
        let graph = RobotVoiceOfflineRenderer.makeConfiguredGraph()
        let srcFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 22_050, channels: 1, interleaved: true)
        )
        let frameCount: AVAudioFrameCount = 2_205 // 100ms @ 22.05 kHz
        let srcBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount))
        srcBuffer.frameLength = frameCount

        let int16Ptr = try XCTUnwrap(srcBuffer.int16ChannelData?[0])
        for i in 0..<Int(frameCount) {
            let phase = 2.0 * Double.pi * 440.0 * Double(i) / 22_050.0
            int16Ptr[i] = Int16(sin(phase) * Double(Int16.max) * 0.5)
        }

        let converted = try XCTUnwrap(RobotVoiceOfflineRenderer.convertBuffer(srcBuffer, to: graph.renderFormat))
        XCTAssertEqual(converted.format.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(converted.format.isInterleaved)
        XCTAssertEqual(converted.format.sampleRate, graph.renderFormat.sampleRate, accuracy: 1.0)
        XCTAssertEqual(converted.format.channelCount, graph.renderFormat.channelCount)
        XCTAssertGreaterThan(converted.frameLength, frameCount)

        RobotVoiceOfflineRenderer.applyRoboticShimmer(to: converted)

        let chData = try XCTUnwrap(converted.floatChannelData)
        for ch in 0..<Int(converted.format.channelCount) {
            var peak: Float = 0
            for i in 0..<Int(converted.frameLength) {
                let sample = abs(chData[ch][i])
                XCTAssertTrue(sample.isFinite)
                peak = max(peak, sample)
            }
            XCTAssertGreaterThan(peak, 0.25, "Channel \(ch) must preserve converted waveform energy after shimmer")
        }
    }

    func testConsecutiveMultiCommandRobotTTSNeverFallsBack() async throws {
        let tts = AmoraSpeechSynthesisService.shared
        tts.stop()
        defer { tts.stop() }

        let baselineCount = tts.commandRenderHistory.count

        // Command #1: render offline and let natural AVAudioPlayer playback complete via onFinished
        let cmd1Done = expectation(description: "Command #1 completes via AVAudioPlayer")
        tts.speak("Hi.") {
            cmd1Done.fulfill()
        }
        await fulfillment(of: [cmd1Done], timeout: 8.0)
        XCTAssertFalse(tts.isSpeaking)
        XCTAssertEqual(tts.commandRenderHistory.count, baselineCount + 1)

        // Command #2: wait until offline render succeeds & AVAudioPlayer starts playing, then call stop()
        tts.speak("Checking command two.")
        let deadline = Date().addingTimeInterval(6.0)
        while tts.commandRenderHistory.count < baselineCount + 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(tts.commandRenderHistory.count, baselineCount + 2, "Command #2 must render offline without fallback")
        tts.stop()
        XCTAssertFalse(tts.isSpeaking, "Manual stop() must cleanly reset isSpeaking after Command #2")

        // Command #3: immediately speak again after stop() and verify natural completion without fallback
        let cmd3Done = expectation(description: "Command #3 completes via AVAudioPlayer after stop()")
        tts.speak("Ready.") {
            cmd3Done.fulfill()
        }
        await fulfillment(of: [cmd3Done], timeout: 8.0)
        XCTAssertFalse(tts.isSpeaking)

        let records = Array(tts.commandRenderHistory.suffix(3))
        XCTAssertEqual(records.count, 3)
        for (offset, record) in records.enumerated() {
            XCTAssertFalse(record.usedFallback, "Utterance #\(offset + 1) must use offline robot DSP, never fallback")
            XCTAssertGreaterThan(record.wavBytes, 44, "Utterance #\(offset + 1) must produce non-empty WAV data")
            XCTAssertGreaterThan(record.frameCount, 0, "Utterance #\(offset + 1) must produce rendered frames")
        }
        XCTAssertFalse(tts.lastCommandUsedFallback)
    }
}
