@preconcurrency import AVFoundation
import Foundation

/// Tuned on-device DSP parameters producing AMORA's bright, unmistakable cute robot companion voice (BMO / EVE vibe).
struct RobotVoiceDSPConfiguration: Sendable, Equatable {
    var sayVoiceName: String? = "Samantha"
    var sayWordsPerMinute: Int = 205
    var offlineRenderSampleRate: Double = 44_100.0
    var offlineTailSeconds: TimeInterval = 0.25

    /// Emergency AVSpeechSynthesizer fallback settings (never reverts to plain human pitch).
    var utteranceRate: Float = 0.54
    var utterancePitchMultiplier: Float = 1.48

    var pitchCents: Float = 420.0
    var pitchRate: Float = 1.05
    var pitchOverlap: Float = 8.0

    var highPassFrequencyHz: Float = 280.0
    var midPeakFrequencyHz: Float = 2800.0
    var midPeakBandwidth: Float = 1.2
    var midPeakGainDB: Float = 4.0
    var highShelfFrequencyHz: Float = 5500.0
    var highShelfGainDB: Float = 2.5

    var delayTimeSeconds: TimeInterval = 0.009
    var delayFeedbackPercent: Float = 52.0
    var delayWetDryMixPercent: Float = 36.0
    var delayLowPassCutoffHz: Float = 7000.0

    var shimmerDepth: Float = 0.18
    var shimmerFrequencyHz: Float = 48.0
    var shimmerRMSThreshold: Float = 0.02

    var chirpDurationSeconds: TimeInterval = 0.080
    var chirpAmplitude: Float = 0.045

    static let `default` = RobotVoiceDSPConfiguration()
}

/// Container holding a freshly attached, local DSP node graph for one offline render pass
/// (no persistent live `AVAudioEngine` is kept around between commands).
struct RobotVoiceDSPGraph {
    let engine: AVAudioEngine
    let playerNode: AVAudioPlayerNode
    let timePitchNode: AVAudioUnitTimePitch
    let eqNode: AVAudioUnitEQ
    let delayNode: AVAudioUnitDelay
    let renderFormat: AVAudioFormat
}

/// Output produced by offline `/usr/bin/say` + `AVAudioEngine` DSP rendering.
struct RobotVoiceRenderedAudio: Sendable {
    let wavData: Data
    let frameCount: Int
    let sampleRate: Double
}

/// Recorded per-command telemetry for diagnostics and multi-turn regression testing.
struct RobotVoiceCommandRecord: Sendable, Equatable {
    let commandIndex: Int
    let frameCount: Int
    let wavBytes: Int
    let usedFallback: Bool
}

/// Non-isolated per-utterance coordinator tracking active `/usr/bin/say` child `Process`
/// termination and cancellation across background rendering and `@MainActor` playback.
final class RobotVoiceUtteranceCoordinator: @unchecked Sendable {
    let sessionID: UInt64
    let commandIndex: Int

    private let lock = NSLock()
    private var cancelled: Bool = false
    private var activeRenderProcess: Process?

    nonisolated init(sessionID: UInt64, commandIndex: Int) {
        self.sessionID = sessionID
        self.commandIndex = commandIndex
    }

    nonisolated var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Registers an active child `Process` (such as `/usr/bin/say`) so `cancel()` can terminate it immediately.
    /// Returns `false` if already cancelled (terminating `process` right away).
    nonisolated func attachRenderProcess(_ process: Process?) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            if let process, process.isRunning {
                process.terminate()
            }
            return false
        }
        activeRenderProcess = process
        lock.unlock()
        return true
    }

    /// Immediately marks the session cancelled and terminates any running child `Process`.
    nonisolated func cancel() {
        lock.lock()
        cancelled = true
        let proc = activeRenderProcess
        activeRenderProcess = nil
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

/// Stateless, off-main-actor offline renderer using `/usr/bin/say` + a fresh per-utterance
/// `AVAudioEngine` in `.offline` manual rendering mode to produce 16-bit PCM WAV `Data`
/// ready for reliable multi-turn playback via `AVAudioPlayer`.
enum RobotVoiceOfflineRenderer {
    static let renderQueue = DispatchQueue(label: "com.amora.tts.offlineRender", qos: .userInitiated)

    /// Builds a fresh `AVAudioEngine` DSP graph (`AVAudioPlayerNode -> AVAudioUnitTimePitch
    /// -> AVAudioUnitEQ (3-band) -> AVAudioUnitDelay -> mainMixerNode -> outputNode`) using
    /// standard Float32 non-interleaved PCM at `configuration.offlineRenderSampleRate`.
    nonisolated static func makeConfiguredGraph(
        configuration: RobotVoiceDSPConfiguration = .default,
        sampleRate: Double? = nil
    ) -> RobotVoiceDSPGraph {
        let rate = max(16_000.0, sampleRate ?? configuration.offlineRenderSampleRate)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
            ?? AVAudioFormat(standardFormatWithSampleRate: 44_100.0, channels: 1)!

        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        let timePitchNode = AVAudioUnitTimePitch()
        let eqNode = AVAudioUnitEQ(numberOfBands: 3)
        let delayNode = AVAudioUnitDelay()

        engine.attach(playerNode)
        engine.attach(timePitchNode)
        engine.attach(eqNode)
        engine.attach(delayNode)

        timePitchNode.pitch = configuration.pitchCents
        timePitchNode.rate = configuration.pitchRate
        timePitchNode.overlap = configuration.pitchOverlap

        if eqNode.bands.count >= 3 {
            let highPass = eqNode.bands[0]
            highPass.filterType = .highPass
            highPass.frequency = configuration.highPassFrequencyHz
            highPass.bandwidth = 0.5
            highPass.bypass = false

            let midPeak = eqNode.bands[1]
            midPeak.filterType = .parametric
            midPeak.frequency = configuration.midPeakFrequencyHz
            midPeak.bandwidth = configuration.midPeakBandwidth
            midPeak.gain = configuration.midPeakGainDB
            midPeak.bypass = false

            let highShelf = eqNode.bands[2]
            highShelf.filterType = .highShelf
            highShelf.frequency = configuration.highShelfFrequencyHz
            highShelf.gain = configuration.highShelfGainDB
            highShelf.bypass = false
        }

        delayNode.delayTime = configuration.delayTimeSeconds
        delayNode.feedback = configuration.delayFeedbackPercent
        delayNode.wetDryMix = configuration.delayWetDryMixPercent
        delayNode.lowPassCutoff = configuration.delayLowPassCutoffHz

        engine.connect(playerNode, to: timePitchNode, format: format)
        engine.connect(timePitchNode, to: eqNode, format: format)
        engine.connect(eqNode, to: delayNode, format: format)
        engine.connect(delayNode, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)

        return RobotVoiceDSPGraph(
            engine: engine,
            playerNode: playerNode,
            timePitchNode: timePitchNode,
            eqNode: eqNode,
            delayNode: delayNode,
            renderFormat: format
        )
    }

    /// Converts an arbitrary `AVAudioPCMBuffer` (such as `Int16 @ 22.05 kHz`) into standard Float32
    /// non-interleaved PCM matching `targetFormat`.
    nonisolated static func convertBuffer(
        _ sourceBuffer: AVAudioPCMBuffer,
        to targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard sourceBuffer.frameLength > 0 else { return nil }
        let sourceFormat = sourceBuffer.format

        if sourceFormat.commonFormat == targetFormat.commonFormat,
           sourceFormat.isInterleaved == targetFormat.isInterleaved,
           abs(sourceFormat.sampleRate - targetFormat.sampleRate) < 1.0,
           sourceFormat.channelCount == targetFormat.channelCount {
            return sourceBuffer
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return nil
        }
        if sourceFormat.channelCount == 1 && targetFormat.channelCount > 1 {
            converter.channelMap = Array(repeating: NSNumber(value: 0), count: Int(targetFormat.channelCount))
        } else if sourceFormat.channelCount > 1 && targetFormat.channelCount == 1 {
            converter.channelMap = [NSNumber(value: 0)]
        }

        let ratio = targetFormat.sampleRate / max(1.0, sourceFormat.sampleRate)
        let capacity = max(1, AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return nil
        }

        final class ProviderBox: @unchecked Sendable {
            var consumed = false
        }
        let provider = ProviderBox()
        var conversionError: NSError?

        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if provider.consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            provider.consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        guard conversionError == nil,
              status != .error,
              outputBuffer.frameLength > 0 else {
            return nil
        }
        return outputBuffer
    }

    /// Applies an ultra-clean 48 Hz amplitude modulation shimmer (18% depth) strictly
    /// to voiced segments above RMS `0.02`, keeping speech 100% intelligible and click-free.
    nonisolated static func applyRoboticShimmer(
        to buffer: AVAudioPCMBuffer,
        configuration: RobotVoiceDSPConfiguration = .default
    ) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0,
              buffer.format.commonFormat == .pcmFormatFloat32,
              let channelData = buffer.floatChannelData else {
            return
        }
        let depth = configuration.shimmerDepth
        let shimmerHz = Double(configuration.shimmerFrequencyHz)
        let threshold = configuration.shimmerRMSThreshold
        guard depth > 0, shimmerHz > 0 else { return }

        let sampleRate = max(1.0, buffer.format.sampleRate)
        let channelCount = Int(buffer.format.channelCount)
        let windowFrames = max(1, Int(sampleRate * 0.015))
        let twoPiF = 2.0 * Double.pi * shimmerHz / sampleRate

        var activeWeight: Float = 0.0
        let smoothAlpha: Float = 0.015

        var blockStart = 0
        while blockStart < frameCount {
            let blockEnd = min(frameCount, blockStart + windowFrames)
            let count = blockEnd - blockStart
            var sumSq: Float = 0
            let primary = channelData[0]
            for i in blockStart..<blockEnd {
                let s = primary[i]
                sumSq += s * s
            }
            let blockRMS = sqrtf(sumSq / Float(count))
            let targetWeight: Float = (blockRMS >= threshold) ? 1.0 : 0.0

            for i in blockStart..<blockEnd {
                activeWeight += (targetWeight - activeWeight) * smoothAlpha
                if activeWeight > 0.001 {
                    let carrier = Float(0.5 * (1.0 - cos(twoPiF * Double(i))))
                    let gain = 1.0 - activeWeight * depth * carrier
                    for ch in 0..<channelCount {
                        channelData[ch][i] *= gain
                    }
                }
            }
            blockStart = blockEnd
        }
    }

    /// Generates an ultra-soft ~80ms dual-tone cute robot preamble chirp in `format`.
    nonisolated static func makeSubtleRobotChirpBuffer(
        format: AVAudioFormat,
        configuration: RobotVoiceDSPConfiguration = .default
    ) -> AVAudioPCMBuffer? {
        let duration = max(0.04, configuration.chirpDurationSeconds)
        let rate = format.sampleRate
        let totalFrames = AVAudioFrameCount(max(1, Int((rate * duration).rounded())))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames),
              let channelData = buffer.floatChannelData else {
            return nil
        }
        buffer.frameLength = totalFrames

        let amplitude = configuration.chirpAmplitude
        let channelCount = Int(format.channelCount)
        let frameCount = Int(totalFrames)
        let fFirst: Double = 780.0
        let fSecond: Double = 1140.0
        var phase: Double = 0.0
        let split = frameCount / 2

        for i in 0..<frameCount {
            let progress = Double(i) / Double(max(1, frameCount - 1))
            let freq = (i < split) ? fFirst : fSecond
            phase += 2.0 * Double.pi * freq / rate
            let window = 0.5 * (1.0 - cos(2.0 * Double.pi * progress))
            let sample = Float(sin(phase) * window) * amplitude
            for ch in 0..<channelCount {
                channelData[ch][i] = sample
            }
        }
        return buffer
    }

    /// Trims trailing dead silence beyond 40ms past the last active sample (`|x| > 0.0005`).
    nonisolated static func trimTrailingSilence(
        _ samples: [Float],
        sampleRate: Double,
        threshold: Float = 0.0005
    ) -> [Float] {
        guard let lastActiveIdx = samples.lastIndex(where: { abs($0) > threshold }) else {
            return []
        }
        let padFrames = Int(sampleRate * 0.04)
        let keepCount = min(samples.count, lastActiveIdx + 1 + padFrames)
        return Array(samples.prefix(keepCount))
    }

    /// Encodes mono Float32 samples `[-1, 1]` into standard 44-byte RIFF/WAVE 16-bit PCM `Data`.
    nonisolated static func encodePCM16WAV(samples: [Float], sampleRate: Int) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign = numChannels * (bitsPerSample / 8)
        let byteRate = UInt32(sampleRate) * UInt32(blockAlign)
        let dataSize = UInt32(samples.count * Int(blockAlign))
        let riffSize = UInt32(36) + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append("RIFF".data(using: .ascii)!)
        appendLE32(riffSize)
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(numChannels)
        appendLE32(UInt32(sampleRate))
        appendLE32(byteRate)
        appendLE16(blockAlign)
        appendLE16(bitsPerSample)
        data.append("data".data(using: .ascii)!)
        appendLE32(dataSize)

        for s in samples {
            let clamped = max(-1.0 as Float, min(1.0 as Float, s))
            let scaled = Int16((clamped * 32767.0).rounded())
            var le = scaled.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Renders `text` to a temporary `.aiff` file using `/usr/bin/say` via stdin `Pipe`.
    /// Tries the preferred `Samantha` voice first, and automatically retries once omitting `-v`
    /// (system default voice) if `-v Samantha` fails.
    nonisolated static func renderSpeechAIFF(
        text: String,
        to fileURL: URL,
        voiceName: String?,
        wordsPerMinute: Int,
        coordinator: RobotVoiceUtteranceCoordinator? = nil
    ) throws {
        func runSay(voice: String?) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            var args: [String] = []
            if let voice, !voice.isEmpty {
                args += ["-v", voice]
            }
            args += ["-r", String(wordsPerMinute), "-o", fileURL.path, "-f", "-"]
            process.arguments = args

            let stdinPipe = Pipe()
            let errPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardError = errPipe

            guard coordinator?.attachRenderProcess(process) ?? true else {
                throw CancellationError()
            }

            try process.run()
            if let textData = text.data(using: .utf8) {
                stdinPipe.fileHandleForWriting.write(textData)
            }
            try? stdinPipe.fileHandleForWriting.close()
            process.waitUntilExit()
            _ = coordinator?.attachRenderProcess(nil)
            return process.terminationStatus
        }

        var status = try runSay(voice: voiceName)
        if status != 0, voiceName != nil, !(coordinator?.isCancelled ?? false) {
            try? FileManager.default.removeItem(at: fileURL)
            status = try runSay(voice: nil)
        }
        guard status == 0 else {
            throw NSError(domain: "RobotTTS", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "/usr/bin/say exited with status \(status)"])
        }
    }

    /// Processes a source Float32 PCM buffer through a **brand-new local offline `AVAudioEngine`**
    /// (completely detached from live CoreAudio hardware output), applies voiced robotic shimmer,
    /// prepends the 80ms chirp, trims trailing silence, and returns 16-bit PCM WAV `Data`.
    nonisolated static func renderDSPToWAV(
        sourceBuffer: AVAudioPCMBuffer,
        configuration: RobotVoiceDSPConfiguration = .default,
        coordinator: RobotVoiceUtteranceCoordinator? = nil
    ) throws -> RobotVoiceRenderedAudio {
        let graph = makeConfiguredGraph(configuration: configuration)
        let renderFormat = graph.renderFormat

        guard let inputBuffer = convertBuffer(sourceBuffer, to: renderFormat),
              inputBuffer.frameLength > 0 else {
            throw NSError(domain: "RobotTTS", code: 3, userInfo: [NSLocalizedDescriptionKey: "PCM conversion produced empty buffer"])
        }

        let maxFrames: AVAudioFrameCount = 4096
        try graph.engine.enableManualRenderingMode(.offline, format: renderFormat, maximumFrameCount: maxFrames)

        var engineRunning = false
        defer {
            graph.playerNode.stop()
            if engineRunning {
                graph.engine.stop()
            }
            graph.engine.disableManualRenderingMode()
        }

        try graph.engine.start()
        engineRunning = true

        graph.playerNode.scheduleBuffer(inputBuffer, at: nil, options: [], completionHandler: nil)
        graph.playerNode.play()

        let tailFrames = Int(renderFormat.sampleRate * configuration.offlineTailSeconds)
        let scaledSpeechFrames = Int(ceil(Double(inputBuffer.frameLength) / Double(max(0.25, graph.timePitchNode.rate))))
        let totalTargetFrames = max(tailFrames + 1, scaledSpeechFrames + tailFrames)

        guard let renderChunk = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            throw NSError(domain: "RobotTTS", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unable to allocate offline render buffer"])
        }

        var renderedSamples: [Float] = []
        renderedSamples.reserveCapacity(totalTargetFrames)

        while renderedSamples.count < totalTargetFrames {
            if coordinator?.isCancelled == true {
                throw CancellationError()
            }
            let remaining = totalTargetFrames - renderedSamples.count
            let framesToRender = min(maxFrames, AVAudioFrameCount(remaining))
            let status = try graph.engine.renderOffline(framesToRender, to: renderChunk)
            switch status {
            case .success:
                let count = Int(renderChunk.frameLength)
                guard count > 0, let ch0 = renderChunk.floatChannelData?[0] else {
                    break
                }
                renderedSamples.append(contentsOf: UnsafeBufferPointer(start: ch0, count: count))
            case .insufficientDataFromInputNode:
                break
            case .cannotDoInCurrentContext:
                Thread.sleep(forTimeInterval: 0.001)
            case .error:
                throw NSError(domain: "RobotTTS", code: 5, userInfo: [NSLocalizedDescriptionKey: "AVAudioEngine offline render returned .error"])
            @unknown default:
                throw NSError(domain: "RobotTTS", code: 6, userInfo: [NSLocalizedDescriptionKey: "AVAudioEngine offline render returned unknown status"])
            }
        }

        let trimmed = trimTrailingSilence(renderedSamples, sampleRate: renderFormat.sampleRate)
        let finalSpeech = trimmed.isEmpty ? renderedSamples : trimmed

        var shimmerSamples = finalSpeech
        if let shimmerBuf = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: AVAudioFrameCount(max(1, finalSpeech.count))) {
            shimmerBuf.frameLength = AVAudioFrameCount(finalSpeech.count)
            if let dst = shimmerBuf.floatChannelData?[0], !finalSpeech.isEmpty {
                _ = finalSpeech.withUnsafeBufferPointer { src in
                    memcpy(dst, src.baseAddress!, finalSpeech.count * MemoryLayout<Float>.size)
                }
                applyRoboticShimmer(to: shimmerBuf, configuration: configuration)
                shimmerSamples = Array(UnsafeBufferPointer(start: dst, count: Int(shimmerBuf.frameLength)))
            }
        }

        var finalSamples: [Float] = []
        if let chirpBuf = makeSubtleRobotChirpBuffer(format: renderFormat, configuration: configuration),
           let chirpPtr = chirpBuf.floatChannelData?[0] {
            let chirpCount = Int(chirpBuf.frameLength)
            finalSamples.reserveCapacity(chirpCount + shimmerSamples.count)
            finalSamples.append(contentsOf: UnsafeBufferPointer(start: chirpPtr, count: chirpCount))
        }
        finalSamples.append(contentsOf: shimmerSamples)

        guard !finalSamples.isEmpty else {
            throw NSError(domain: "RobotTTS", code: 7, userInfo: [NSLocalizedDescriptionKey: "Offline render produced empty samples"])
        }

        let wavData = encodePCM16WAV(samples: finalSamples, sampleRate: Int(renderFormat.sampleRate.rounded()))
        return RobotVoiceRenderedAudio(
            wavData: wavData,
            frameCount: finalSamples.count,
            sampleRate: renderFormat.sampleRate
        )
    }

    /// Synthesizes `text` via `/usr/bin/say` -> `AVAudioFile` -> fresh offline `AVAudioEngine` DSP -> WAV `Data`.
    nonisolated static func synthesizeAndRenderWAV(
        text: String,
        configuration: RobotVoiceDSPConfiguration = .default,
        coordinator: RobotVoiceUtteranceCoordinator? = nil
    ) throws -> RobotVoiceRenderedAudio {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("amora-robot-tts-\(UUID().uuidString).aiff")
        defer {
            try? FileManager.default.removeItem(at: tmpURL)
        }

        try renderSpeechAIFF(
            text: text,
            to: tmpURL,
            voiceName: configuration.sayVoiceName,
            wordsPerMinute: configuration.sayWordsPerMinute,
            coordinator: coordinator
        )
        if coordinator?.isCancelled == true {
            throw CancellationError()
        }

        let audioFile = try AVAudioFile(forReading: tmpURL)
        let totalFrames = AVAudioFrameCount(audioFile.length)
        guard totalFrames > 0,
              let readBuffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: totalFrames) else {
            throw NSError(domain: "RobotTTS", code: 2, userInfo: [NSLocalizedDescriptionKey: "Rendered AIFF contained 0 frames"])
        }
        try audioFile.read(into: readBuffer)
        try? FileManager.default.removeItem(at: tmpURL)

        if coordinator?.isCancelled == true {
            throw CancellationError()
        }
        return try renderDSPToWAV(sourceBuffer: readBuffer, configuration: configuration, coordinator: coordinator)
    }
}

/// On-device Text-to-Speech (TTS) synthesizer service for AMORA.
/// Renders each utterance cleanly offline via `/usr/bin/say` -> `AVAudioFile` -> a fresh local
/// `AVAudioEngine` in `.offline` manual rendering mode, encodes WAV `Data`, and plays via
/// `AVAudioPlayer` so every command (1st, 2nd, 100th) uses the exact same deterministic cute-robot voice.
@MainActor
final class AmoraSpeechSynthesisService: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate, Sendable {
    static let shared = AmoraSpeechSynthesisService()

    let dspConfiguration: RobotVoiceDSPConfiguration

    private let fallbackSynthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var activePlayerObjectID: ObjectIdentifier?
    private var onFinishedCompletion: (@MainActor () -> Void)?
    private var activeCoordinator: RobotVoiceUtteranceCoordinator?
    private var activeSessionID: UInt64 = 0
    private var activeFallbackUtterance: AVSpeechUtterance?
    private var pendingFallbackText: String?

    private(set) var isSpeaking: Bool = false
    private(set) var commandCounter: Int = 0
    private(set) var lastCommandUsedFallback: Bool = false
    private(set) var lastRenderedWAVBytes: Int = 0
    private(set) var commandRenderHistory: [RobotVoiceCommandRecord] = []

    override private init() {
        self.dspConfiguration = RobotVoiceDSPConfiguration.default
        super.init()
        fallbackSynthesizer.delegate = self
    }

    /// Creates an `AVSpeechUtterance` configured with AMORA's bright robot pitch/rate fallback settings
    /// so even emergency fallback never reverts to plain human speech.
    func makeConfiguredUtterance(for cleanedText: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: cleanedText)
        if let voice = Self.selectBestEnglishVoice() {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }
        utterance.rate = dspConfiguration.utteranceRate
        utterance.pitchMultiplier = dspConfiguration.utterancePitchMultiplier
        utterance.preUtteranceDelay = 0.03
        utterance.postUtteranceDelay = 0.08
        return utterance
    }

    /// Speaks the given text aloud using AMORA's cute robot companion voice via offline DSP + `AVAudioPlayer`.
    /// Stops active microphone listening first and fires `onFinished` once playback finishes.
    func speak(_ text: String, onFinished: (@MainActor () -> Void)? = nil) {
        stop()

        if VoiceCommandService.shared.isListening {
            VoiceCommandService.shared.cancelListening()
        }

        let cleaned = Self.cleanTextForSpeech(text)
        guard !cleaned.isEmpty else {
            onFinished?()
            return
        }

        activeSessionID &+= 1
        commandCounter += 1
        let sessionID = activeSessionID
        let cmdIndex = commandCounter
        self.onFinishedCompletion = onFinished
        self.isSpeaking = true
        self.activeFallbackUtterance = nil
        self.pendingFallbackText = cleaned

        let coordinator = RobotVoiceUtteranceCoordinator(sessionID: sessionID, commandIndex: cmdIndex)
        self.activeCoordinator = coordinator
        let config = self.dspConfiguration

        RobotVoiceOfflineRenderer.renderQueue.async { [weak self] in
            guard !coordinator.isCancelled else { return }
            do {
                let rendered = try RobotVoiceOfflineRenderer.synthesizeAndRenderWAV(
                    text: cleaned,
                    configuration: config,
                    coordinator: coordinator
                )
                guard !coordinator.isCancelled else { return }
                Task { @MainActor [weak self] in
                    self?.playRenderedWAV(
                        rendered,
                        sessionID: sessionID,
                        commandIndex: cmdIndex,
                        coordinator: coordinator
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard !coordinator.isCancelled else { return }
                Task { @MainActor [weak self] in
                    self?.fallbackToDirectSpeech(
                        sessionID: sessionID,
                        commandIndex: cmdIndex,
                        reason: error.localizedDescription
                    )
                }
            }
        }
    }

    /// Immediately cancels active rendering, `/usr/bin/say` child `Process`, `AVAudioPlayer`, or fallback speech.
    func stop() {
        activeSessionID &+= 1
        activeCoordinator?.cancel()
        activeCoordinator = nil
        activeFallbackUtterance = nil
        pendingFallbackText = nil
        activePlayerObjectID = nil

        if let player = audioPlayer {
            player.delegate = nil
            if player.isPlaying {
                player.stop()
            }
            audioPlayer = nil
        }

        if fallbackSynthesizer.isSpeaking {
            fallbackSynthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
        onFinishedCompletion = nil
    }

    private func playRenderedWAV(
        _ rendered: RobotVoiceRenderedAudio,
        sessionID: UInt64,
        commandIndex: Int,
        coordinator: RobotVoiceUtteranceCoordinator
    ) {
        guard sessionID == activeSessionID, !coordinator.isCancelled else { return }
        pendingFallbackText = nil

        do {
            let player = try AVAudioPlayer(data: rendered.wavData)
            player.delegate = self
            guard player.prepareToPlay(), player.play() else {
                throw NSError(domain: "RobotTTS", code: 8, userInfo: [NSLocalizedDescriptionKey: "AVAudioPlayer.play() returned false"])
            }
            self.audioPlayer = player
            self.activePlayerObjectID = ObjectIdentifier(player)
            self.lastCommandUsedFallback = false
            self.lastRenderedWAVBytes = rendered.wavData.count
            self.commandRenderHistory.append(RobotVoiceCommandRecord(
                commandIndex: commandIndex,
                frameCount: rendered.frameCount,
                wavBytes: rendered.wavData.count,
                usedFallback: false
            ))
            if VoiceDebugLog.isEnabled {
                print("[RobotTTS] Command #\(commandIndex) rendered offline (frames=\(rendered.frameCount), wavBytes=\(rendered.wavData.count)) -> playing via AVAudioPlayer")
            }
        } catch {
            fallbackToDirectSpeech(
                sessionID: sessionID,
                commandIndex: commandIndex,
                reason: error.localizedDescription
            )
        }
    }

    /// Cleans up after natural playback completion WITHOUT calling `stop()`.
    private func finishPlaybackFromDelegate(sessionID: UInt64) {
        guard sessionID == activeSessionID else { return }
        activeCoordinator = nil
        activeFallbackUtterance = nil
        pendingFallbackText = nil
        activePlayerObjectID = nil
        if let player = audioPlayer {
            player.delegate = nil
            audioPlayer = nil
        }
        isSpeaking = false
        let completion = onFinishedCompletion
        onFinishedCompletion = nil
        completion?()
    }

    private func fallbackToDirectSpeech(sessionID: UInt64, commandIndex: Int, reason: String) {
        guard sessionID == activeSessionID, let text = pendingFallbackText else { return }
        pendingFallbackText = nil
        activePlayerObjectID = nil
        if let player = audioPlayer {
            player.delegate = nil
            audioPlayer = nil
        }
        lastCommandUsedFallback = true
        lastRenderedWAVBytes = 0
        commandRenderHistory.append(RobotVoiceCommandRecord(
            commandIndex: commandIndex,
            frameCount: 0,
            wavBytes: 0,
            usedFallback: true
        ))
        if VoiceDebugLog.isEnabled {
            print("[RobotTTS] FALLBACK triggered (Command #\(commandIndex)): \(reason)")
        }
        let fallbackUtterance = makeConfiguredUtterance(for: text)
        activeFallbackUtterance = fallbackUtterance
        fallbackSynthesizer.speak(fallbackUtterance)
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerObjectID == finishedID else { return }
            self.finishPlaybackFromDelegate(sessionID: self.activeSessionID)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let erroredID = ObjectIdentifier(player)
        let message = error?.localizedDescription ?? "AVAudioPlayer decode error"
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerObjectID == erroredID else { return }
            if VoiceDebugLog.isEnabled {
                print("[RobotTTS] Decode error during AVAudioPlayer playback: \(message)")
            }
            self.finishPlaybackFromDelegate(sessionID: self.activeSessionID)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate (Emergency Fallback Only)

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finishedBox = UncheckedUtteranceBox(utterance: utterance)
        Task { @MainActor [weak self] in
            guard let self, let fallback = self.activeFallbackUtterance, fallback === finishedBox.utterance else { return }
            self.finishPlaybackFromDelegate(sessionID: self.activeSessionID)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let cancelledBox = UncheckedUtteranceBox(utterance: utterance)
        Task { @MainActor [weak self] in
            guard let self, let fallback = self.activeFallbackUtterance, fallback === cancelledBox.utterance else { return }
            self.finishPlaybackFromDelegate(sessionID: self.activeSessionID)
        }
    }

    private struct UncheckedUtteranceBox: @unchecked Sendable {
        let utterance: AVSpeechUtterance
    }

    // MARK: - Voice Selection & Text Sanitization

    static func selectBestEnglishVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let enVoices = voices.filter { $0.language.hasPrefix("en") }

        let noveltyVoices: Set<String> = [
            "albert", "bad news", "bahh", "bells", "boing", "bubbles",
            "cellos", "fred", "good news", "jester", "junior", "kathy",
            "organ", "ralph", "superstar", "trinoids", "whisper", "wobble", "zarvox"
        ]
        let preferredNames = ["samantha", "zoe", "ava"]

        func qualityRank(_ q: AVSpeechSynthesisVoiceQuality) -> Int {
            switch q {
            case .premium: return 3
            case .enhanced: return 2
            default: return 1
            }
        }

        let preferredMatches = enVoices.filter { voice in
            preferredNames.contains { voice.name.localizedCaseInsensitiveContains($0) }
        }
        if let bestPreferred = preferredMatches.max(by: { lhs, rhs in
            let lUS = lhs.language == "en-US" ? 1 : 0
            let rUS = rhs.language == "en-US" ? 1 : 0
            if lUS != rUS { return lUS < rUS }
            return qualityRank(lhs.quality) < qualityRank(rhs.quality)
        }) {
            return bestPreferred
        }

        let cleanEnUS = enVoices.filter { voice in
            voice.language == "en-US" && !noveltyVoices.contains(voice.name.lowercased())
        }
        if let bestEnUS = cleanEnUS.max(by: { qualityRank($0.quality) < qualityRank($1.quality) }) {
            return bestEnUS
        }

        let cleanEn = enVoices.filter { !noveltyVoices.contains($0.name.lowercased()) }
        if let bestEn = cleanEn.max(by: { qualityRank($0.quality) < qualityRank($1.quality) }) {
            return bestEn
        }

        return AVSpeechSynthesisVoice(language: "en-US")
    }

    /// Strips technical markdown markers (code blocks, backticks, asterisks, URLs)
    /// to format assistant text for fluid audio pronunciation.
    static func cleanTextForSpeech(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // Remove code blocks ```...```
        let codeBlockPattern = "```[\\s\\S]*?```"
        if let regex = try? NSRegularExpression(pattern: codeBlockPattern, options: []) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " Code block omitted. ")
        }

        // Remove markdown links [title](url) -> title
        let linkPattern = "\\[([^\\]]+)\\]\\([^\\)]+\\)"
        if let regex = try? NSRegularExpression(pattern: linkPattern, options: []) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1")
        }

        // Remove inline code `foo` -> foo
        let inlineCodePattern = "`([^`]+)`"
        if let regex = try? NSRegularExpression(pattern: inlineCodePattern, options: []) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1")
        }

        // Remove markdown headers (# Title -> Title)
        let headerPattern = "^#{1,6}\\s+"
        if let regex = try? NSRegularExpression(pattern: headerPattern, options: [.anchorsMatchLines]) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }

        // Remove bullet prefixes (* , - )
        let bulletPattern = "^[\\*\\-\\+]\\s+"
        if let regex = try? NSRegularExpression(pattern: bulletPattern, options: [.anchorsMatchLines]) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }

        // Remove asterisks & underscores for bold / italics
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "*", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: "_", with: " ")

        // Collapse consecutive whitespace
        let whitespacePattern = "\\s+"
        if let regex = try? NSRegularExpression(pattern: whitespacePattern, options: []) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
