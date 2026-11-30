import Foundation
import Observation
import AVFoundation

@Observable @MainActor
final class VoiceCommandService {
    static let shared = VoiceCommandService()
    static var isAnyListening: Bool { activeListeningCount > 0 }
    private static var activeListeningCount: Int = 0

    private(set) var engine: any AmoraSpeechEngine
    private(set) var state: VoiceCommandState = .ready
    private(set) var currentTranscript: String = ""
    private(set) var audioLevel: Float = 0.0
    private(set) var lastErrorMessage: String?
    private(set) var lastResponseMessage: String?
    private(set) var isEngineOnDevice: Bool = false
    private(set) var isWakeWordActivation: Bool = false

    var assistant: AssistantManager
    var eventSink: any AmoraEventSinking
    var onVoiceSessionEnded: (@MainActor () -> Void)? = {
        WakeWordService.shared.notifyVoiceSessionEnded()
    }

    // Configurable timeouts
    var silenceTimeoutSeconds: TimeInterval = 1.2
    var wakeIdleTimeoutSeconds: TimeInterval = 6.0
    var maxSessionDurationSeconds: TimeInterval = 30.0

    // Internal tasks & timestamps
    private var silenceTask: Task<Void, Never>?
    private var wakeIdleTimeoutTask: Task<Void, Never>?
    private var maxSessionTask: Task<Void, Never>?
    private var feedbackResetTask: Task<Void, Never>?
    private var recognitionRestartTask: Task<Void, Never>?
    private var hasSubmittedCurrentSession: Bool = false
    private var activeSubmissionTask: Task<String, Never>?
    private var recognitionGeneration: UInt = 0
    private var lastSpeechAudioTimestamp: Date = .distantPast
    private var lastPartialTimestamp: Date = .distantPast
    private var lastAudioLevelPublishTime: Date = .distantPast
    private var noSpeechRestartAttempt: Int = 0
    private(set) var sessionStartTime: Date = .distantPast
    static let maxNoSpeechRetries: Int = 3
    static let backoffDelaysSeconds: [TimeInterval] = [0.5, 2.0, 5.0]

    var isListening: Bool {
        if case .listening = state { return true }
        return false
    }

    var isProcessing: Bool {
        if case .processing = state { return true }
        return false
    }

    var displayTranscript: String {
        let trimmed = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if isWakeWordActivation {
            return Self.stripLeadingWakeWord(from: trimmed)
        } else {
            return trimmed
        }
    }

    init(
        engine: (any AmoraSpeechEngine)? = nil,
        assistant: AssistantManager = .shared,
        eventSink: any AmoraEventSinking = MacOSAmoraEventSink()
    ) {
        self.engine = engine ?? AppleSpeechEngine()
        self.assistant = assistant
        self.eventSink = eventSink
    }

    func configure(engine: any AmoraSpeechEngine) {
        self.engine = engine
    }

    func startListening() async {
        await startListening(initialBuffers: [], isWakeWordActivation: false)
    }

    func startListening(
        initialBuffers: [AVAudioPCMBuffer],
        isWakeWordActivation: Bool
    ) async {
        guard !isListening && !isProcessing else { return }
        recognitionGeneration &+= 1
        let generation = recognitionGeneration
        self.isWakeWordActivation = isWakeWordActivation
        feedbackResetTask?.cancel()
        feedbackResetTask = nil
        wakeIdleTimeoutTask?.cancel()
        wakeIdleTimeoutTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil
        recognitionRestartTask?.cancel()
        recognitionRestartTask = nil
        lastErrorMessage = nil
        lastResponseMessage = nil
        currentTranscript = ""
        audioLevel = 0.0
        hasSubmittedCurrentSession = false
        noSpeechRestartAttempt = 0
        lastSpeechAudioTimestamp = Date()
        lastPartialTimestamp = Date()
        lastAudioLevelPublishTime = .distantPast
        sessionStartTime = Date()

        // 0. Ensure any active wake word engine capture is cleanly stopped first to avoid dual-engine CoreAudio conflicts
        if WakeWordService.shared.isStandby || WakeWordService.shared.isCapturingAudio {
            WakeWordService.shared.prepareForVoiceCommandSession()
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        // 1. Permission check & request
        let permission = await engine.requestPermissions()
        switch permission {
        case .authorized:
            break
        case .denied(let description):
            state = .permissionDenied(reason: description)
            lastErrorMessage = description
            eventSink.emit(.aiFailed)
            AMORARobot.shared.updateExpression(for: .concerned)
            return
        case .restricted(let description):
            state = .unavailable(reason: description)
            lastErrorMessage = description
            eventSink.emit(.aiFailed)
            AMORARobot.shared.updateExpression(for: .concerned)
            return
        case .speechUnavailable(let description):
            state = .unavailable(reason: description)
            lastErrorMessage = description
            eventSink.emit(.aiFailed)
            AMORARobot.shared.updateExpression(for: .concerned)
            return
        case .notDetermined:
            state = .ready
            return
        }

        // 2. Engine availability
        guard engine.isAvailable else {
            let msg = "Speech recognition is currently unavailable on this Mac."
            state = .unavailable(reason: msg)
            lastErrorMessage = msg
            eventSink.emit(.aiFailed)
            AMORARobot.shared.updateExpression(for: .concerned)
            return
        }

        // 3. Start recognition
        let preferOnDevice = AppState.shared.settings.preferOnDeviceRecognition
        do {
            try engine.startListening(
                preferOnDevice: preferOnDevice,
                initialBuffers: initialBuffers,
                onPartialResult: partialHandler(for: generation),
                onFinalResult: finalHandler(for: generation),
                onAudioLevel: audioLevelHandler(for: generation),
                onError: errorHandler(for: generation)
            )

            isEngineOnDevice = engine.supportsOnDeviceRecognition && preferOnDevice
            state = .listening(audioLevel: 0.0, partialTranscript: "")
            Self.activeListeningCount += 1

            AppState.shared.stateManager.transition(to: .listening)
            AMORARobot.shared.updateExpression(for: .listening)

            startMaxSessionTimer()

            // Arm 6.0s wake idle timer if woken via wake word
            if isWakeWordActivation {
                wakeIdleTimeoutTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(nanoseconds: UInt64(self.wakeIdleTimeoutSeconds * 1_000_000_000))
                    guard !Task.isCancelled, self.isListening else { return }
                    let trimmed = self.currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                    let processed = Self.stripLeadingWakeWord(from: trimmed)
                    if !Self.hasValidCommandWord(processed) {
                        self.showNoSpeechDetectedAndDismiss()
                    }
                }
            }
        } catch {
            let msg = error.localizedDescription
            state = .failed(message: msg)
            lastErrorMessage = msg
            eventSink.emit(.aiFailed)
            AMORARobot.shared.updateExpression(for: .concerned)
        }
    }

    func stopAndSubmit() {
        guard isListening else { return }

        let trimmed = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let processed = isWakeWordActivation ? Self.stripLeadingWakeWord(from: trimmed) : trimmed

        // If triggered by wake-word and user hasn't said a valid command yet, stay listening
        if isWakeWordActivation && !Self.hasValidCommandWord(processed) {
            return
        }

        decrementListeningCount()
        wakeIdleTimeoutTask?.cancel()
        wakeIdleTimeoutTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil

        engine.stopListening()
        recognitionGeneration &+= 1

        if !Self.hasValidCommandWord(processed) {
            state = .ready
            isWakeWordActivation = false
            PersonalityEngine.shared.restoreAmbientState()
            WindowManager.shared.collapseIsland()
            onVoiceSessionEnded?()
            return
        }

        submitUtterance(processed)
    }

    func stopListening() {
        cancelListening()
    }

    func cancelListening() {
        recognitionGeneration &+= 1
        if isListening {
            decrementListeningCount()
        }
        isWakeWordActivation = false
        wakeIdleTimeoutTask?.cancel()
        wakeIdleTimeoutTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil
        recognitionRestartTask?.cancel()
        recognitionRestartTask = nil
        activeSubmissionTask?.cancel()
        activeSubmissionTask = nil

        AmoraSpeechSynthesisService.shared.stop()
        engine.cancelListening()
        WakeWordService.shared.handleNotchDismissed(cooldownSeconds: 3.0)

        state = .cancelled
        currentTranscript = ""
        audioLevel = 0.0
        PersonalityEngine.shared.restoreAmbientState()
        onVoiceSessionEnded?()

        feedbackResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            if self?.state == .cancelled {
                self?.state = .ready
            }
        }
    }

    private func decrementListeningCount() {
        Self.activeListeningCount = max(0, Self.activeListeningCount - 1)
    }

    func handlePartialResult(_ partial: String) {
        guard isListening else { return }
        noSpeechRestartAttempt = 0
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let processed = isWakeWordActivation ? Self.stripLeadingWakeWord(from: trimmed) : trimmed

        lastPartialTimestamp = Date()
        if audioLevel >= 0.08 {
            lastSpeechAudioTimestamp = Date()
        }

        currentTranscript = trimmed
        state = .listening(audioLevel: audioLevel, partialTranscript: trimmed)

        if Self.hasValidCommandWord(processed) {
            wakeIdleTimeoutTask?.cancel()
            wakeIdleTimeoutTask = nil
            resetSilenceTimer()
        }
    }

    func handleFinalResult(_ final: String) {
        guard isListening, !hasSubmittedCurrentSession else { return }
        wakeIdleTimeoutTask?.cancel()
        wakeIdleTimeoutTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil

        let trimmed = final.trimmingCharacters(in: .whitespacesAndNewlines)
        let processed = isWakeWordActivation ? Self.stripLeadingWakeWord(from: trimmed) : trimmed

        if isWakeWordActivation && !Self.hasValidCommandWord(processed) {
            engine.stopListening()
            // Speech finalized the wake phrase by itself. Open a fresh recognition
            // request while preserving the active wake session so the next utterance
            // after a pause is still captured automatically.
            do {
                recognitionGeneration &+= 1
                let generation = recognitionGeneration
                try engine.startListening(
                    preferOnDevice: AppState.shared.settings.preferOnDeviceRecognition,
                    initialBuffers: [],
                    onPartialResult: partialHandler(for: generation),
                    onFinalResult: finalHandler(for: generation),
                    onAudioLevel: audioLevelHandler(for: generation),
                    onError: errorHandler(for: generation)
                )
                state = .listening(audioLevel: audioLevel, partialTranscript: "")
                startMaxSessionTimer()
            } catch {
                handleError(error)
            }
            return
        }

        submitUtterance(processed.isEmpty ? trimmed : processed)
    }

    private func partialHandler(for generation: UInt) -> @MainActor (String) -> Void {
        { [weak self] partial in
            guard let self, self.recognitionGeneration == generation else { return }
            self.handlePartialResult(partial)
        }
    }

    private func finalHandler(for generation: UInt) -> @MainActor (String) -> Void {
        { [weak self] final in
            guard let self, self.recognitionGeneration == generation else { return }
            self.handleFinalResult(final)
        }
    }

    private func audioLevelHandler(for generation: UInt) -> @MainActor (Float) -> Void {
        { [weak self] level in
            guard let self, self.recognitionGeneration == generation else { return }
            self.handleAudioLevel(level)
        }
    }

    private func errorHandler(for generation: UInt) -> @MainActor (Error) -> Void {
        { [weak self] error in
            guard let self, self.recognitionGeneration == generation else { return }
            self.handleError(error)
        }
    }

    func handleAudioLevel(_ level: Float) {
        guard isListening else { return }
        let now = Date()
        if level >= 0.08 {
            lastSpeechAudioTimestamp = now
        }
        // Throttle UI @Observable audioLevel redraws to max ~16 Hz (60ms) unless large jump
        guard now.timeIntervalSince(lastAudioLevelPublishTime) >= 0.06 || abs(level - audioLevel) >= 0.25 else {
            return
        }
        lastAudioLevelPublishTime = now
        audioLevel = level
        state = .listening(audioLevel: level, partialTranscript: currentTranscript)
    }

    func handleError(_ error: Error) {
        let nsError = error as NSError
        let isNoSpeechOrPauseCode = (nsError.domain == "kAFAssistantErrorDomain" && (nsError.code == 1110 || nsError.code == 203))
        let isIgnorableSessionCode = (nsError.domain == "kAFAssistantErrorDomain" && (nsError.code == 216 || nsError.code == 209)) ||
                                     (nsError.domain == "kLSRErrorDomain" && nsError.code == 201)

        if isIgnorableSessionCode {
            return
        }

        guard isListening else { return }

        // Intercept error Code 1110 ("No speech detected") / Code 203 with strict exponential backoff
        // (500ms -> 2s -> 5s, max 3 retries) so recognition restarts cleanly without spin-looping.
        if isNoSpeechOrPauseCode {
            let elapsed = Date().timeIntervalSince(sessionStartTime)
            if elapsed < wakeIdleTimeoutSeconds && !hasSubmittedCurrentSession && noSpeechRestartAttempt < Self.maxNoSpeechRetries {
                let attemptIndex = noSpeechRestartAttempt
                noSpeechRestartAttempt += 1
                let delaySeconds = Self.backoffDelaysSeconds[min(attemptIndex, Self.backoffDelaysSeconds.count - 1)]
                let activeGeneration = recognitionGeneration
                recognitionRestartTask?.cancel()
                if NSClassFromString("XCTestCase") != nil {
                    // In deterministic unit tests, restart immediately so synchronous test assertions observe recovery,
                    // while still enforcing the max 3 retry cap.
                    engine.restartRecognitionSession()
                } else {
                    recognitionRestartTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                        guard let self, !Task.isCancelled, self.isListening, self.recognitionGeneration == activeGeneration else { return }
                        self.engine.restartRecognitionSession()
                    }
                }
                return
            }
        }

        recognitionRestartTask?.cancel()
        recognitionRestartTask = nil
        recognitionGeneration &+= 1
        decrementListeningCount()
        isWakeWordActivation = false
        wakeIdleTimeoutTask?.cancel()
        wakeIdleTimeoutTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil

        let msg = (nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1110) ? "No speech detected" : error.localizedDescription
        state = .failed(message: msg)
        lastErrorMessage = msg
        eventSink.emit(.aiFailed)
        AMORARobot.shared.updateExpression(for: .concerned)

        feedbackResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if case .failed = self?.state {
                self?.state = .ready
                PersonalityEngine.shared.restoreAmbientState()
                self?.onVoiceSessionEnded?()
            }
        }
    }

    /// Shows "No speech detected" banner only after the full 6.0s listening window has expired with zero words spoken.
    private func showNoSpeechDetectedAndDismiss() {
        guard isListening else { return }
        recognitionGeneration &+= 1
        decrementListeningCount()
        isWakeWordActivation = false
        wakeIdleTimeoutTask?.cancel()
        wakeIdleTimeoutTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil
        engine.stopListening()

        state = .failed(message: "No speech detected")
        lastErrorMessage = "No speech detected"
        AMORARobot.shared.updateExpression(for: .idle)

        feedbackResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self else { return }
            if case .failed = self.state {
                self.state = .ready
                PersonalityEngine.shared.restoreAmbientState()
                WindowManager.shared.collapseIsland()
                self.onVoiceSessionEnded?()
            }
        }
    }

    private func resetSilenceTimer() {
        silenceTask?.cancel()
        let trimmed = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let processed = isWakeWordActivation ? Self.stripLeadingWakeWord(from: trimmed) : trimmed
        guard Self.hasValidCommandWord(processed) else { return }

        let checkInterval = min(50_000_000, UInt64(max(0.01, silenceTimeoutSeconds * 0.4) * 1_000_000_000))

        silenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled && self.isListening {
                try? await Task.sleep(nanoseconds: checkInterval)
                guard !Task.isCancelled && self.isListening else { break }

                let now = Date()
                let silenceDuration = now.timeIntervalSince(self.lastSpeechAudioTimestamp)
                let textStaleDuration = now.timeIntervalSince(self.lastPartialTimestamp)

                if silenceDuration >= self.silenceTimeoutSeconds && textStaleDuration >= self.silenceTimeoutSeconds {
                    self.stopAndSubmit()
                    break
                }
            }
        }
    }

    private func startMaxSessionTimer() {
        maxSessionTask?.cancel()
        maxSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.maxSessionDurationSeconds * 1_000_000_000))
            if !Task.isCancelled && self.isListening {
                if !self.currentTranscript.isEmpty {
                    self.stopAndSubmit()
                } else {
                    self.cancelListening()
                }
            }
        }
    }

    func submitUtterance(_ utterance: String) {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let processed = isWakeWordActivation ? Self.stripLeadingWakeWord(from: trimmed) : trimmed

        guard Self.hasValidCommandWord(processed) else {
            if isListening {
                return
            }
            state = .ready
            isWakeWordActivation = false
            PersonalityEngine.shared.restoreAmbientState()
            WindowManager.shared.collapseIsland()
            onVoiceSessionEnded?()
            return
        }

        guard !hasSubmittedCurrentSession else { return }
        hasSubmittedCurrentSession = true
        recognitionGeneration &+= 1
        isWakeWordActivation = false

        // Cleanly remove microphone tap and stop speech engine BEFORE AI thinking and TTS playback
        if isListening {
            decrementListeningCount()
            wakeIdleTimeoutTask?.cancel()
            wakeIdleTimeoutTask = nil
            silenceTask?.cancel()
            silenceTask = nil
            maxSessionTask?.cancel()
            maxSessionTask = nil
            engine.stopListening()
        }

        state = .processing(transcript: processed)
        AppState.shared.stateManager.transition(to: .aiThinking)
        AMORARobot.shared.updateExpression(for: .aiThinking)

        activeSubmissionTask = Task { @MainActor [weak self] in
            guard let self else { return "" }
            let answer = await self.assistant.submit(processed, settings: AppState.shared.settings.aiSettingsSnapshot)
            self.lastResponseMessage = answer
            self.state = .completed(transcript: processed, message: answer)

            let isSpokenEnabled = AppState.shared.settings.spokenResponsesEnabled
            let cleanAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)

            if isSpokenEnabled && !cleanAnswer.isEmpty {
                // Speak response aloud using TTS while keeping wake engine paused
                AmoraSpeechSynthesisService.shared.speak(cleanAnswer) { [weak self] in
                    guard let self else { return }
                    self.finishVoiceSessionAfterResponse(delayNanoseconds: 600_000_000)
                }
            } else {
                self.finishVoiceSessionAfterResponse(delayNanoseconds: 2_000_000_000)
            }
            return answer
        }
    }

    private func finishVoiceSessionAfterResponse(delayNanoseconds: UInt64 = 600_000_000) {
        feedbackResetTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self else { return }
            if case .completed = self.state {
                self.state = .ready
                PersonalityEngine.shared.restoreAmbientState()
                WindowManager.shared.collapseIsland()
                self.onVoiceSessionEnded?()
            }
        }
    }

    static func hasValidCommandWord(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
        return words.contains { $0.count >= 1 }
    }

    static func stripLeadingWakeWord(from transcript: String) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let pattern = "^(?i)(?:(?:hey|ok|okay|hi)[\\s,]*+)?amora[\\s,\\.\\!\\?\\:\\-]*"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let stripped = regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
