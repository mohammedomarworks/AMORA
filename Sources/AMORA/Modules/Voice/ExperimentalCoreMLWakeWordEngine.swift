import AVFoundation
import CoreML
import CoreAudio
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Speech

enum ExperimentalWakeWordMode: String {
    case disabled
    case shadow
    case manualMicrophone

    static var configured: ExperimentalWakeWordMode {
        if let id = Bundle.main.bundleIdentifier, id.starts(with: "com.amora.diagnostics.") { return .manualMicrophone }
        return resolve(environment: ProcessInfo.processInfo.environment,
                       settingsValue: UserDefaults.standard.string(forKey: "AMORA.ExperimentalWakeWordMode"))
    }

    static func resolve(environment: [String: String], settingsValue: String?) -> ExperimentalWakeWordMode {
        let raw = environment["AMORA_EXPERIMENTAL_WAKEWORD_MODE"] ?? settingsValue ?? "disabled"
        return ExperimentalWakeWordMode(rawValue: raw) ?? .disabled
    }
}

enum Candidate04CoreMLModel {
    static let threshold: Float = 0.93
    static let cooldown: Double = 1.5
    static let minimumConsecutiveWindows = 2
    static let candidateID = "amora-dc5220-onset-ablation-seed-20261101-04"
    static let modelResourceName = "AMORA-OnsetAligned-Temporal-Candidate"
    static let expectedTreeSHA256 = "0a34b17eb055da2b6f45362e9588b2e93022c68dc4889caa915f988602d1d780"
    static let checkpointSHA256 = "3ee64be8ed0dcea7a8f11073d02ecc4fe2aab5bec0c072003f63537e8fd96c82"

    @MainActor private static var cachedModel: MLModel?

    @MainActor static func load() throws -> MLModel {
        if let cachedModel { return cachedModel }
        guard let bundledModel = Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle") else {
            throw WakeWordError.engineNotAvailable("Candidate-04 Core ML package is missing from this build.")
        }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AMORA-Candidate04-CoreML-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let packageURL = temporaryDirectory.appendingPathComponent("\(modelResourceName).mlpackage", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: packageURL, withDestinationURL: bundledModel)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let compiledURL = try MLModel.compileModel(at: packageURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        cachedModel = model
        return model
    }
}

enum ExperimentalCoreMLModel {
    static let threshold: Float = 0.98
    static let cooldown: Double = 1.5
    static let minimumConsecutiveWindows = 2
    static let candidateID = "amora-dc5220-human-generalization-seed-20261102-05"
    static let modelResourceName = "AMORA-HumanRobust-Temporal-Candidate"
    static let expectedTreeSHA256 = "fa6b13db687ac06e410d25d177444f8acf0e5f44f1e4e2a7499e172a28c858fc"
    static let checkpointSHA256 = "e37fa12165d590e139936437793c7712a6f64c01a0794e51758978e36b97b379"
    @MainActor private static var cachedModel: MLModel?

    @MainActor static func load() throws -> MLModel {
        if let cachedModel { return cachedModel }
        guard let bundledModel = Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle") else {
            throw WakeWordError.engineNotAvailable("The experimental Core ML package is missing from this build.")
        }
        // SwiftPM treats `.mlpackage` resources as source models and attempts
        // code generation. Bundle the unchanged package under a neutral resource
        // suffix and expose a temporary `.mlpackage` symlink for Core ML loading.
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AMORA-Experimental-CoreML-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let packageURL = temporaryDirectory.appendingPathComponent("AMORA-OnsetAligned-Temporal-Candidate.mlpackage", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: packageURL, withDestinationURL: bundledModel)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let compiledURL = try MLModel.compileModel(at: packageURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        cachedModel = model
        return model
    }

    static func bundledPackageIdentity() -> String {
        guard let root = Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle"),
              let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return "missing" }
        var entries = [(String, Data)]()
        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: fileURL) else { continue }
            let relative = String(fileURL.path.dropFirst(root.path.count + 1))
            entries.append((relative, data))
        }
        entries.sort { $0.0 < $1.0 }
        var hasher = SHA256()
        for (relative, data) in entries { hasher.update(data: Data(relative.utf8)); hasher.update(data: data) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "path=\(root.path) files=\(entries.count) tree_sha256=\(digest)"
    }

    static func packageTreeSHA256() -> String {
        let identity = bundledPackageIdentity()
        guard let range = identity.range(of: "tree_sha256=") else { return "missing" }
        return String(identity[range.upperBound...])
    }

    static func prediction(features: [Float], model: MLModel) throws -> (probability: Float, logits: [Float]) {
        guard features.count == ExperimentalWakeWordFrontend.frameCount * ExperimentalWakeWordFrontend.melBins else {
            throw ExperimentalWakeWordRuntimeError.invalidFeatureShape
        }
        let input = try MLMultiArray(shape: [1, 1, 126, 40], dataType: .float32)
        for index in features.indices { input[index] = NSNumber(value: features[index]) }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["log_mel": input])
        let result = try model.prediction(from: provider)
        guard let logits = result.featureValue(for: "logits")?.multiArrayValue, logits.count == 2 else {
            throw ExperimentalWakeWordRuntimeError.invalidFeatureShape
        }
        let first = logits[0].floatValue
        let second = logits[1].floatValue
        let maximum = max(first, second)
        let exp0 = exp(first - maximum)
        let exp1 = exp(second - maximum)
        return (exp1 / (exp0 + exp1), [first, second])
    }

    static func positiveProbability(features: [Float], model: MLModel) throws -> Float {
        try prediction(features: features, model: model).probability
    }
}

enum Candidate07CoreMLModel {
    static let threshold: Float = 0.88
    static let cooldown: Double = 1.5
    static let minimumConsecutiveWindows = 1
    static let candidateID = "amora-candidate07-exploratory-2spk"
    static let modelResourceName = "AMORA-Candidate07-Exploratory"

    static var effectiveThreshold: Float {
        if let custom = UserDefaults.standard.object(forKey: "AMORA_PersonalAcousticThreshold") as? Double, custom >= 0.70 {
            return Float(custom)
        }
        return threshold
    }

    @MainActor private static var cachedModel: MLModel?

    @MainActor static func load() throws -> MLModel {
        if let cachedModel { return cachedModel }
        guard let bundledModel = Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle") else {
            throw WakeWordError.engineNotAvailable("Candidate-07 Core ML package is missing from this build.")
        }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AMORA-Candidate07-CoreML-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let packageURL = temporaryDirectory.appendingPathComponent("\(modelResourceName).mlpackage", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: packageURL, withDestinationURL: bundledModel)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let compiledURL = try MLModel.compileModel(at: packageURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        cachedModel = model
        return model
    }
}

enum Candidate09CoreMLModel {
    static let threshold: Float = 0.88
    static let cooldown: Double = 1.5
    static let minimumConsecutiveWindows = 1
    static let candidateID = "amora-candidate09-owner-finetune"
    static let modelResourceName = "AMORA-Candidate09-OwnerFinetune"

    static var isBundled: Bool {
        Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle") != nil
    }

    static var effectiveThreshold: Float {
        if let custom = UserDefaults.standard.object(forKey: "AMORA_PersonalAcousticThreshold") as? Double, custom >= 0.70 {
            return Float(custom)
        }
        return threshold
    }

    @MainActor private static var cachedModel: MLModel?

    @MainActor static func load() throws -> MLModel {
        if let cachedModel { return cachedModel }
        guard let bundledModel = Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle") else {
            throw WakeWordError.engineNotAvailable("Candidate-09 Core ML package is not bundled yet.")
        }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AMORA-Candidate09-CoreML-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let packageURL = temporaryDirectory.appendingPathComponent("\(modelResourceName).mlpackage", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: packageURL, withDestinationURL: bundledModel)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let compiledURL = try MLModel.compileModel(at: packageURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        cachedModel = model
        return model
    }
}

enum Candidate08CoreMLModel {
    static let threshold: Float = 0.88
    static let cooldown: Double = 1.5
    static let minimumConsecutiveWindows = 1
    static let candidateID = "amora-candidate08-clean-4spk"
    static let modelResourceName = "AMORA-Candidate08-Clean4Spk"

    static var effectiveThreshold: Float {
        if let custom = UserDefaults.standard.object(forKey: "AMORA_PersonalAcousticThreshold") as? Double, custom >= 0.70 {
            return Float(custom)
        }
        return threshold
    }

    @MainActor private static var cachedModel: MLModel?

    @MainActor static func load() throws -> MLModel {
        if let cachedModel { return cachedModel }
        guard let bundledModel = Bundle.module.url(forResource: modelResourceName, withExtension: "modelbundle") else {
            throw WakeWordError.engineNotAvailable("Candidate-08 Core ML package is missing from this build.")
        }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AMORA-Candidate08-CoreML-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let packageURL = temporaryDirectory.appendingPathComponent("\(modelResourceName).mlpackage", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: packageURL, withDestinationURL: bundledModel)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let compiledURL = try MLModel.compileModel(at: packageURL)
        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        cachedModel = model
        return model
    }
}

enum ExperimentalPCMConverter {
    static func measurement(from buffer: AVAudioPCMBuffer, mono: [Float]) -> LiveChannelMeasurement {
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        var rms = [Double](repeating: 0, count: max(0, channels))
        var peak = [Double](repeating: 0, count: max(0, channels))
        var clipped: Int64 = 0
        let planes: [[Float]]
        if !buffer.format.isInterleaved, buffer.format.commonFormat == .pcmFormatFloat32, let data = buffer.floatChannelData {
            planes = (0..<channels).map { Array(UnsafeBufferPointer(start: data[$0], count: frames)) }
        } else if !buffer.format.isInterleaved, buffer.format.commonFormat == .pcmFormatInt16, let data = buffer.int16ChannelData {
            planes = (0..<channels).map { channel in (0..<frames).map { Float(data[channel][$0]) / 32768 } }
        } else if !buffer.format.isInterleaved, buffer.format.commonFormat == .pcmFormatInt32, let data = buffer.int32ChannelData {
            planes = (0..<channels).map { channel in (0..<frames).map { Float(data[channel][$0]) / 2_147_483_648 } }
        } else {
            planes = (0..<channels).map { _ in mono }
        }
        for channel in planes.indices {
            var squares = 0.0
            for value in planes[channel] {
                let magnitude = Double(abs(value)); squares += magnitude * magnitude
                peak[channel] = max(peak[channel], magnitude)
                if magnitude >= 0.999 { clipped += 1 }
            }
            rms[channel] = sqrt(squares / Double(max(1, planes[channel].count)))
        }
        let monoRMS = sqrt(mono.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, mono.count)))
        let monoPeak = mono.reduce(Float.zero) { max($0, abs($1)) }
        let channelPower = rms.reduce(0) { $0 + $1 * $1 } / Double(max(1, rms.count))
        let cancellation = channelPower > 0 ? monoRMS / sqrt(channelPower) : 0
        return LiveChannelMeasurement(frames: frames, rms: rms, peak: peak, monoRMS: monoRMS,
                                      monoPeak: Double(monoPeak), clipped: clipped, cancellation: cancellation)
    }

    static func monoSamples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        guard channels > 0, frames > 0 else {
            throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat
        }
        if buffer.format.isInterleaved {
            let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            guard audioBuffers.count == 1, let raw = audioBuffers[0].mData else {
                throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat
            }
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                let values = raw.assumingMemoryBound(to: Float.self)
                var mono = [Float](repeating: 0, count: frames)
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += values[frame * channels + channel] }
                    mono[frame] = sum / Float(channels)
                }
                return mono
            case .pcmFormatInt16:
                let values = raw.assumingMemoryBound(to: Int16.self)
                var mono = [Float](repeating: 0, count: frames)
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += Float(values[frame * channels + channel]) / 32_768 }
                    mono[frame] = sum / Float(channels)
                }
                return mono
            case .pcmFormatInt32:
                let values = raw.assumingMemoryBound(to: Int32.self)
                var mono = [Float](repeating: 0, count: frames)
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += Float(values[frame * channels + channel]) / 2_147_483_648 }
                    mono[frame] = sum / Float(channels)
                }
                return mono
            default:
                throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat
            }
        }
        var planes = [[Float]]()
        planes.reserveCapacity(channels)
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData else { throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat }
            for channel in 0..<channels { planes.append(Array(UnsafeBufferPointer(start: data[channel], count: frames))) }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat }
            for channel in 0..<channels {
                planes.append((0..<frames).map { Float(data[channel][$0]) / 32_768 })
            }
        case .pcmFormatInt32:
            guard let data = buffer.int32ChannelData else { throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat }
            for channel in 0..<channels {
                planes.append((0..<frames).map { Float(data[channel][$0]) / 2_147_483_648 })
            }
        default:
            throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat
        }
        return ExperimentalWakeWordFrontend.monoMean(planes)
    }
}

struct ExperimentalWakeWordLiveDiagnostics: Sendable, CustomStringConvertible {
    let sessionID: String
    let inputSampleRateHz: Int
    let finiteScoreCount: Int
    let nonfiniteScoreCount: Int
    let latestScoreAudioSeconds: Double?
    let activeMarker: String?
    let inputBuffers: Int
    let inputFrames: Int64
    let sampleDiscontinuitySamples: Int64
    let resampledSamples: Int64
    let streamingWindows: Int
    let windowsAtOrAboveThreshold: Int
    let detections: Int
    let lastScore: Float?
    let maximumScore: Float?
    let lastDetectionAudioSeconds: Double?
    let maxQueuedBuffers: Int
    let meanInferenceMilliseconds: Double
    let p95InferenceMilliseconds: Double
    let meanChunkProcessingMilliseconds: Double
    let processCPUMilliseconds: Double
    let elapsedSeconds: Double
    let utteranceMarkers: [String]
    let backgroundMarkers: [String]
    let channelCount: Int
    let channelRMS: [Double]
    let channelPeak: [Double]
    let monoRMS: Double
    let monoPeak: Double
    let clippedSamples: Int64
    let stereoCancellationRatio: Double
    let resamplingRatio: Double
    let windowFeatureSummaries: [String]

    var description: String {
        (["session_id=\(sessionID) input_rate_hz=\(inputSampleRateHz) finite_scores=\(finiteScoreCount) nonfinite_scores=\(nonfiniteScoreCount) latest_score_audio_seconds=\(latestScoreAudioSeconds.map(String.init(describing:)) ?? "n/a") active_marker=\(activeMarker ?? "none") buffers=\(inputBuffers) frames=\(inputFrames) sample_gaps_or_overlaps=\(sampleDiscontinuitySamples) resampled_samples=\(resampledSamples) windows=\(streamingWindows) scores_ge_0.93=\(windowsAtOrAboveThreshold) detections=\(detections) last_score=\(lastScore.map(String.init(describing:)) ?? "n/a") max_score=\(maximumScore.map(String.init(describing:)) ?? "n/a") last_detection_audio_seconds=\(lastDetectionAudioSeconds.map(String.init(describing:)) ?? "n/a") max_queued_buffers=\(maxQueuedBuffers) inference_mean_ms=\(meanInferenceMilliseconds) inference_p95_ms=\(p95InferenceMilliseconds) chunk_processing_mean_ms=\(meanChunkProcessingMilliseconds) process_cpu_ms=\(processCPUMilliseconds) elapsed_seconds=\(elapsedSeconds)",
          "channels=\(channelCount) channel_rms=\(channelRMS) channel_peak=\(channelPeak) mono_rms=\(monoRMS) mono_peak=\(monoPeak) clipped_samples=\(clippedSamples) stereo_cancellation_ratio=\(stereoCancellationRatio) resampling_ratio=\(resamplingRatio)",
          "UTTERANCE_MARKERS:", utteranceMarkers.joined(separator: "\n"),
          "BACKGROUND_MARKERS:", backgroundMarkers.joined(separator: "\n"),
          "MARKED_WINDOW_SCORES:", windowFeatureSummaries.joined(separator: "\n")].joined(separator: "\n"))
    }
}

struct LiveChannelMeasurement {
    let frames: Int
    let rms: [Double]
    let peak: [Double]
    let monoRMS: Double
    let monoPeak: Double
    let clipped: Int64
    let cancellation: Double
}

private struct LiveMarkedWindow {
    let startSample: Int64
    let endSample: Int64
    let score: Float
    let logits: [Float]
    let waveformRMS: Double
    let waveformPeak: Double
    let featureMin: Float
    let featureMax: Float
    let featureMean: Float
    let featureRMS: Float
    let consecutiveThresholdRun: Int
    let samples: [Float]
    let features: [Float]
}

private struct LiveMarker {
    let kind: String
    let startSample: Int64
    let startWallTime: Date
    var endSample: Int64?
    var endWallTime: Date?
}

final class ExperimentalCoreMLStreamingProcessor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "amora.experimental.coreml-wakeword", qos: .userInitiated)
    private let model: MLModel
    let sessionID = UUID().uuidString
    private let onTrigger: @Sendable (ExperimentalWakeWordTrigger) -> Void
    private let onError: @Sendable (String) -> Void
    private let stage2Transcriber: @Sendable ([Float]) async -> String?
    private var sourceRate: Int?
    private var resampler: PythonPolyphaseResampler?
    private var windowBuffer: ExperimentalWakeWordWindowBuffer
    private var triggerGate: ExperimentalWakeWordTriggerGate
    private var sampleCountAt16k: Int64 = 0
    private var burstSamples16k: [Float] = []
    private var burstBufferBaseSample: Int64 = 0
    private var inferenceMilliseconds: [Double] = []
    private var windowCount = 0
    private var finiteScoreCount = 0
    private var nonfiniteScoreCount = 0
    private var latestScoreAudioSeconds: Double?
    private var inputSampleRateHz = 0
    private var inputBufferCount = 0
    private var inputFrameCount: Int64 = 0
    private var expectedInputSampleTime: Int64?
    private var sampleDiscontinuitySamples: Int64 = 0
    private var resampledSampleCount: Int64 = 0
    private var aboveThresholdCount = 0
    private var triggerCount = 0
    private var lastScore: Float?
    private var maximumScore: Float?
    private var lastDetectionAudioSeconds: Double?
    private var chunkProcessingMilliseconds: [Double] = []
    private let processorStartUptime = DispatchTime.now().uptimeNanoseconds
    private let cpuStartNanoseconds = ExperimentalCoreMLStreamingProcessor.processCPUNanoseconds()
    private let pendingLock = NSLock()
    private var pendingBufferCount = 0
    private var maxQueuedBuffers = 0
    private var channelCount = 0
    private var channelRMS = [Double]()
    private var channelPeak = [Double]()
    private var monoSquareSum = 0.0
    private var monoPeak = 0.0
    private var clippedSampleCount: Int64 = 0
    private var cancellationWeightedSum = 0.0
    private var cancellationWeight = 0.0
    private var sourceSamplesForRate: Int64 = 0
    private var ring = [LiveMarkedWindow]()
    private var markers = [LiveMarker]()
    private var activeMarkerIndex: Int?
    private var markedWindowReports = [String]()
    private var markerWindows = [Int: [LiveMarkedWindow]]()
    private var consecutiveThresholdRun = 0
    private var consecutiveCoreML85 = 0
    private var consecutiveDirectFast = 0
    private var consecutiveConditionA = 0
    private var consecutiveConditionB = 0
    private var latestDTWSimilarity: Float = 0.0
    private var latestCoreMLScore: Float = 0.0
    private var latestSpeakerSimilarity: Float = 0.0
    private var lastAntiImpulsePassed: Bool = false

    private struct BurstTraceState {
        let burstID: UUID = UUID()
        let gateRMS: Float
        let preRollSamples: Int
        var peakCoreML: Float = 0.0
        var peakDTW: Float = 0.0
        var peakSpeakerSim: Float = 0.0
        var antiImpulsePass: Bool = false
        var stage2Text: String = "none"
        var stage2Armed: Bool = false
        var stage2Audio: [Float] = []
        var stage2PeakScore: Float = 0.0
        var stage2PeakTimestamp: Double = 0.0
        var framesSinceStage2Armed: Int = 0
        var stage2InFlight: Bool = false
        var stage2Completed: Bool = false
        var pendingEndAfterStage2: Bool = false
        var triggered: Bool = false
        var reason: String = "no_windows"
        var emitted: Bool = false
    }
    private var activeBurst: BurstTraceState?
    private var stage2Task: Task<Void, Never>?

    public var currentDTWSimilarity: Float { queue.sync { latestDTWSimilarity } }
    public var currentCoreMLScore: Float { queue.sync { latestCoreMLScore } }
    public var currentSpeakerSimilarity: Float { queue.sync { latestSpeakerSimilarity } }
    public var currentAntiImpulsePassed: Bool { queue.sync { lastAntiImpulsePassed } }

    init(
        model: MLModel,
        threshold: Float = 0.88,
        requiredConsecutiveWindows: Int = 1,
        cooldownSeconds: Double = 1.5,
        strideSamples: Int = ExperimentalWakeWordFrontend.strideSamples,
        stage2Transcriber: (@Sendable ([Float]) async -> String?)? = nil,
        onTrigger: @escaping @Sendable (ExperimentalWakeWordTrigger) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.model = model
        self.windowBuffer = ExperimentalWakeWordWindowBuffer(strideSamples: strideSamples)
        self.triggerGate = ExperimentalWakeWordTriggerGate(
            threshold: threshold,
            requiredConsecutiveWindows: requiredConsecutiveWindows,
            cooldownSeconds: cooldownSeconds
        )
        self.stage2Transcriber = stage2Transcriber ?? Self.defaultOfflineStage2Transcribe
        self.onTrigger = onTrigger
        self.onError = onError
    }

    func append(_ mono: [Float], sourceRate: Int, sampleTime: Int64? = nil, channels: LiveChannelMeasurement? = nil) {
        pendingLock.lock()
        pendingBufferCount += 1
        maxQueuedBuffers = max(maxQueuedBuffers, pendingBufferCount)
        pendingLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.pendingLock.lock()
                self.pendingBufferCount -= 1
                self.pendingLock.unlock()
            }
            do {
                let processStart = DispatchTime.now().uptimeNanoseconds
                self.inputBufferCount += 1
                self.inputFrameCount += Int64(mono.count)
                self.sourceSamplesForRate += Int64(mono.count)
                if let channels { self.accumulate(channels) }
                if let sampleTime {
                    if let expected = self.expectedInputSampleTime, expected != sampleTime {
                        self.sampleDiscontinuitySamples += abs(sampleTime - expected)
                    }
                    self.expectedInputSampleTime = sampleTime + Int64(mono.count)
                }
                if let expected = self.sourceRate, expected != sourceRate {
                    throw ExperimentalWakeWordRuntimeError.sampleRateChanged(expected: expected, actual: sourceRate)
                }
                if self.sourceRate == nil {
                    self.sourceRate = sourceRate
                    self.inputSampleRateHz = sourceRate
                    guard let converter = PythonPolyphaseResampler(sourceRate: sourceRate) else {
                        throw ExperimentalWakeWordRuntimeError.unsupportedRate(sourceRate)
                    }
                    self.resampler = converter
                }
                guard let resampler = self.resampler else { throw ExperimentalWakeWordRuntimeError.unsupportedRate(sourceRate) }
                let converted = resampler.append(mono)
                self.sampleCountAt16k += Int64(converted.count)
                self.resampledSampleCount += Int64(converted.count)
                if !converted.isEmpty {
                    self.burstSamples16k.append(contentsOf: converted)
                    if self.burstSamples16k.count > 48_000 {
                        let drop = self.burstSamples16k.count - 48_000
                        self.burstSamples16k.removeFirst(drop)
                        self.burstBufferBaseSample += Int64(drop)
                    }
                }
                let windows = try self.windowBuffer.append(converted)
                for window in windows { try self.score(window) }
                self.chunkProcessingMilliseconds.append(Double(DispatchTime.now().uptimeNanoseconds - processStart) / 1_000_000)
            } catch {
                self.onError(error.localizedDescription)
            }
        }
    }

    func mark(kind: String, phase: String) -> String {
        queue.sync {
            let sample = sampleCountAt16k
            let wall = Date()
            if phase == "start" {
                guard kind == "utterance" || kind == "background", activeMarkerIndex == nil else {
                    return "marker rejected: finish the active marker first"
                }
                markers.append(LiveMarker(kind: kind, startSample: sample, startWallTime: wall))
                activeMarkerIndex = markers.count - 1
                return "session_id=\(sessionID) \(kind) start at 16k_sample=\(sample) time=\(ISO8601DateFormatter().string(from: wall))"
            }
            guard phase == "end", let index = activeMarkerIndex, markers[index].kind == kind else {
                return "marker rejected: no matching \(kind) start"
            }
            markers[index].endSample = sample
            markers[index].endWallTime = wall
            activeMarkerIndex = nil
            let marker = markers[index]
            markerWindows[index] = ring.filter { $0.endSample > marker.startSample && $0.startSample < sample }
            return "session_id=\(sessionID) \(kind) end at 16k_sample=\(sample); marker closed; final window report is produced when capture stops"
        }
    }

    private func accumulate(_ value: LiveChannelMeasurement) {
        channelCount = max(channelCount, value.rms.count)
        if channelRMS.count < value.rms.count { channelRMS += Array(repeating: 0, count: value.rms.count - channelRMS.count) }
        if channelPeak.count < value.peak.count { channelPeak += Array(repeating: 0, count: value.peak.count - channelPeak.count) }
        for i in value.rms.indices { channelRMS[i] += value.rms[i] * value.rms[i] * Double(value.frames); channelPeak[i] = max(channelPeak[i], value.peak[i]) }
        monoSquareSum += value.monoRMS * value.monoRMS * Double(value.frames)
        monoPeak = max(monoPeak, value.monoPeak)
        clippedSampleCount += value.clipped
        cancellationWeightedSum += value.cancellation * Double(value.frames)
        cancellationWeight += Double(value.frames)
    }

    /// Begins a new speech burst after a silent -> active gate transition: clears the sliding window
    /// and resampler so stale utterances cannot stitch onto new speech, while recording burst trace metadata.
    func beginSpeechBurst(gateRMS: Float, preRollSamples: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stage2Task?.cancel()
            self.stage2Task = nil
            self.emitBurstTraceIfNeeded()
            self.clearSlidingWindowState()
            self.activeBurst = BurstTraceState(gateRMS: gateRMS, preRollSamples: preRollSamples)
        }
    }

    /// Ends the active speech burst when the acoustic gate returns to silence after hangover,
    /// firing Stage 2 exact-phrase verification if a borderline candidate was armed, or emitting the trace.
    func endSpeechBurst() {
        queue.async { [weak self] in
            guard let self else { return }
            if var burst = self.activeBurst, !burst.emitted {
                if burst.stage2InFlight {
                    burst.pendingEndAfterStage2 = true
                    self.activeBurst = burst
                    return
                }
                if burst.stage2Armed && !burst.stage2Completed && !burst.stage2Audio.isEmpty {
                    burst.pendingEndAfterStage2 = true
                    self.activeBurst = burst
                    self.launchStage2VerificationLocked(burst: &burst)
                    self.activeBurst = burst
                    return
                }
            }
            self.emitBurstTraceIfNeeded()
            self.activeBurst = nil
            self.clearSlidingWindowState()
        }
    }

    private func clearSlidingWindowState() {
        sourceRate = nil
        resampler = nil
        windowBuffer.reset()
        triggerGate.reset()
        sampleCountAt16k = 0
        burstSamples16k.removeAll(keepingCapacity: true)
        burstBufferBaseSample = 0
        expectedInputSampleTime = nil
        consecutiveThresholdRun = 0
        consecutiveCoreML85 = 0
        consecutiveDirectFast = 0
        consecutiveConditionA = 0
        consecutiveConditionB = 0
        latestDTWSimilarity = 0.0
        latestCoreMLScore = 0.0
        latestSpeakerSimilarity = 0.0
        lastAntiImpulsePassed = false
    }

    private func emitBurstTraceIfNeeded() {
        guard var burst = activeBurst, !burst.emitted else { return }
        burst.emitted = true
        activeBurst = burst
        let sanitizedStage2 = burst.stage2Text.isEmpty ? "none" : burst.stage2Text.replacingOccurrences(of: " ", with: "_")
        if VoiceDebugLog.isEnabled {
            let line = String(
                format: "[WakeWord-Trace] gateRMS=%.4f preRollSamples=%d peakCoreML=%.3f dtw=%.3f spkSim=%.3f stage2Text=%@ antiImpulsePass=%@ triggered=%@ reason=%@",
                burst.gateRMS,
                burst.preRollSamples,
                burst.peakCoreML,
                burst.peakDTW,
                burst.peakSpeakerSim,
                sanitizedStage2,
                burst.antiImpulsePass ? "true" : "false",
                burst.triggered ? "true" : "false",
                burst.reason
            )
            print(line)
        }
    }

    func reset() {
        queue.sync {
            stage2Task?.cancel()
            stage2Task = nil
            emitBurstTraceIfNeeded()
            activeBurst = nil
            clearSlidingWindowState()
            inferenceMilliseconds.removeAll(keepingCapacity: true)
            windowCount = 0
            finiteScoreCount = 0; nonfiniteScoreCount = 0; latestScoreAudioSeconds = nil; inputSampleRateHz = 0
            inputBufferCount = 0
            inputFrameCount = 0
            sampleDiscontinuitySamples = 0
            resampledSampleCount = 0
            aboveThresholdCount = 0
            triggerCount = 0
            lastScore = nil
            maximumScore = nil
            lastDetectionAudioSeconds = nil
            chunkProcessingMilliseconds.removeAll(keepingCapacity: true)
            channelCount = 0; channelRMS.removeAll(); channelPeak.removeAll(); monoSquareSum = 0; monoPeak = 0
            clippedSampleCount = 0; cancellationWeightedSum = 0; cancellationWeight = 0; sourceSamplesForRate = 0
            ring.removeAll(); markers.removeAll(); activeMarkerIndex = nil; markedWindowReports.removeAll(); markerWindows.removeAll()
            pendingLock.lock()
            pendingBufferCount = 0
            maxQueuedBuffers = 0
            pendingLock.unlock()
        }
    }

    func flushBuffers(cooldownSeconds: Double = 3.0) {
        queue.sync {
            stage2Task?.cancel()
            stage2Task = nil
            emitBurstTraceIfNeeded()
            activeBurst = nil
            windowBuffer.reset()
            triggerGate.reset()
            let currentAudioTime = Double(sampleCountAt16k) / Double(ExperimentalWakeWordFrontend.sampleRate)
            triggerGate.setCooldownUntil(currentAudioTime + cooldownSeconds)
            burstSamples16k.removeAll(keepingCapacity: true)
            burstBufferBaseSample = 0
            consecutiveThresholdRun = 0
            consecutiveCoreML85 = 0
            consecutiveDirectFast = 0
            consecutiveConditionA = 0
            consecutiveConditionB = 0
            latestDTWSimilarity = 0.0
            latestCoreMLScore = 0.0
            latestSpeakerSimilarity = 0.0
            lastAntiImpulsePassed = false
            ring.removeAll()
        }
    }

    func diagnosticSnapshot(includeMarkerReplayDetails: Bool = false) -> ExperimentalWakeWordLiveDiagnostics {
        queue.sync {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - processorStartUptime) / 1_000_000_000
            let sortedInference = inferenceMilliseconds.sorted()
            let inferenceP95 = sortedInference.isEmpty ? 0 : sortedInference[min(sortedInference.count - 1, Int(Double(sortedInference.count - 1) * 0.95))]
            let currentCPU = Self.processCPUNanoseconds()
            let replayRows = includeMarkerReplayDetails ? markerReports() : []
            pendingLock.lock()
            let peakPending = maxQueuedBuffers
            pendingLock.unlock()
            return ExperimentalWakeWordLiveDiagnostics(
                sessionID: sessionID,
                inputSampleRateHz: inputSampleRateHz,
                finiteScoreCount: finiteScoreCount,
                nonfiniteScoreCount: nonfiniteScoreCount,
                latestScoreAudioSeconds: latestScoreAudioSeconds,
                activeMarker: activeMarkerIndex.map { markers[$0].kind },
                inputBuffers: inputBufferCount,
                inputFrames: inputFrameCount,
                sampleDiscontinuitySamples: sampleDiscontinuitySamples,
                resampledSamples: resampledSampleCount,
                streamingWindows: windowCount,
                windowsAtOrAboveThreshold: aboveThresholdCount,
                detections: triggerCount,
                lastScore: lastScore,
                maximumScore: maximumScore,
                lastDetectionAudioSeconds: lastDetectionAudioSeconds,
                maxQueuedBuffers: peakPending,
                meanInferenceMilliseconds: inferenceMilliseconds.isEmpty ? 0 : inferenceMilliseconds.reduce(0, +) / Double(inferenceMilliseconds.count),
                p95InferenceMilliseconds: inferenceP95,
                meanChunkProcessingMilliseconds: chunkProcessingMilliseconds.isEmpty ? 0 : chunkProcessingMilliseconds.reduce(0, +) / Double(chunkProcessingMilliseconds.count),
                processCPUMilliseconds: Double(currentCPU - cpuStartNanoseconds) / 1_000_000,
                elapsedSeconds: elapsed,
                utteranceMarkers: includeMarkerReplayDetails ? replayRows.filter { $0.contains("kind=utterance") } : markerReceipts(kind: "utterance", includeReplayDetails: false),
                backgroundMarkers: includeMarkerReplayDetails ? replayRows.filter { $0.contains("kind=background") } : markerReceipts(kind: "background", includeReplayDetails: false),
                channelCount: channelCount,
                channelRMS: channelRMS.map { sqrt($0 / Double(max(1, inputFrameCount))) },
                channelPeak: channelPeak,
                monoRMS: sqrt(monoSquareSum / Double(max(1, inputFrameCount))),
                monoPeak: monoPeak,
                clippedSamples: clippedSampleCount,
                stereoCancellationRatio: cancellationWeight > 0 ? cancellationWeightedSum / cancellationWeight : 0,
                resamplingRatio: sourceSamplesForRate > 0 ? Double(resampledSampleCount) / Double(sourceSamplesForRate) : 0,
                windowFeatureSummaries: replayRows
            )
        }
    }

    private func markerReceipts(kind: String, includeReplayDetails: Bool) -> [String] {
        if includeReplayDetails { return markerReports().filter { $0.contains("kind=\(kind)") } }
        return markers.filter { $0.kind == kind }.map { marker in
            "session_id=\(sessionID) kind=\(marker.kind) start_sample=\(marker.startSample) start_utc=\(ISO8601DateFormatter().string(from: marker.startWallTime)) end_sample=\(marker.endSample.map(String.init) ?? "open") end_utc=\(marker.endWallTime.map { ISO8601DateFormatter().string(from: $0) } ?? "open")"
        }
    }

    private func markerReports() -> [String] {
        markers.enumerated().compactMap { element in
            let (index, marker) = element
            guard let end = marker.endSample, let endWall = marker.endWallTime else { return nil }
            let windows = markerWindows[index] ?? []
            var rows = [String]()
            for window in windows {
                let covers = window.startSample <= marker.startSample && window.endSample >= end
                rows.append("session_id=\(sessionID) kind=\(marker.kind) window=[\(window.startSample),\(window.endSample)) score_time_s=\(Double(window.endSample)/16_000) actual_coreml_score=\(window.score) logits=\(window.logits) finite=true above_0.93=\(window.score >= ExperimentalCoreMLModel.threshold) consecutive_threshold_run=\(window.consecutiveThresholdRun) satisfies_two_consecutive=\(window.consecutiveThresholdRun >= ExperimentalCoreMLModel.minimumConsecutiveWindows) covers_entire_marker=\(covers) waveform_rms=\(window.waveformRMS) waveform_peak=\(window.waveformPeak) logmel_min=\(window.featureMin) logmel_max=\(window.featureMax) logmel_mean=\(window.featureMean) logmel_rms=\(window.featureRMS)")
            }
            return "session_id=\(sessionID) MARKER kind=\(marker.kind) start=\(ISO8601DateFormatter().string(from: marker.startWallTime)) end=\(ISO8601DateFormatter().string(from: endWall)) samples=[\(marker.startSample),\(end)) duration_s=\(Double(end-marker.startSample)/16000) intersecting_windows=\(windows.count) full_marker_coverage_windows=\(windows.filter { $0.startSample <= marker.startSample && $0.endSample >= end }.count)\n" + rows.joined(separator: "\n")
        }
    }

    private static func processCPUNanoseconds() -> Int64 {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = Int64(usage.ru_utime.tv_sec) * 1_000_000_000 + Int64(usage.ru_utime.tv_usec) * 1_000
        let system = Int64(usage.ru_stime.tv_sec) * 1_000_000_000 + Int64(usage.ru_stime.tv_usec) * 1_000
        return user + system
    }

    private func score(_ window: ExperimentalWakeWordWindow) throws {
        let timestamp = Double(window.endSample) / Double(ExperimentalWakeWordFrontend.sampleRate)
        latestScoreAudioSeconds = timestamp

        // 1. Strict Anti-Impulse / Loud-Transient Rejector:
        // Analyzes the 80ms subwindow energy envelope across the 1.28s buffer:
        // Rejects if voicedDurationMs < 280ms OR impulseConcentrationRatio >= 0.58
        let impulseMetrics = ExperimentalWakeWordFrontend.evaluateAntiImpulseMetrics(samples: window.samples)
        guard impulseMetrics.passesGate else {
            consecutiveThresholdRun = 0
            consecutiveCoreML85 = 0
            consecutiveDirectFast = 0
            consecutiveConditionA = 0
            consecutiveConditionB = 0
            latestDTWSimilarity = 0.0
            latestSpeakerSimilarity = 0.0
            lastAntiImpulsePassed = false
            if var burst = activeBurst, !burst.emitted {
                if !burst.antiImpulsePass && burst.peakCoreML == 0 {
                    let sanitized = (impulseMetrics.rejectionReason ?? "rejected").replacingOccurrences(of: " ", with: "_")
                    burst.reason = "anti_impulse:\(sanitized)"
                }
                advanceStage2CountdownIfArmed(&burst)
                activeBurst = burst
            }
            _ = triggerGate.consume(score: 0.0, timestamp: timestamp)
            lastScore = 0.0
            windowCount += 1
            return
        }
        lastAntiImpulsePassed = true

        // 2. Adaptive SNR / Sub-Window Peak VAD Gate:
        let (peakSubwindowRMS, noiseFloorRMS) = ExperimentalWakeWordFrontend.computeSubwindowRMSMetrics(samples: window.samples)
        guard ExperimentalWakeWordFrontend.passesAdaptiveVADGate(peakSubwindowRMS: peakSubwindowRMS, noiseFloorRMS: noiseFloorRMS) else {
            consecutiveThresholdRun = 0
            consecutiveCoreML85 = 0
            consecutiveDirectFast = 0
            consecutiveConditionA = 0
            consecutiveConditionB = 0
            latestDTWSimilarity = 0.0
            latestSpeakerSimilarity = 0.0
            if var burst = activeBurst, !burst.emitted {
                burst.antiImpulsePass = true
                if burst.peakCoreML == 0 {
                    burst.reason = "vad_below_threshold"
                }
                advanceStage2CountdownIfArmed(&burst)
                activeBurst = burst
            }
            _ = triggerGate.consume(score: 0.0, timestamp: timestamp)
            lastScore = 0.0
            windowCount += 1
            return
        }

        let uncalibratedBaseThreshold = max(0.85, triggerGate.threshold)
        let effectiveThreshold: Float
        if let personalThreshold = PersonalVoiceCalibrationService.cachedCalibratedThreshold {
            effectiveThreshold = personalThreshold
        } else {
            effectiveThreshold = uncalibratedBaseThreshold
        }
        let personalDTWThreshold = PersonalVoiceCalibrationService.cachedPersonalDTWThreshold ?? 0.74
        let personalSpeakerThreshold = PersonalVoiceCalibrationService.cachedPersonalSpeakerThreshold ?? 0.76
        let requiredConsecutive = max(1, triggerGate.requiredConsecutiveWindows)

        let start = DispatchTime.now().uptimeNanoseconds
        let prediction = try ExperimentalCoreMLModel.prediction(features: window.features, model: model)
        let score = prediction.probability
        guard score.isFinite, prediction.logits.allSatisfy(\.isFinite) else {
            nonfiniteScoreCount += 1
            throw ExperimentalWakeWordRuntimeError.invalidModelScore
        }
        finiteScoreCount += 1
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        inferenceMilliseconds.append(elapsed)
        windowCount += 1
        lastScore = score
        latestCoreMLScore = score
        maximumScore = max(maximumScore ?? score, score)

        // 3. Stage 1 Acoustic Matching: 5-Take 2D DTW + 13-MFCC Personal Speaker Voiceprint
        var dtwSimilarity: Float = 0.0
        let userTemplates = PersonalVoiceCalibrationService.savedPersonalVoiceTemplates
        let hasPersonalTemplates = (userTemplates != nil && !userTemplates!.isEmpty)
        if let templates = userTemplates, !templates.isEmpty {
            let candidateFrames = ExperimentalWakeWordFrontend.extractActiveSpeechFrames(samples: window.samples)
            dtwSimilarity = ExperimentalWakeWordFrontend.computeDTWTemplateSimilarity(
                candidateFrames: candidateFrames,
                templates: templates
            )
        }
        self.latestDTWSimilarity = dtwSimilarity

        var speakerSimilarity: Float = 0.0
        let enrolledVoiceprint = PersonalVoiceCalibrationService.savedPersonalSpeakerVoiceprint
        let hasSpeakerVoiceprint = (enrolledVoiceprint != nil)
        if let enrolled = enrolledVoiceprint,
           let candidateVoiceprint = ExperimentalWakeWordFrontend.computeSpeakerVoiceprint(samples: window.samples, sampleRate: ExperimentalWakeWordFrontend.sampleRate) {
            speakerSimilarity = ExperimentalWakeWordFrontend.computeSpeakerSimilarity(
                candidate: candidateVoiceprint,
                enrolled: enrolled
            )
        }
        self.latestSpeakerSimilarity = speakerSimilarity

        if var burst = activeBurst, !burst.emitted {
            burst.antiImpulsePass = true
            burst.peakCoreML = max(burst.peakCoreML, score)
            burst.peakDTW = max(burst.peakDTW, dtwSimilarity)
            burst.peakSpeakerSim = max(burst.peakSpeakerSim, speakerSimilarity)
            activeBurst = burst
        }

        // Live diagnostic log line when speech onset (peakSubwindowRMS >= 0.008) is detected:
        if peakSubwindowRMS >= 0.008, VoiceDebugLog.isEnabled {
            print("[WakeWord] Speech Window: peakRMS=\(String(format: "%.4f", peakSubwindowRMS)), score=\(String(format: "%.3f", score)), dtw=\(String(format: "%.3f", dtwSimilarity)), spkSim=\(String(format: "%.3f", speakerSimilarity)), voiced=\(Int(impulseMetrics.voicedDurationMs))ms, impulseRatio=\(String(format: "%.2f", impulseMetrics.impulseConcentrationRatio)), target=\(String(format: "%.2f", effectiveThreshold))")
        }

        // 4. Two-Stage Cascaded Trigger Logic
        let shouldTrigger: Bool
        let triggerScore: Float
        let triggerReason: String
        let triggerLabel: String

        if hasSpeakerVoiceprint {
            // Enrolled Speaker Mode (Personal 13-MFCC Voiceprint + Self-Consistent Thresholds):
            // Direct Fast Trigger:
            // (coreML >= personalCoreMLThreshold AND spkSim >= personalSpeakerThreshold)
            // OR (coreML >= 0.90 AND dtw >= personalDTWThreshold) across 2 consecutive 80ms strides
            let directCoreMLSpeaker = (score >= effectiveThreshold && speakerSimilarity >= personalSpeakerThreshold)
            let directHighCoreMLDTW = (score >= 0.90 && hasPersonalTemplates && dtwSimilarity >= personalDTWThreshold)
            let directFastActive = directCoreMLSpeaker || directHighCoreMLDTW
            consecutiveDirectFast = directFastActive ? consecutiveDirectFast + 1 : 0

            if consecutiveDirectFast >= 2 {
                shouldTrigger = true
                triggerScore = score
                triggerReason = directCoreMLSpeaker ? "direct_coreml_speaker" : "direct_coreml_dtw"
                triggerLabel = "Stage-1 Direct Fast Trigger (score=\(String(format: "%.3f", score)), spkSim=\(String(format: "%.3f", speakerSimilarity)), dtw=\(String(format: "%.3f", dtwSimilarity)))"
            } else {
                shouldTrigger = false
                triggerScore = score
                triggerLabel = "none"

                // Check On-Demand Stage 2 Exact-Phrase Verification bar:
                // (coreML >= 0.62 OR dtw >= personalDTWThreshold) AND spkSim >= personalSpeakerThreshold - 0.05
                let meetsStage2Bar = (score >= 0.62 || (hasPersonalTemplates && dtwSimilarity >= personalDTWThreshold))
                    && (speakerSimilarity >= (personalSpeakerThreshold - 0.05))

                if meetsStage2Bar {
                    triggerReason = "stage2_borderline_armed"
                    if var burst = activeBurst, !burst.emitted, !burst.stage2InFlight, !burst.stage2Completed {
                        let localEnd = min(burstSamples16k.count, max(0, Int(window.endSample - burstBufferBaseSample)))
                        let localStart = max(0, localEnd - 24_000) // 1.5s buffered burst
                        let slice = localEnd > localStart ? Array(burstSamples16k[localStart..<localEnd]) : window.samples
                        if !burst.stage2Armed || score >= burst.stage2PeakScore {
                            burst.stage2Armed = true
                            burst.stage2Audio = slice
                            burst.stage2PeakScore = max(burst.stage2PeakScore, score)
                            burst.stage2PeakTimestamp = timestamp
                            burst.framesSinceStage2Armed = 0
                        } else {
                            burst.framesSinceStage2Armed += 1
                            if burst.framesSinceStage2Armed >= 3 {
                                launchStage2VerificationLocked(burst: &burst)
                            }
                        }
                        activeBurst = burst
                    }
                } else {
                    if speakerSimilarity < (personalSpeakerThreshold - 0.05) && (score >= 0.62 || dtwSimilarity >= personalDTWThreshold) {
                        triggerReason = "speaker_voiceprint_mismatch"
                    } else {
                        triggerReason = directFastActive ? "awaiting_second_direct_frame" : "coreml_below_threshold"
                    }
                    if var burst = activeBurst, !burst.emitted {
                        advanceStage2CountdownIfArmed(&burst)
                        activeBurst = burst
                    }
                }
            }
        } else {
            // Uncalibrated or template-only compatibility mode (DTW never blocks CoreML >= 0.85 2-frame hits)
            let condCoreML85Active = (score >= 0.85)
            consecutiveCoreML85 = condCoreML85Active ? consecutiveCoreML85 + 1 : 0
            let triggerCoreML85 = (consecutiveCoreML85 >= 2)

            let condCoreMLActive = (score >= uncalibratedBaseThreshold)
            consecutiveThresholdRun = condCoreMLActive ? consecutiveThresholdRun + 1 : 0
            let triggerCoreML = (consecutiveThresholdRun >= requiredConsecutive)

            let condBActive = hasPersonalTemplates && (score >= effectiveThreshold && dtwSimilarity >= 0.68)
            consecutiveConditionB = condBActive ? consecutiveConditionB + 1 : 0
            let triggerConditionB = (consecutiveConditionB >= requiredConsecutive)

            let condAActive = hasPersonalTemplates && (dtwSimilarity >= 0.78 && score >= 0.45)
            consecutiveConditionA = condAActive ? consecutiveConditionA + 1 : 0
            let triggerConditionA = (consecutiveConditionA >= 2)

            if triggerCoreML85 {
                shouldTrigger = true
                triggerScore = score
                triggerReason = "coreml_2frame_ge_0.85"
                triggerLabel = "CoreML 2-Frame >=0.85 (score=\(String(format: "%.3f", score)), dtw=\(String(format: "%.3f", dtwSimilarity)))"
            } else if triggerCoreML {
                shouldTrigger = true
                triggerScore = score
                triggerReason = "coreml_base_threshold"
                triggerLabel = "CoreML Standard \(requiredConsecutive)-window (score=\(String(format: "%.3f", score)), dtw=\(String(format: "%.3f", dtwSimilarity)))"
            } else if triggerConditionB {
                shouldTrigger = true
                triggerScore = max(score, dtwSimilarity)
                triggerReason = "calibration_boosted_dtw"
                triggerLabel = "Condition B (Calibrated Boost + DTW: score=\(String(format: "%.3f", score)), dtw=\(String(format: "%.3f", dtwSimilarity)))"
            } else if triggerConditionA {
                shouldTrigger = true
                triggerScore = max(score, dtwSimilarity)
                triggerReason = "calibration_dtw_match"
                triggerLabel = "Condition A (2D DTW Match: dtw=\(String(format: "%.3f", dtwSimilarity)), score=\(String(format: "%.3f", score)))"
            } else {
                shouldTrigger = false
                triggerScore = score
                triggerReason = (score >= 0.85) ? "awaiting_second_ge_0.85_frame" : "coreml_below_threshold"
                triggerLabel = "none"
            }
        }

        if var burst = activeBurst, !burst.emitted, !shouldTrigger {
            if score >= burst.peakCoreML || burst.reason == "no_windows" || burst.reason == "vad_below_threshold" || burst.reason.hasPrefix("anti_impulse:") {
                burst.reason = triggerReason
                activeBurst = burst
            }
        }

        let squares = window.samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        let peak = window.samples.reduce(Float.zero) { max($0, abs($1)) }
        let featureMin = window.features.min() ?? 0
        let featureMax = window.features.max() ?? 0
        let featureMean = window.features.reduce(0, +) / Float(max(1, window.features.count))
        let featureRMS = sqrt(window.features.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, window.features.count)))
        ring.append(LiveMarkedWindow(startSample: window.startSample, endSample: window.endSample, score: score,
            logits: prediction.logits, waveformRMS: sqrt(squares / Double(max(1, window.samples.count))), waveformPeak: Double(peak),
            featureMin: featureMin, featureMax: featureMax, featureMean: featureMean, featureRMS: Float(featureRMS), consecutiveThresholdRun: consecutiveThresholdRun,
            samples: window.samples, features: window.features))
        if ring.count > 48 { ring.removeFirst(ring.count - 48) }
        for (index, marker) in markers.enumerated() {
            guard let markerEnd = marker.endSample,
                  window.endSample > marker.startSample, window.startSample < markerEnd else { continue }
            var captured = markerWindows[index] ?? []
            if !captured.contains(where: { $0.startSample == window.startSample }) {
                captured.append(ring.last!)
                markerWindows[index] = captured
            }
        }

        if score >= (effectiveThreshold - 0.06) { aboveThresholdCount += 1 }

        if shouldTrigger {
            if let trigger = triggerGate.consume(
                score: triggerScore,
                timestamp: timestamp,
                overrideThreshold: 0.40,
                overrideConsecutive: 1
            ) {
                triggerCount += 1
                lastDetectionAudioSeconds = trigger.timestampSeconds
                stage2Task?.cancel()
                stage2Task = nil
                if var burst = activeBurst {
                    burst.stage2Armed = false
                    burst.stage2InFlight = false
                    burst.triggered = true
                    burst.reason = triggerReason
                    activeBurst = burst
                    emitBurstTraceIfNeeded()
                }
                if VoiceDebugLog.isEnabled {
                    print("[WakeWord] Trigger Fired! \(triggerLabel), voiced=\(Int(impulseMetrics.voicedDurationMs))ms, impulseRatio=\(String(format: "%.2f", impulseMetrics.impulseConcentrationRatio))")
                }
                onTrigger(trigger)
            }
        } else {
            _ = triggerGate.consume(score: 0.0, timestamp: timestamp)
        }
    }

    private func advanceStage2CountdownIfArmed(_ burst: inout BurstTraceState) {
        guard burst.stage2Armed, !burst.stage2InFlight, !burst.stage2Completed, !burst.stage2Audio.isEmpty else { return }
        burst.framesSinceStage2Armed += 1
        if burst.framesSinceStage2Armed >= 3 {
            launchStage2VerificationLocked(burst: &burst)
        }
    }

    private func launchStage2VerificationLocked(burst: inout BurstTraceState) {
        guard !burst.stage2InFlight, !burst.stage2Completed, !burst.stage2Audio.isEmpty else { return }
        burst.stage2InFlight = true
        burst.stage2Armed = false
        let burstID = burst.burstID
        let audioSlice = burst.stage2Audio
        let peakScore = burst.stage2PeakScore
        let peakTimestamp = burst.stage2PeakTimestamp
        let transcriber = self.stage2Transcriber

        stage2Task?.cancel()
        stage2Task = Task.detached(priority: .userInitiated) { [weak self] in
            let rawText = await transcriber(audioSlice)
            guard !Task.isCancelled else { return }
            let words = PersonalVoiceCalibrationService.normalizeTranscriptWords(rawText)
            let normalized = words.joined(separator: " ")
            let isExactPhrase = (words == ["amora"] || words == ["hey", "amora"])

            self?.queue.async { [weak self] in
                guard let self else { return }
                guard var currentBurst = self.activeBurst, currentBurst.burstID == burstID else { return }
                currentBurst.stage2InFlight = false
                currentBurst.stage2Completed = true
                currentBurst.stage2Text = normalized.isEmpty ? "empty" : normalized

                if isExactPhrase && !currentBurst.emitted {
                    if let trigger = self.triggerGate.consume(
                        score: peakScore,
                        timestamp: peakTimestamp,
                        overrideThreshold: 0.40,
                        overrideConsecutive: 1
                    ) {
                        self.triggerCount += 1
                        self.lastDetectionAudioSeconds = trigger.timestampSeconds
                        currentBurst.triggered = true
                        currentBurst.reason = "stage2_exact_phrase"
                        self.activeBurst = currentBurst
                        self.emitBurstTraceIfNeeded()
                        if VoiceDebugLog.isEnabled {
                            print("[WakeWord] Trigger Fired! Stage-2 Exact Phrase Confirmed (text=\"\(normalized)\", score=\(String(format: "%.3f", peakScore)), spkSim=\(String(format: "%.3f", currentBurst.peakSpeakerSim)))")
                        }
                        self.onTrigger(trigger)
                    }
                } else if !currentBurst.emitted {
                    currentBurst.triggered = false
                    currentBurst.reason = "stage2_phrase_rejected"
                    self.activeBurst = currentBurst
                    if currentBurst.pendingEndAfterStage2 {
                        self.emitBurstTraceIfNeeded()
                    }
                }

                if self.activeBurst?.pendingEndAfterStage2 == true {
                    self.activeBurst = nil
                    self.clearSlidingWindowState()
                }
            }
        }
    }

    private static let defaultOfflineStage2Transcribe: @Sendable ([Float]) async -> String? = { samples16k in
        guard !samples16k.isEmpty else { return nil }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else { return nil }
        let silencePad = [Float](repeating: 0, count: 4_800) // 300ms silence pad
        let padded = silencePad + samples16k + silencePad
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
                timeoutSeconds: 1.5
            ) { transcript in
                continuation.resume(returning: transcript)
            }
        }
    }
}

/// Experimental Core ML engine. It is disabled unless explicitly selected by
/// `AMORA_EXPERIMENTAL_WAKEWORD_MODE=manualMicrophone` or `shadow`.
@MainActor
final class ExperimentalCoreMLWakeWordEngine: AmoraWakeWordEngine {
    let engineName = "AMORA Core ML (Experimental, Local)"
    let wakePhrase = "AMORA"
    var sensitivity: Double = 0.7 // Frozen model threshold is independent of this legacy protocol property.
    private(set) var isListening = false
    private(set) var isPaused = false
    private var captureEngine: AVAudioEngine?
    private var onWakeWordDetected: (@MainActor (WakeWordDetectionResult) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?
    private var processor: ExperimentalCoreMLStreamingProcessor?
    private var captureStartedAt: Date?
    private(set) var inputFormatDescription: String?
    private(set) var inputDeviceDescription: String?
    private(set) var lastLiveDiagnostics: ExperimentalWakeWordLiveDiagnostics?
    private(set) var lastShadowConfidence: Float?
    private(set) var shadowDetectionCount = 0

    func markDiagnostic(kind: String, phase: String) -> String {
        guard let processor else { return "marker unavailable: experimental capture is not active" }
        return processor.mark(kind: kind, phase: phase)
    }

    var isAvailable: Bool {
        ExperimentalWakeWordMode.configured != .disabled
    }

    func start(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        guard ExperimentalWakeWordMode.configured == .manualMicrophone else {
            throw WakeWordError.engineNotAvailable("Set AMORA_EXPERIMENTAL_WAKEWORD_MODE=manualMicrophone to start the manual experimental microphone test.")
        }
        try startCapture(onWakeWordDetected: onWakeWordDetected, onError: onError)
    }

    func stop() {
        _ = stopWithDiagnostics()
    }

    func stopWithDiagnostics() -> ExperimentalWakeWordLiveDiagnostics? {
        if let captureEngine {
            captureEngine.inputNode.removeTap(onBus: 0)
            captureEngine.stop()
            // Do NOT call captureEngine.reset() - disrupts shared CoreAudio HAL output unit and mutes Mac speakers
        }
        captureEngine = nil
        let diagnostics = processor?.diagnosticSnapshot(includeMarkerReplayDetails: true)
        processor?.reset()
        processor = nil
        isListening = false
        isPaused = false
        onWakeWordDetected = nil
        onError = nil
        captureStartedAt = nil
        inputFormatDescription = nil
        inputDeviceDescription = nil
        lastLiveDiagnostics = diagnostics
        return diagnostics
    }

    func liveDiagnostics(includeMarkerDetails: Bool = false) -> ExperimentalWakeWordLiveDiagnostics? {
        processor?.diagnosticSnapshot(includeMarkerReplayDetails: includeMarkerDetails)
    }

    static func defaultInputDeviceDescription() -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return "unavailable" }
        address.mSelector = kAudioObjectPropertyName
        var name: CFString = "Unknown input device" as CFString
        size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        return status == noErr ? name as String : "device_id=\(device)"
    }

    func pause() {
        guard isListening else { return }
        isPaused = true
        captureEngine?.pause()
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        do { try captureEngine?.start() } catch { onError?(error) }
    }

    func flushBuffers(cooldownSeconds: Double = 3.0) {
        processor?.flushBuffers(cooldownSeconds: cooldownSeconds)
    }

    /// Loads the model for an existing microphone tap. The callback is diagnostic
    /// only; shadow scores can never reach WakeWordService.handleWakeWordDetected.
    func prepareShadowMode(onDiagnosticTrigger: @escaping @MainActor (ExperimentalWakeWordTrigger) -> Void) throws {
        guard ExperimentalWakeWordMode.configured == .shadow else {
            throw WakeWordError.engineNotAvailable("Set AMORA_EXPERIMENTAL_WAKEWORD_MODE=shadow to enable shadow inference.")
        }
        let model = try ExperimentalCoreMLModel.load()
        processor = makeProcessor(model: model, onDiagnosticTrigger: onDiagnosticTrigger)
    }

    /// Receives a copied mono chunk from NativeAcousticWakeWordEngine's existing tap.
    /// It never starts a second microphone capture and never triggers AMORA actions.
    func consumeShadowBuffer(_ buffer: AVAudioPCMBuffer) {
        guard ExperimentalWakeWordMode.configured == .shadow, let processor else { return }
        do {
            let samples = try ExperimentalPCMConverter.monoSamples(from: buffer)
            processor.append(samples, sourceRate: Int(buffer.format.sampleRate.rounded()), channels: ExperimentalPCMConverter.measurement(from: buffer, mono: samples))
        } catch { onError?(error) }
    }

    private func startCapture(
        onWakeWordDetected: @escaping @MainActor (WakeWordDetectionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        stop()
        self.onWakeWordDetected = onWakeWordDetected
        self.onError = onError
        let model = try ExperimentalCoreMLModel.load()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32 || format.commonFormat == .pcmFormatInt16 || format.commonFormat == .pcmFormatInt32 else {
            throw ExperimentalWakeWordRuntimeError.unsupportedPCMFormat
        }
        inputFormatDescription = "rate=\(Int(format.sampleRate.rounded()))Hz channels=\(format.channelCount) commonFormat=\(format.commonFormat.rawValue) interleaved=\(format.isInterleaved)"
        inputDeviceDescription = Self.defaultInputDeviceDescription()
        let localProcessor = makeProcessor(model: model) { [weak self] trigger in
            guard let self else { return }
            self.onWakeWordDetected?(WakeWordDetectionResult(
                wakePhrase: "AMORA",
                confidence: trigger.score,
                timestamp: (self.captureStartedAt ?? Date()).addingTimeInterval(trigger.timestampSeconds),
                bufferedAudio: []
            ))
        }
        processor = localProcessor
        let tapHandler = Self.makeDiagnosticTapHandler(processor: localProcessor) { [weak self] error in
            self?.onError?(error)
        }
        AudioTapBridge.installNonIsolatedTap(
            on: input,
            bus: 0,
            bufferSize: 1024,
            format: format,
            handler: tapHandler
        )
        engine.prepare()
        do {
            try engine.start()
            captureEngine = engine
            captureStartedAt = Date()
            isListening = true
        } catch {
            input.removeTap(onBus: 0)
            throw WakeWordError.audioEngineError(error.localizedDescription)
        }
    }

    private nonisolated static func makeDiagnosticTapHandler(
        processor: ExperimentalCoreMLStreamingProcessor,
        onError: @escaping @MainActor @Sendable (Error) -> Void
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { buffer, when in
            do {
                let samples = try ExperimentalPCMConverter.monoSamples(from: buffer)
                processor.append(
                    samples,
                    sourceRate: Int(buffer.format.sampleRate.rounded()),
                    sampleTime: when.isSampleTimeValid ? when.sampleTime : nil,
                    channels: ExperimentalPCMConverter.measurement(from: buffer, mono: samples)
                )
            } catch {
                Task { @MainActor in
                    onError(error)
                }
            }
        }
    }

    private func makeProcessor(
        model: MLModel,
        onDiagnosticTrigger: (@MainActor (ExperimentalWakeWordTrigger) -> Void)? = nil
    ) -> ExperimentalCoreMLStreamingProcessor {
        ExperimentalCoreMLStreamingProcessor(
            model: model,
            onTrigger: { [weak self] trigger in
                Task { @MainActor in
                    guard let self else { return }
                    self.lastShadowConfidence = trigger.score
                    self.shadowDetectionCount += 1
                    onDiagnosticTrigger?(trigger)
                }
            },
            onError: { [weak self] message in
                Task { @MainActor in self?.onError?(WakeWordError.audioEngineError(message)) }
            }
        )
    }
}
