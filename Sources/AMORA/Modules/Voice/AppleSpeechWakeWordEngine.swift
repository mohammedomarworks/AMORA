import Foundation
import AVFoundation
import Speech

@MainActor
final class AppleSpeechWakeWordEngine: AmoraWakeWordEngine {
    let engineName = "Apple Speech Recognizer (On-Device Speech)"
    let wakePhrase = "AMORA"
    var sensitivity: Double = 0.7
    private(set) var isListening = false
    private(set) var isPaused = false

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private let ringBuffer = RingAudioBuffer(maxDurationSeconds: 5.0)
    private let acousticGate = StandbyAcousticGate(rmsThreshold: 0.008, hangoverSeconds: 2.5)
    private var tapRelay: AppleSpeechWakeTapRelay?

    private var restartTimer: Timer?
    private var backoffRestartTask: Task<Void, Never>?
    private var restartAttemptCount = 0
    private static let maxRestartRetries = 3
    private static let restartBackoffSeconds: [TimeInterval] = [0.5, 2.0, 5.0]
    private var onWakeWordDetectedHandler: (@MainActor (WakeWordDetectionResult) -> Void)?
    private var onErrorHandler: (@MainActor (Error) -> Void)?
    private var usesTestAudioStub = false
    private var lastTriggerTime: Date = .distantPast
    private var cooldownUntil: Date = .distantPast

    var isAvailable: Bool {
        SFSpeechRecognizer.authorizationStatus() != .denied &&
        SFSpeechRecognizer.authorizationStatus() != .restricted
    }

    init() {
        self.speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    }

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

        try startAudioEngineAndRecognition()
    }

    private func startAudioEngineAndRecognition() throws {
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw WakeWordError.engineNotAvailable("SFSpeechRecognizer is not available.")
        }

        let engine = AVAudioEngine()
        self.audioEngine = engine

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw WakeWordError.microphoneUnavailable
        }

        acousticGate.reset()
        restartAttemptCount = 0
        let relay = AppleSpeechWakeTapRelay(gate: acousticGate, ringBuffer: ringBuffer)
        self.tapRelay = relay
        let tapHandler = relay.makeTapHandler(
            onEnterSilence: { [weak self] in
                self?.teardownRecognitionSession()
            },
            onStartRecognition: { [weak self] in
                guard let self, self.isListening, !self.isPaused, self.recognitionRequest == nil else { return }
                self.startNewRecognitionSession()
            }
        )
        AudioTapBridge.installNonIsolatedTap(
            on: inputNode,
            bus: 0,
            bufferSize: 4096,
            format: format,
            handler: tapHandler
        )

        engine.prepare()
        try engine.start()
        isListening = true
        isPaused = false
        // Do NOT launch SFSpeechRecognitionTask until speech burst crosses the vDSP RMS gate
    }

    private func teardownRecognitionSession() {
        backoffRestartTask?.cancel()
        backoffRestartTask = nil
        restartTimer?.invalidate()
        restartTimer = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        tapRelay?.setRecognitionRequest(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
    }

    private func startNewRecognitionSession() {
        teardownRecognitionSession()

        guard isListening, !isPaused, let recognizer = speechRecognizer else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.contextualStrings = ["Amora", "Hey Amora"]
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request
        tapRelay?.setRecognitionRequest(request)
        scheduleRollingRestartTimer()

        recognitionTask = AudioTapBridge.startNonIsolatedRecognitionTask(
            recognizer: recognizer,
            request: request
        ) { [weak self] payload in
            guard let self, self.isListening, !self.isPaused else { return }
            if let transcript = payload.transcript {
                self.restartAttemptCount = 0
                self.processRecognitionTranscript(transcript)
            }
            if let errorCode = payload.errorCode {
                if errorCode == 216 || errorCode == 209 {
                    return
                }
                // Exponential backoff (0.5s -> 2s -> 5s, max 3 retries) so error 1110 / session errors never spin-loop
                guard self.restartAttemptCount < Self.maxRestartRetries else {
                    self.teardownRecognitionSession()
                    return
                }
                let delay = Self.restartBackoffSeconds[min(self.restartAttemptCount, Self.restartBackoffSeconds.count - 1)]
                self.restartAttemptCount += 1
                self.backoffRestartTask?.cancel()
                self.backoffRestartTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard let self, !Task.isCancelled, self.isListening, !self.isPaused else { return }
                    self.startNewRecognitionSession()
                }
            }
        }
    }

    nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0.0 }
        let frames = Int(buffer.frameLength)
        return ExperimentalWakeWordFrontend.fastRMS(channelData, count: frames)
    }

    static func matchesExactWakeWord(in transcript: String) -> (matched: Bool, isHeyAmora: Bool) {
        matchesExpandedWakeWord(in: transcript, learnedTranscripts: PersonalVoiceCalibrationService.savedLearnedTranscripts)
    }

    static func matchesExpandedWakeWord(
        in transcript: String,
        learnedTranscripts: [String] = []
    ) -> (matched: Bool, isHeyAmora: Bool) {
        var baseAlternates = [
            "amora", "amara", "ahmora", "amore", "amoura",
            #"a\s+mora"#, #"a\s+more"#, #"uh\s+more"#,
            #"i['’]?m\s+aura"#, #"i['’]?m\s+more"#,
            "imora", "omora", "emora", "mora",
            "armor", "aurora"
        ]
        for learned in learnedTranscripts {
            let trimmed = learned.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty && !baseAlternates.contains(trimmed) {
                let escaped = NSRegularExpression.escapedPattern(for: trimmed)
                let flex = escaped.replacingOccurrences(of: #"\ "#, with: #"\s+"#)
                baseAlternates.append(flex)
            }
        }
        let joined = baseAlternates.joined(separator: "|")
        let pattern = #"(?i)\b(?:(hey|hi|okay)\s+)?(?:"# + joined + #")\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return (false, false) }
        let range = NSRange(transcript.startIndex..<transcript.endIndex, in: transcript)
        guard let match = regex.firstMatch(in: transcript, options: [], range: range) else {
            return (false, false)
        }
        let isHey = match.range(at: 1).location != NSNotFound
        return (true, isHey)
    }

    private func processRecognitionTranscript(_ rawTranscript: String) {
        let transcript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let match = Self.matchesExactWakeWord(in: transcript)
        guard match.matched else { return }

        let now = Date()
        guard now >= cooldownUntil else { return }
        guard now.timeIntervalSince(lastTriggerTime) >= 3.0 else { return }

        // Require recent RMS energy confirming actual human speech to prevent ambient hallucinations
        let metrics = tapRelay?.recentSpeechMetrics() ?? (rms: 0.0, lastSpeechTime: .distantPast)
        guard metrics.rms >= 0.006 || now.timeIntervalSince(metrics.lastSpeechTime) < 1.5 else { return }

        let snapshot = ringBuffer.snapshot()
        if let lastBuf = snapshot.last, let samples = try? ExperimentalPCMConverter.monoSamples(from: lastBuf) {
            let metrics = ExperimentalWakeWordFrontend.evaluateAntiImpulseMetrics(samples: samples)
            guard metrics.passesGate else {
                if VoiceDebugLog.isEnabled {
                    print("[WakeWord] AppleSpeech wake candidate rejected by Anti-Impulse Rejector (\(metrics.rejectionReason ?? "unknown"))")
                }
                return
            }
        }

        lastTriggerTime = now
        cooldownUntil = now.addingTimeInterval(3.0)

        let matchedPhrase = match.isHeyAmora ? "Hey Amora" : "AMORA"

        // 1. Fire detection
        onWakeWordDetectedHandler?(WakeWordDetectionResult(
            wakePhrase: matchedPhrase,
            confidence: 1.0,
            timestamp: now,
            bufferedAudio: snapshot
        ))

        // 2. Immediately reset / recreate recognition request to prevent stale transcript re-fires
        restartRecognitionRequest()
    }

    private func restartRecognitionRequest() {
        startNewRecognitionSession()
    }

    private func scheduleRollingRestartTimer() {
        restartTimer?.invalidate()
        // 55-second rolling session restart prevents hitting Apple's 60-second recognition ceiling
        restartTimer = Timer.scheduledTimer(withTimeInterval: 55.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, !self.isPaused else { return }
                self.restartRecognitionRequest()
            }
        }
    }

    func stop() {
        teardownRecognitionSession()

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            // Do NOT call engine.reset() - disrupts shared CoreAudio HAL output unit and mutes Mac speakers
        }
        audioEngine = nil
        tapRelay = nil
        acousticGate.reset()
        ringBuffer.clear()
        isListening = false
        isPaused = false
        onWakeWordDetectedHandler = nil
        onErrorHandler = nil
    }

    func pause() {
        guard isListening else { return }
        isPaused = true
        teardownRecognitionSession()
        acousticGate.reset()
        audioEngine?.pause()
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        acousticGate.reset()
        do {
            try audioEngine?.start()
        } catch {
            onErrorHandler?(error)
        }
    }

    func flushBuffers(cooldownSeconds: Double = 3.0) {
        cooldownUntil = Date().addingTimeInterval(cooldownSeconds)
        ringBuffer.clear()
        tapRelay?.resetMetrics()
        restartRecognitionRequest()
    }
}
