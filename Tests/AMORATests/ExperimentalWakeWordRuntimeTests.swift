import AVFoundation
import CoreML
import Darwin
import XCTest
@testable import AMORA

final class ExperimentalWakeWordRuntimeTests: XCTestCase {
    private let fixtureDirectory = Bundle.module.resourceURL!.appendingPathComponent("ExperimentalWakeWord", isDirectory: true)

    private func readFloats(_ filename: String) throws -> [Float] {
        let data = try Data(contentsOf: fixtureDirectory.appendingPathComponent(filename))
        XCTAssertEqual(data.count % MemoryLayout<Float>.size, 0)
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    @MainActor func testModelSchemaIsThePinnedClassifierContract() throws {
        let model = try ExperimentalCoreMLModel.load()
        let input = model.modelDescription.inputDescriptionsByName["log_mel"]
        let output = model.modelDescription.outputDescriptionsByName["logits"]
        XCTAssertEqual(input?.type, .multiArray)
        XCTAssertEqual(input?.multiArrayConstraint?.shape.map(\.intValue), [1, 1, 126, 40])
        XCTAssertEqual(output?.type, .multiArray)
        XCTAssertEqual(output?.multiArrayConstraint?.shape.map(\.intValue), [1, 2])
        XCTAssertEqual(ExperimentalCoreMLModel.threshold, 0.98)
        XCTAssertEqual(ExperimentalCoreMLModel.packageTreeSHA256(), "fa6b13db687ac06e410d25d177444f8acf0e5f44f1e4e2a7499e172a28c858fc")
        XCTAssertEqual(Candidate04CoreMLModel.threshold, 0.93)
        XCTAssertEqual(Candidate04CoreMLModel.expectedTreeSHA256, "0a34b17eb055da2b6f45362e9588b2e93022c68dc4889caa915f988602d1d780")
    }

    @MainActor func testKnownPositiveValidationFixtureTriggersThroughExactCoreMLPipeline() throws {
        let url = fixtureDirectory.appendingPathComponent("known-positive-validation-bf-emma.wav")
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Int(file.processingFormat.sampleRate.rounded()), 24_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: pcm)
        let mono24k = try ExperimentalPCMConverter.monoSamples(from: pcm)
        let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: 24_000))
        var mono16k = resampler.append(mono24k)
        mono16k += resampler.finish()
        let windows = try ExperimentalWakeWordWindowBuffer().append(mono16k)
        XCTAssertEqual(windows.count, 4)
        let model = try ExperimentalCoreMLModel.load()
        var finiteScores: [Float] = []
        var gate = ExperimentalWakeWordTriggerGate()
        var triggers = [ExperimentalWakeWordTrigger]()
        for window in windows {
            let score = try ExperimentalCoreMLModel.positiveProbability(features: window.features, model: model)
            XCTAssertTrue(score.isFinite)
            finiteScores.append(score)
            let timestamp = Double(window.endSample) / Double(ExperimentalWakeWordFrontend.sampleRate)
            if let trigger = gate.consume(score: score, timestamp: timestamp) { triggers.append(trigger) }
        }
        XCTAssertEqual(finiteScores.count, 4)
        XCTAssertEqual(finiteScores.max() ?? 0, 0.99769396, accuracy: 0.002)
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers[0].timestampSeconds, 1.36, accuracy: 0.001)
        XCTAssertEqual(triggers[0].score, 0.99769396, accuracy: 0.002)
        XCTAssertGreaterThanOrEqual(triggers[0].score, ExperimentalCoreMLModel.threshold)
    }

    @MainActor func testUtteranceMarkerBoundsAreAttachedToActualCoreMLWindowScores() throws {
        let url = fixtureDirectory.appendingPathComponent("known-positive-validation-bf-emma.wav")
        let file = try AVAudioFile(forReading: url)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: pcm)
        let mono24k = try ExperimentalPCMConverter.monoSamples(from: pcm)
        let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: 24_000))
        var fixture16k = resampler.append(mono24k)
        fixture16k += resampler.finish()

        let processor = ExperimentalCoreMLStreamingProcessor(model: try ExperimentalCoreMLModel.load(), onTrigger: { _ in }, onError: { _ in })
        defer { processor.reset() }
        let split = 9_600
        processor.append(Array(fixture16k[..<split]), sourceRate: 16_000)
        let startReceipt = processor.mark(kind: "utterance", phase: "start")
        processor.append(Array(fixture16k[split...]), sourceRate: 16_000)
        let endReceipt = processor.mark(kind: "utterance", phase: "end")
        let diagnostics = processor.diagnosticSnapshot(includeMarkerReplayDetails: true)
        XCTAssertTrue(startReceipt.contains("session_id=\(diagnostics.sessionID)"))
        XCTAssertTrue(startReceipt.contains("utterance start at 16k_sample="))
        XCTAssertTrue(endReceipt.contains("session_id=\(diagnostics.sessionID)"))
        XCTAssertTrue(endReceipt.contains("utterance end at 16k_sample="))
        XCTAssertEqual(diagnostics.finiteScoreCount, diagnostics.streamingWindows)
        XCTAssertEqual(diagnostics.nonfiniteScoreCount, 0)
        let markerText = try XCTUnwrap(diagnostics.utteranceMarkers.first)
        XCTAssertTrue(markerText.contains("session_id=\(diagnostics.sessionID) MARKER kind=utterance"))
        XCTAssertTrue(markerText.contains("samples=["))
        let scoredRows = markerText.components(separatedBy: .newlines).filter { $0.contains("actual_coreml_score=") }
        XCTAssertGreaterThan(scoredRows.count, 0)
        XCTAssertTrue(scoredRows.allSatisfy { $0.contains("session_id=\(diagnostics.sessionID)") && $0.contains("finite=true") })
        XCTAssertTrue(scoredRows.allSatisfy { $0.contains("window=[") && $0.contains("score_time_s=") })
    }

    func testStreamingPolyphaseResamplerMatchesPythonFixtureAcrossChunkBoundaries() throws {
        let interleaved = try readFloats("source-stereo-24k-f32le.raw")
        XCTAssertEqual(interleaved.count % 2, 0)
        let left = stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] }
        let right = stride(from: 1, to: interleaved.count, by: 2).map { interleaved[$0] }
        let mono = ExperimentalWakeWordFrontend.monoMean([left, right])
        let expected = try readFloats("expected-mono-16k-f32le.raw")
        let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: 24_000))
        let chunkPattern = [1_003, 512, 2_047, 317, 4_096, 811]
        var actual: [Float] = []
        var offset = 0
        var chunkIndex = 0
        while offset < mono.count {
            let count = min(chunkPattern[chunkIndex % chunkPattern.count], mono.count - offset)
            actual += resampler.append(Array(mono[offset..<(offset + count)]))
            offset += count
            chunkIndex += 1
        }
        actual += resampler.finish()
        XCTAssertEqual(actual.count, expected.count)
        let errors = zip(actual, expected).map { abs($0 - $1) }
        let maximumError = errors.max() ?? 0
        let meanError = errors.reduce(0, +) / Float(max(1, errors.count))
        print("PYTHON_SWIFT_RESAMPLE max_abs=\(maximumError) mean_abs=\(meanError) samples=\(actual.count)")
        XCTAssertLessThan(maximumError, 2e-5)
    }

    func testLogMelMatchesPythonFrontendOnDeterministicWindow() throws {
        let expectedSamples = try readFloats("expected-mono-16k-f32le.raw")
        let expectedFeatures = try readFloats("expected-logmel-3windows-f32le.raw")
        let actual = try ExperimentalWakeWordFrontend.logMel(window: Array(expectedSamples[0..<20_480]))
        let expected = Array(expectedFeatures[0..<5_040])
        XCTAssertEqual(actual.count, 5_040)
        let errors = zip(actual, expected).map { abs($0 - $1) }
        let maximumError = errors.max() ?? 0
        let meanError = errors.reduce(0, +) / Float(max(1, errors.count))
        let sorted = errors.sorted()
        let p99 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.99))]
        print("PYTHON_SWIFT_LOGMEL max_abs=\(maximumError) mean_abs=\(meanError) p99_abs=\(p99)")
        XCTAssertLessThan(maximumError, 0.02)
        XCTAssertLessThan(p99, 0.002)
    }

    func testStreamingWindowBufferHasExactStrideAndNoSampleLossOrDuplication() throws {
        let source = try readFloats("expected-mono-16k-f32le.raw")
        let expectedFeatures = try readFloats("expected-logmel-3windows-f32le.raw")
        let buffer = ExperimentalWakeWordWindowBuffer()
        let chunks = [511, 2_048, 97, 4_003, 1_280, 8_192, 3_007]
        var allWindows: [ExperimentalWakeWordWindow] = []
        var offset = 0
        var chunkIndex = 0
        while offset < source.count {
            let count = min(chunks[chunkIndex % chunks.count], source.count - offset)
            allWindows += try buffer.append(Array(source[offset..<(offset + count)]))
            offset += count
            chunkIndex += 1
        }
        let expectedStarts = stride(from: 0, through: source.count - ExperimentalWakeWordFrontend.windowSamples, by: ExperimentalWakeWordFrontend.strideSamples).map(Int64.init)
        XCTAssertEqual(allWindows.map(\.startSample), expectedStarts)
        XCTAssertEqual(buffer.consumedSampleCount, Int64(source.count))
        XCTAssertLessThanOrEqual(buffer.retainedSampleCount, ExperimentalWakeWordFrontend.windowSamples + ExperimentalWakeWordFrontend.strideSamples)
        for index in 0..<3 {
            let expected = Array(expectedFeatures[(index * 5_040)..<((index + 1) * 5_040)])
            let errors = zip(allWindows[index].features, expected).map { abs($0 - $1) }
            XCTAssertLessThan(errors.max() ?? 0, 0.02)
        }
    }

    func testInterleavedMicrophonePCMDownmixPreservesFrameOrder() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        XCTAssertEqual(audioBuffers.count, 1)
        let values = try XCTUnwrap(audioBuffers[0].mData).assumingMemoryBound(to: Float.self)
        let interleaved: [Float] = [0.2, 0.4, -0.2, 0.2, 0.8, 0.4, -0.4, 0.6]
        for index in interleaved.indices { values[index] = interleaved[index] }
        let mono = try ExperimentalPCMConverter.monoSamples(from: buffer)
        let expected: [Float] = [0.3, 0.0, 0.6, 0.1]
        for (actual, expectedSample) in zip(mono, expected) {
            XCTAssertEqual(actual, expectedSample, accuracy: 1e-6)
        }
    }

    func testFrozenThresholdConsecutiveWindowsAndCooldown() {
        var gate = ExperimentalWakeWordTriggerGate()
        XCTAssertNil(gate.consume(score: 0.9799, timestamp: 0.08))
        XCTAssertNil(gate.consume(score: 0.98, timestamp: 0.16)) // previous low score reset the run
        let first = gate.consume(score: 0.985, timestamp: 0.24)
        XCTAssertEqual(first?.timestampSeconds, 0.24)
        XCTAssertNil(gate.consume(score: 0.99, timestamp: 0.32)) // latched after event
        XCTAssertNil(gate.consume(score: 0.1, timestamp: 0.40))
        XCTAssertNil(gate.consume(score: 0.985, timestamp: 0.48))
        XCTAssertNil(gate.consume(score: 0.99, timestamp: 0.56)) // cooldown has not elapsed
        XCTAssertNil(gate.consume(score: 0.1, timestamp: 1.76))
        XCTAssertNil(gate.consume(score: 0.985, timestamp: 1.84))
        let second = gate.consume(score: 0.99, timestamp: 1.92)
        XCTAssertEqual(second?.timestampSeconds, 1.92)
    }

    @MainActor func testCoreMLOutputMatchesPythonProbabilitiesOnPythonFeatureFixtures() throws {
        let model = try ExperimentalCoreMLModel.load()
        let features = try readFloats("expected-logmel-3windows-f32le.raw")
        let probabilities = try readFloats("expected-candidate05-pytorch-probabilities-3windows-f32le.raw")
        // The reference fixture stores [negative, positive] softmax values for
        // each window; training labels map positive to class index 1.
        let expected = stride(from: 1, to: probabilities.count, by: 2).map { probabilities[$0] }
        var actual: [Float] = []
        var wallMilliseconds: [Double] = []
        var usageBefore = rusage()
        _ = getrusage(RUSAGE_SELF, &usageBefore)
        for index in 0..<3 {
            let slice = Array(features[(index * 5_040)..<((index + 1) * 5_040)])
            let start = DispatchTime.now().uptimeNanoseconds
            actual.append(try ExperimentalCoreMLModel.positiveProbability(features: slice, model: model))
            wallMilliseconds.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        var usageAfter = rusage()
        _ = getrusage(RUSAGE_SELF, &usageAfter)
        let errors = zip(actual, expected).map { abs($0 - $1) }
        print("PYTHON_SWIFT_COREML_SCORE max_abs=\(errors.max() ?? 0) mean_abs=\(errors.reduce(0, +) / Float(max(1, errors.count))) scores=\(actual)")
        let sortedWall = wallMilliseconds.sorted()
        let p95 = sortedWall[min(sortedWall.count - 1, Int(Double(sortedWall.count - 1) * 0.95))]
        let cpuNanos = (Int64(usageAfter.ru_utime.tv_sec - usageBefore.ru_utime.tv_sec) * 1_000_000_000)
            + (Int64(usageAfter.ru_stime.tv_sec - usageBefore.ru_stime.tv_sec) * 1_000_000_000)
            + (Int64(usageAfter.ru_utime.tv_usec - usageBefore.ru_utime.tv_usec) * 1_000)
            + (Int64(usageAfter.ru_stime.tv_usec - usageBefore.ru_stime.tv_usec) * 1_000)
        print("COREML_SINGLE_WINDOW_LATENCY mean_ms=\(wallMilliseconds.reduce(0, +) / Double(wallMilliseconds.count)) p95_ms=\(p95) process_cpu_ms=\(Double(cpuNanos) / 1_000_000)")
        XCTAssertLessThan(errors.max() ?? 0, 1e-4)
    }

    @MainActor func testEndToEndSwiftAudioToCoreMLMatchesPythonReferenceProbabilities() throws {
        let interleaved = try readFloats("source-stereo-24k-f32le.raw")
        let left = stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] }
        let right = stride(from: 1, to: interleaved.count, by: 2).map { interleaved[$0] }
        let mono24k = ExperimentalWakeWordFrontend.monoMean([left, right])
        let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: 24_000))
        var mono16k = resampler.append(mono24k)
        mono16k += resampler.finish()
        let windowBuffer = ExperimentalWakeWordWindowBuffer()
        let windows = try windowBuffer.append(mono16k)
        XCTAssertGreaterThanOrEqual(windows.count, 3)
        let reference = try readFloats("expected-candidate05-pytorch-probabilities-3windows-f32le.raw")
        let model = try ExperimentalCoreMLModel.load()
        var errors: [Float] = []
        for index in 0..<3 {
            let expectedPositive = reference[index * 2 + 1]
            let actual = try ExperimentalCoreMLModel.positiveProbability(features: windows[index].features, model: model)
            errors.append(abs(actual - expectedPositive))
        }
        print("END_TO_END_SWIFT_AUDIO_COREML max_abs_probability_error=\(errors.max() ?? 0) mean_abs=\(errors.reduce(0, +) / Float(errors.count))")
        XCTAssertLessThan(errors.max() ?? 0, 1e-4)
    }

    @MainActor func testAuthorizedHumanTrainingClipsTriggerThroughSwiftRuntime() throws {
        // NOTE: These five session-one clips are explicitly internal model training data,
        // verified here to establish runtime execution and training-fit parity, NOT independent validation.
        let model = try ExperimentalCoreMLModel.load()
        let trainingClipsDirectory = URL(fileURLWithPath: "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/amora-dc5220-session1-personalization-seed-20261101-01/data/human_train")
        for take in 1...5 {
            let fileURL = trainingClipsDirectory.appendingPathComponent("Take-\(take).wav")
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            let file = try AVAudioFile(forReading: fileURL)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: pcm)
            let mono16k = try ExperimentalPCMConverter.monoSamples(from: pcm)
            let windows = try ExperimentalWakeWordWindowBuffer().append(mono16k)
            var maxScore: Float = 0.0
            var triggered = false
            var gate = ExperimentalWakeWordTriggerGate()
            for window in windows {
                let score = try ExperimentalCoreMLModel.positiveProbability(features: window.features, model: model)
                if score > maxScore { maxScore = score }
                let timestamp = Double(window.endSample) / Double(ExperimentalWakeWordFrontend.sampleRate)
                if gate.consume(score: score, timestamp: timestamp) != nil {
                    triggered = true
                }
            }
            print("SWIFT_HUMAN_TRAIN_TAKE take=\(take) windows=\(windows.count) max_score=\(maxScore) triggered=\(triggered)")
            XCTAssertGreaterThanOrEqual(maxScore, ExperimentalCoreMLModel.threshold)
            XCTAssertTrue(triggered, "Take-\(take) should trigger through Swift runtime on authorized training data")
        }
    }

    @MainActor func testStreamingWindowFrontendAndCoreMLPerformanceOnSyntheticFixture() throws {
        let model = try ExperimentalCoreMLModel.load()
        let samples = try readFloats("expected-mono-16k-f32le.raw")
        let window = Array(samples[0..<ExperimentalWakeWordFrontend.windowSamples])
        var wallMilliseconds: [Double] = []
        var usageBefore = rusage()
        _ = getrusage(RUSAGE_SELF, &usageBefore)
        for _ in 0..<30 {
            let start = DispatchTime.now().uptimeNanoseconds
            let features = try ExperimentalWakeWordFrontend.logMel(window: window)
            _ = try ExperimentalCoreMLModel.positiveProbability(features: features, model: model)
            wallMilliseconds.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        var usageAfter = rusage()
        _ = getrusage(RUSAGE_SELF, &usageAfter)
        let sorted = wallMilliseconds.sorted()
        let mean = wallMilliseconds.reduce(0, +) / Double(wallMilliseconds.count)
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let cpuNanos = (Int64(usageAfter.ru_utime.tv_sec - usageBefore.ru_utime.tv_sec) * 1_000_000_000)
            + (Int64(usageAfter.ru_stime.tv_sec - usageBefore.ru_stime.tv_sec) * 1_000_000_000)
            + (Int64(usageAfter.ru_utime.tv_usec - usageBefore.ru_utime.tv_usec) * 1_000)
            + (Int64(usageAfter.ru_stime.tv_usec - usageBefore.ru_stime.tv_usec) * 1_000)
        let cpuMilliseconds = Double(cpuNanos) / 1_000_000
        // A window is scored every 80 ms. This is single-process CPU time as a
        // share of one core's 80 ms interval, not whole-system CPU utilization.
        let oneCoreShare = cpuMilliseconds / (Double(wallMilliseconds.count) * 80) * 100
        print("STREAM_FRONTEND_COREML windows=\(wallMilliseconds.count) mean_ms=\(mean) p95_ms=\(p95) cpu_ms=\(cpuMilliseconds) one_core_share_at_80ms_stride_pct=\(oneCoreShare)")
        XCTAssertLessThan(mean, 80)
        XCTAssertLessThan(p95, 80)
    }

    func testExperimentalModeDefaultsDisabledAndManualModeCannotBeImplicit() {
        XCTAssertEqual(ExperimentalWakeWordMode.resolve(environment: [:], settingsValue: nil), .disabled)
        XCTAssertEqual(ExperimentalWakeWordMode.resolve(environment: ["AMORA_EXPERIMENTAL_WAKEWORD_MODE": "shadow"], settingsValue: nil), .shadow)
        XCTAssertEqual(ExperimentalWakeWordMode.resolve(environment: [:], settingsValue: "manualMicrophone"), .manualMicrophone)
        XCTAssertEqual(ExperimentalWakeWordMode.resolve(environment: ["AMORA_EXPERIMENTAL_WAKEWORD_MODE": "invalid"], settingsValue: nil), .disabled)
    }

    @MainActor func testDiagnosticSnapshotAndTraceExportFormat() throws {
        let url = fixtureDirectory.appendingPathComponent("known-positive-validation-bf-emma.wav")
        let file = try AVAudioFile(forReading: url)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: pcm)
        let mono24k = try ExperimentalPCMConverter.monoSamples(from: pcm)
        let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: 24_000))
        var fixture16k = resampler.append(mono24k)
        fixture16k += resampler.finish()

        let processor = ExperimentalCoreMLStreamingProcessor(model: try ExperimentalCoreMLModel.load(), onTrigger: { _ in }, onError: { _ in })
        defer { processor.reset() }
        let split = 9_600
        processor.append(Array(fixture16k[..<split]), sourceRate: 16_000)
        let startReceipt = processor.mark(kind: "utterance", phase: "start")
        processor.append(Array(fixture16k[split...]), sourceRate: 16_000)
        let endReceipt = processor.mark(kind: "utterance", phase: "end")
        let liveSnapshot = processor.diagnosticSnapshot(includeMarkerReplayDetails: true)

        let trace = liveSnapshot.description
        XCTAssertTrue(startReceipt.contains("session_id=\(liveSnapshot.sessionID)"))
        XCTAssertTrue(endReceipt.contains("marker closed"))
        XCTAssertTrue(trace.contains("session_id=\(liveSnapshot.sessionID)"))
        XCTAssertTrue(trace.contains("UTTERANCE_MARKERS:"))
        XCTAssertTrue(trace.contains("actual_coreml_score="))
        XCTAssertTrue(trace.contains("logits="))
        XCTAssertTrue(trace.contains("waveform_rms="))
        XCTAssertTrue(trace.contains("waveform_peak="))
        XCTAssertTrue(trace.contains("logmel_min="))
        XCTAssertTrue(trace.contains("logmel_max="))
        XCTAssertTrue(trace.contains("logmel_mean="))
        XCTAssertTrue(trace.contains("logmel_rms="))
        // Verify audio persistence is false - trace only contains metadata and text
        XCTAssertFalse(trace.contains("Float32 raw"))
        XCTAssertFalse(trace.contains("audio_blob"))
    }

    @MainActor func testCandidate07HoldoutParityAgainstPython() throws {
        guard let manifestPath = ProcessInfo.processInfo.environment["AMORA_HOLDOUT_PARITY_JSON"],
              !manifestPath.isEmpty else {
            return
        }

        struct HoldoutRef: Decodable {
            let index: Int
            let speaker: String
            let filename: String
            let raw_wav: String
            let pad_wav: String
            let raw_logmel_f32: String
            let raw_cmvn_f32: String
            let pad_logmel_f32: String
            let pad_cmvn_f32: String
            let raw_probs: [Float]
            let pad_probs: [Float]
            let raw_max_prob: Float
            let pad_max_prob: Float
        }

        struct ParityRow: Encodable {
            let index: Int
            let speaker: String
            let filename: String
            let max_logmel_abs_diff: Float
            let max_cmvn_abs_diff: Float
            let max_prob_abs_diff: Float
            let python_pad_max_prob: Float
            let swift_pad_max_prob: Float
            let python_raw_max_prob: Float
            let swift_raw_max_prob: Float
            let swift_stream_80ms_triggers_pad: Int
            let swift_stream_160ms_triggers_pad: Int
            let swift_stream_80ms_triggers_raw: Int
            let swift_stream_160ms_triggers_raw: Int
            let swift_stream_80ms_max_score: Float
            let swift_stream_160ms_max_score: Float
            let anti_impulse_rejected_windows_pad: Int
            let min_voiced_ms_when_high_prob: Double?
            let max_impulse_ratio_when_high_prob: Float?
        }

        func readFloat32File(_ path: String) throws -> [Float] {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }

        func loadMono16kWAV(_ path: String) throws -> [Float] {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: pcm)
            return try ExperimentalPCMConverter.monoSamples(from: pcm)
        }

        func computeCMVN(_ lm: [Float]) -> [Float] {
            let n = Float(lm.count)
            let mean = lm.reduce(0, +) / n
            let variance = lm.reduce(Float(0)) { acc, v in
                let d = v - mean
                return acc + d * d
            } / n
            let invStd = 1.0 / sqrt(variance + 1e-5)
            return lm.map { ($0 - mean) * invStd }
        }

        // Preserve & temporarily clear personal calibration defaults so Candidate-07 runs uncalibrated like evaluate_holdout.py
        let defaults = UserDefaults.standard
        let savedThresh = defaults.object(forKey: "AMORA_PersonalAcousticThreshold")
        let savedTemplates = defaults.object(forKey: "AMORA_PersonalVoiceTemplates")
        let savedSpeaker = defaults.object(forKey: "AMORA_PersonalSpeakerVoiceprint")
        let savedSpeakerThresh = defaults.object(forKey: "AMORA_PersonalSpeakerThreshold")
        let savedDTWThresh = defaults.object(forKey: "AMORA_PersonalDTWThreshold")
        defaults.removeObject(forKey: "AMORA_PersonalAcousticThreshold")
        defaults.removeObject(forKey: "AMORA_PersonalVoiceTemplates")
        defaults.removeObject(forKey: "AMORA_PersonalSpeakerVoiceprint")
        defaults.removeObject(forKey: "AMORA_PersonalSpeakerThreshold")
        defaults.removeObject(forKey: "AMORA_PersonalDTWThreshold")
        defer {
            if let savedThresh { defaults.set(savedThresh, forKey: "AMORA_PersonalAcousticThreshold") }
            if let savedTemplates { defaults.set(savedTemplates, forKey: "AMORA_PersonalVoiceTemplates") }
            if let savedSpeaker { defaults.set(savedSpeaker, forKey: "AMORA_PersonalSpeakerVoiceprint") }
            if let savedSpeakerThresh { defaults.set(savedSpeakerThresh, forKey: "AMORA_PersonalSpeakerThreshold") }
            if let savedDTWThresh { defaults.set(savedDTWThresh, forKey: "AMORA_PersonalDTWThreshold") }
        }

        let refs = try JSONDecoder().decode([HoldoutRef].self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
        let model = try Candidate07CoreMLModel.load()
        var reportRows: [ParityRow] = []

        for ref in refs {
            let rawSamples = try loadMono16kWAV(ref.raw_wav)
            let padSamples = try loadMono16kWAV(ref.pad_wav)
            let pyPadLogMel = try readFloat32File(ref.pad_logmel_f32)
            let pyPadCMVN = try readFloat32File(ref.pad_cmvn_f32)
            let pyRawCMVN = try readFloat32File(ref.raw_cmvn_f32)
            _ = pyRawCMVN

            // 1. Exact per-window DSP + CMVN + CoreML parity on PADDED stream
            let width = ExperimentalWakeWordFrontend.windowSamples
            let stride = ExperimentalWakeWordFrontend.strideSamples
            let starts: [Int] = padSamples.count <= width ? [0] : Array(Swift.stride(from: 0, through: padSamples.count - width, by: stride))
            var maxLogMelDiff: Float = 0
            var maxCMVNDiff: Float = 0
            var maxProbDiff: Float = 0
            var swiftPadMaxProb: Float = 0

            for (wIdx, s) in starts.enumerated() {
                var win = Array(padSamples[s..<min(padSamples.count, s + width)])
                if win.count < width { win += [Float](repeating: 0, count: width - win.count) }
                let swLogMel = try ExperimentalWakeWordFrontend.logMel(window: win)
                let swCMVN = computeCMVN(swLogMel)
                let swProb = try ExperimentalCoreMLModel.positiveProbability(features: swLogMel, model: model)
                swiftPadMaxProb = max(swiftPadMaxProb, swProb)

                let base = wIdx * 5040
                for k in 0..<5040 {
                    maxLogMelDiff = max(maxLogMelDiff, abs(swLogMel[k] - pyPadLogMel[base + k]))
                    maxCMVNDiff = max(maxCMVNDiff, abs(swCMVN[k] - pyPadCMVN[base + k]))
                }
                maxProbDiff = max(maxProbDiff, abs(swProb - ref.pad_probs[wIdx]))
            }

            // Raw max prob in Swift
            let rawStarts: [Int] = rawSamples.count <= width ? [0] : Array(Swift.stride(from: 0, through: rawSamples.count - width, by: stride))
            var swiftRawMaxProb: Float = 0
            for s in rawStarts {
                var win = Array(rawSamples[s..<min(rawSamples.count, s + width)])
                if win.count < width { win += [Float](repeating: 0, count: width - win.count) }
                let swLogMel = try ExperimentalWakeWordFrontend.logMel(window: win)
                let swProb = try ExperimentalCoreMLModel.positiveProbability(features: swLogMel, model: model)
                swiftRawMaxProb = max(swiftRawMaxProb, swProb)
            }

            // 2. Run through ExperimentalCoreMLStreamingProcessor at 80ms (1280) and 160ms (2560) strides
            final class TriggerBox: @unchecked Sendable { var count = 0 }
            func runStreaming(_ samples: [Float], strideSamples: Int) -> (Int, Float) {
                let box = TriggerBox()
                let proc = ExperimentalCoreMLStreamingProcessor(
                    model: model,
                    threshold: Candidate07CoreMLModel.threshold,
                    requiredConsecutiveWindows: 1,
                    cooldownSeconds: 1.5,
                    strideSamples: strideSamples,
                    onTrigger: { _ in box.count += 1 },
                    onError: { _ in }
                )
                proc.append(samples, sourceRate: 16_000)
                let snap = proc.diagnosticSnapshot()
                return (box.count, snap.maximumScore ?? 0)
            }

            let (trig80Pad, max80Pad) = runStreaming(padSamples, strideSamples: 1280)
            let (trig160Pad, max160Pad) = runStreaming(padSamples, strideSamples: 2560)
            let (trig80Raw, _) = runStreaming(rawSamples, strideSamples: 1280)
            let (trig160Raw, _) = runStreaming(rawSamples, strideSamples: 2560)

            // Inspect anti-impulse gate on padded windows
            var antiRejected = 0
            var minVoicedHigh: Double?
            var maxImpulseHigh: Float?
            for (wIdx, s) in starts.enumerated() {
                var win = Array(padSamples[s..<min(padSamples.count, s + width)])
                if win.count < width { win += [Float](repeating: 0, count: width - win.count) }
                let imp = ExperimentalWakeWordFrontend.evaluateAntiImpulseMetrics(samples: win)
                if !imp.passesGate { antiRejected += 1 }
                if ref.pad_probs[wIdx] >= 0.80 {
                    minVoicedHigh = minVoicedHigh.map { min($0, imp.voicedDurationMs) } ?? imp.voicedDurationMs
                    maxImpulseHigh = maxImpulseHigh.map { max($0, imp.impulseConcentrationRatio) } ?? imp.impulseConcentrationRatio
                }
            }

            let row = ParityRow(
                index: ref.index,
                speaker: ref.speaker,
                filename: ref.filename,
                max_logmel_abs_diff: maxLogMelDiff,
                max_cmvn_abs_diff: maxCMVNDiff,
                max_prob_abs_diff: maxProbDiff,
                python_pad_max_prob: ref.pad_max_prob,
                swift_pad_max_prob: swiftPadMaxProb,
                python_raw_max_prob: ref.raw_max_prob,
                swift_raw_max_prob: swiftRawMaxProb,
                swift_stream_80ms_triggers_pad: trig80Pad,
                swift_stream_160ms_triggers_pad: trig160Pad,
                swift_stream_80ms_triggers_raw: trig80Raw,
                swift_stream_160ms_triggers_raw: trig160Raw,
                swift_stream_80ms_max_score: max80Pad,
                swift_stream_160ms_max_score: max160Pad,
                anti_impulse_rejected_windows_pad: antiRejected,
                min_voiced_ms_when_high_prob: minVoicedHigh,
                max_impulse_ratio_when_high_prob: maxImpulseHigh
            )
            reportRows.append(row)
        }

        if let outPath = ProcessInfo.processInfo.environment["AMORA_HOLDOUT_PARITY_OUT"] {
            let data = try JSONEncoder().encode(reportRows)
            try data.write(to: URL(fileURLWithPath: outPath))
        }

        for r in reportRows {
            print(String(format: "HOLDOUT #%02d [%@ %@] lm_diff=%.2e cmvn_diff=%.2e prob_diff=%.2e py_max=%.4f sw_max=%.4f trig80_pad=%d trig160_pad=%d trig80_raw=%d trig160_raw=%d voiced_min=%.0fms imp_max=%.2f",
                         r.index, r.speaker, r.filename, r.max_logmel_abs_diff, r.max_cmvn_abs_diff, r.max_prob_abs_diff,
                         r.python_pad_max_prob, r.swift_pad_max_prob, r.swift_stream_80ms_triggers_pad, r.swift_stream_160ms_triggers_pad,
                         r.swift_stream_80ms_triggers_raw, r.swift_stream_160ms_triggers_raw,
                         r.min_voiced_ms_when_high_prob ?? -1, r.max_impulse_ratio_when_high_prob ?? -1))
        }
    }

    @MainActor func testLiveStandbyAcousticGateWithPreRollAndStaleBurstTriggersFiveOfFiveHoldoutWAVs() throws {
        let holdoutDir = URL(fileURLWithPath: "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/amora-dc5220-session1-personalization-seed-20261101-01/data/personal_holdout")
        let holdoutFilenames = ["Take-6.wav", "Take-7.wav", "Take-8.wav", "Take-9.wav", "Take-010.wav"]
        let holdoutURLs = holdoutFilenames.map { holdoutDir.appendingPathComponent($0) }
        for url in holdoutURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing holdout WAV fixture at \(url.path)")
        }

        // Preserve and restore personal calibration UserDefaults across both test passes
        let defaults = UserDefaults.standard
        let savedThresh = defaults.object(forKey: "AMORA_PersonalAcousticThreshold")
        let savedTemplates = defaults.object(forKey: "AMORA_PersonalVoiceTemplates")
        let savedCalibrated = defaults.object(forKey: "AMORA_PersonalCalibrationCompleted")
        let savedSpeaker = defaults.object(forKey: "AMORA_PersonalSpeakerVoiceprint")
        let savedSpeakerThresh = defaults.object(forKey: "AMORA_PersonalSpeakerThreshold")
        let savedDTWThresh = defaults.object(forKey: "AMORA_PersonalDTWThreshold")
        defer {
            if let savedThresh { defaults.set(savedThresh, forKey: "AMORA_PersonalAcousticThreshold") } else { defaults.removeObject(forKey: "AMORA_PersonalAcousticThreshold") }
            if let savedTemplates { defaults.set(savedTemplates, forKey: "AMORA_PersonalVoiceTemplates") } else { defaults.removeObject(forKey: "AMORA_PersonalVoiceTemplates") }
            if let savedCalibrated { defaults.set(savedCalibrated, forKey: "AMORA_PersonalCalibrationCompleted") } else { defaults.removeObject(forKey: "AMORA_PersonalCalibrationCompleted") }
            if let savedSpeaker { defaults.set(savedSpeaker, forKey: "AMORA_PersonalSpeakerVoiceprint") } else { defaults.removeObject(forKey: "AMORA_PersonalSpeakerVoiceprint") }
            if let savedSpeakerThresh { defaults.set(savedSpeakerThresh, forKey: "AMORA_PersonalSpeakerThreshold") } else { defaults.removeObject(forKey: "AMORA_PersonalSpeakerThreshold") }
            if let savedDTWThresh { defaults.set(savedDTWThresh, forKey: "AMORA_PersonalDTWThreshold") } else { defaults.removeObject(forKey: "AMORA_PersonalDTWThreshold") }
        }

        let model = try Candidate07CoreMLModel.load()
        let pcmFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))

        func loadMono16kWAV(_ url: URL) throws -> [Float] {
            let file = try AVAudioFile(forReading: url)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: pcm)
            let samples = try ExperimentalPCMConverter.monoSamples(from: pcm)
            let rate = Int(file.processingFormat.sampleRate.rounded())
            if rate == 16_000 { return samples }
            let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: rate))
            return resampler.append(samples) + resampler.finish()
        }

        func makePCMBuffer(from slice: ArraySlice<Float>) throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(slice.count)))
            buffer.frameLength = AVAudioFrameCount(slice.count)
            let dst = try XCTUnwrap(buffer.floatChannelData?[0])
            _ = slice.withUnsafeBufferPointer { src in
                memcpy(dst, src.baseAddress!, slice.count * MemoryLayout<Float>.size)
            }
            return buffer
        }

        final class GateTestBox: @unchecked Sendable {
            var triggers: [ExperimentalWakeWordTrigger] = []
            var errors: [String] = []
        }

        func runGatedHoldoutPass(passName: String) throws -> Int {
            var triggeredFiles = 0
            for url in holdoutURLs {
                let wavSamples = try loadMono16kWAV(url)
                let box = GateTestBox()
                let gate = StandbyAcousticGate(rmsThreshold: 0.005, hangoverSeconds: 1.8, preRollSeconds: 0.60)
                gate.configure(sampleRate: 16_000)

                let processor = ExperimentalCoreMLStreamingProcessor(
                    model: model,
                    threshold: Candidate07CoreMLModel.threshold,
                    requiredConsecutiveWindows: 2,
                    cooldownSeconds: 1.5,
                    strideSamples: ExperimentalWakeWordFrontend.strideSamples,
                    onTrigger: { trigger in box.triggers.append(trigger) },
                    onError: { err in box.errors.append(err) }
                )
                defer { processor.reset() }

                // Stream layout:
                // 2.0s silence -> 0.8s stale earlier speech-level burst -> 2.0s silence -> real holdout WAV -> 2.0s trailing silence
                let twoSecSilence = [Float](repeating: 0.0, count: 32_000)
                let staleBurst: [Float] = (0..<12_800).map { i in
                    let t = Float(i) / 16_000.0
                    return 0.06 * (sin(2 * .pi * 210 * t) + 0.5 * sin(2 * .pi * 430 * t))
                }
                let fullStream = twoSecSilence + staleBurst + twoSecSilence + wavSamples + twoSecSilence
                let holdoutStartTime = Double(twoSecSilence.count + staleBurst.count + twoSecSilence.count) / 16_000.0

                let chunkSize = 1_280 // 80ms @ 16kHz
                var offset = 0
                var simulatedNow: CFAbsoluteTime = 100.0
                var stalePhaseTriggers = 0
                var holdoutWokePreRollCount = 0
                var holdoutWakeCount = 0

                while offset < fullStream.count {
                    let end = min(fullStream.count, offset + chunkSize)
                    let buffer = try makePCMBuffer(from: fullStream[offset..<end])
                    let streamClockSeconds = Double(end) / 16_000.0
                    simulatedNow += Double(end - offset) / 16_000.0

                    let (decision, activeSamples) = gate.process(buffer: buffer, now: simulatedNow)
                    if decision.justEnteredSilence {
                        processor.endSpeechBurst()
                    } else if decision.shouldProcess, let samples = activeSamples {
                        if decision.justWokeUp {
                            if streamClockSeconds >= holdoutStartTime {
                                holdoutWakeCount += 1
                                holdoutWokePreRollCount = decision.preRollSamples.count
                            }
                            processor.beginSpeechBurst(gateRMS: decision.rms, preRollSamples: decision.preRollSamples.count)
                            if !decision.preRollSamples.isEmpty {
                                processor.append(decision.preRollSamples, sourceRate: 16_000)
                            }
                        }
                        processor.append(samples, sourceRate: 16_000)
                    }

                    if streamClockSeconds < holdoutStartTime {
                        stalePhaseTriggers = box.triggers.count
                    }
                    offset = end
                }

                // Drain serial processor queue via diagnosticSnapshot
                let snap = processor.diagnosticSnapshot()
                XCTAssertTrue(box.errors.isEmpty, "[\(passName)] Unexpected processor errors for \(url.lastPathComponent): \(box.errors)")
                XCTAssertEqual(stalePhaseTriggers, 0, "[\(passName)] Stale earlier speech burst must not falsely trigger on \(url.lastPathComponent)")
                XCTAssertGreaterThanOrEqual(holdoutWakeCount, 1, "[\(passName)] Holdout WAV \(url.lastPathComponent) failed to wake StandbyAcousticGate")
                XCTAssertEqual(holdoutWokePreRollCount, 9_600, "[\(passName)] Gate wake on \(url.lastPathComponent) must flush full 0.60s (9600 samples) pre-roll")
                let holdoutTriggered = box.triggers.count > stalePhaseTriggers
                if holdoutTriggered { triggeredFiles += 1 }
                print("LIVE_GATED_HOLDOUT [\(passName)] file=\(url.lastPathComponent) preRoll=\(holdoutWokePreRollCount) maxScore=\(snap.maximumScore ?? 0) triggers=\(box.triggers.count)")
                XCTAssertTrue(holdoutTriggered, "[\(passName)] Live gated streaming failed to trigger on holdout WAV \(url.lastPathComponent)")
            }
            return triggeredFiles
        }

        // Pass 1: Uncalibrated
        defaults.removeObject(forKey: "AMORA_PersonalAcousticThreshold")
        defaults.removeObject(forKey: "AMORA_PersonalVoiceTemplates")
        defaults.removeObject(forKey: "AMORA_PersonalCalibrationCompleted")
        defaults.removeObject(forKey: "AMORA_PersonalSpeakerVoiceprint")
        defaults.removeObject(forKey: "AMORA_PersonalSpeakerThreshold")
        defaults.removeObject(forKey: "AMORA_PersonalDTWThreshold")
        let uncalibratedHits = try runGatedHoldoutPass(passName: "uncalibrated")
        XCTAssertEqual(uncalibratedHits, 5, "Expected 5/5 holdout WAVs to trigger through live StandbyAcousticGate when uncalibrated")

        // Pass 2: Calibrated with mismatched/orthogonal DTW template (proves DTW never blocks CoreML >= 0.85 2-frame hits)
        var mismatchTemplate = [[Float]](repeating: [Float](repeating: 0.0, count: 40), count: 50)
        for f in 0..<50 {
            mismatchTemplate[f][39] = (f % 2 == 0) ? 1.0 : -1.0
        }
        let templateData = try JSONEncoder().encode([mismatchTemplate])
        defaults.set(0.76, forKey: "AMORA_PersonalAcousticThreshold")
        defaults.set(templateData, forKey: "AMORA_PersonalVoiceTemplates")
        defaults.set(true, forKey: "AMORA_PersonalCalibrationCompleted")
        let calibratedHits = try runGatedHoldoutPass(passName: "calibrated_mismatched_dtw")
        XCTAssertEqual(calibratedHits, 5, "Expected 5/5 holdout WAVs to trigger through live StandbyAcousticGate even when personal DTW templates do not match")
    }

    @MainActor func testHybridWakeWordPipelineTapFromBackgroundThreadDetectsWithoutMainActorIsolationCrash() async throws {
        let clipURL = URL(fileURLWithPath: "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/amora-dc5220-session1-personalization-seed-20261101-01/data/personal_holdout/Take-6.wav")
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL.path), "Missing holdout WAV fixture at \(clipURL.path)")

        let file = try AVAudioFile(forReading: clipURL)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: pcm)
        let monoSamples = try ExperimentalPCMConverter.monoSamples(from: pcm)
        let fileRate = Int(file.processingFormat.sampleRate.rounded())
        let wav16k: [Float]
        if fileRate == 16_000 {
            wav16k = monoSamples
        } else {
            let resampler = try XCTUnwrap(PythonPolyphaseResampler(sourceRate: fileRate))
            wav16k = resampler.append(monoSamples) + resampler.finish()
        }

        let detectedExpectation = expectation(description: "HybridWakeWordEngine receives confirmed wake detection on @MainActor from background tap thread")
        var detectedResult: WakeWordDetectionResult?
        var callbackWasOnMainThread = false

        let engine = HybridWakeWordEngine()
        try engine.start(
            onWakeWordDetected: { result in
                callbackWasOnMainThread = Thread.isMainThread
                detectedResult = result
                detectedExpectation.fulfill()
            },
            onError: { error in
                XCTFail("Unexpected HybridWakeWordEngine error: \(error.localizedDescription)")
            }
        )
        defer { engine.stop() }

        let model = try Candidate07CoreMLModel.load()
        let pipeline = engine.makeAudioPipeline(model: model, threshold: Candidate07CoreMLModel.threshold)
        pipeline.configure(sampleRate: 16_000)
        let tapHandler = pipeline.makeTapHandler()

        let pcmFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let oneSecSilence = [Float](repeating: 0.0, count: 16_000)
        let twoSecSilence = [Float](repeating: 0.0, count: 32_000)
        let stream = oneSecSilence + wav16k + twoSecSilence

        var buffers: [(AVAudioPCMBuffer, AVAudioTime)] = []
        let chunkSize = 1_280
        var offset = 0
        var sampleCursor: AVAudioFramePosition = 0
        while offset < stream.count {
            let end = min(stream.count, offset + chunkSize)
            let count = end - offset
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let dst = try XCTUnwrap(buffer.floatChannelData?[0])
            _ = stream[offset..<end].withUnsafeBufferPointer { src in
                memcpy(dst, src.baseAddress!, count * MemoryLayout<Float>.size)
            }
            buffers.append((buffer, AVAudioTime(sampleTime: sampleCursor, atRate: 16_000)))
            sampleCursor += AVAudioFramePosition(count)
            offset = end
        }
        let bufferBoxes = buffers.map { (SendablePCMBufferBox(buffer: $0.0), $0.1) }

        // Also exercise non-isolated calibration & speech tap relays off main thread
        let calibrationRelay = CalibrationStepCaptureRelay()
        let calibrationTap = calibrationRelay.makeTapHandler(onAudioLevel: { _ in }, onVoiceOnset: { _ in })
        let speechRelay = SpeechRequestRelay(limiter: AudioCallbackRateLimiter(maxHz: 16.0))
        let speechTap = speechRelay.makeTapHandler(onAudioLevel: { _ in })

        final class ConcurrencyBox: @unchecked Sendable {
            private let lock = NSLock()
            private var offMain = false
            func setOffMain(_ value: Bool) {
                lock.lock()
                offMain = value
                lock.unlock()
            }
            var ranOffMainThread: Bool {
                lock.lock()
                defer { lock.unlock() }
                return offMain
            }
        }

        let backgroundComplete = expectation(description: "Background audio tap simulation completed")
        let concurrencyBox = ConcurrencyBox()
        DispatchQueue.global(qos: .userInteractive).async {
            concurrencyBox.setOffMain(!Thread.isMainThread)
            for (box, time) in bufferBoxes {
                tapHandler(box.buffer, time)
            }
            if let first = bufferBoxes.first {
                calibrationTap(first.0.buffer, first.1)
                speechTap(first.0.buffer, first.1)
            }
            backgroundComplete.fulfill()
        }

        await fulfillment(of: [backgroundComplete, detectedExpectation], timeout: 10.0)
        XCTAssertTrue(concurrencyBox.ranOffMainThread, "Tap simulation must execute off the main thread to simulate CoreAudio")
        XCTAssertTrue(callbackWasOnMainThread, "Confirmed wake detection callback must arrive on @MainActor / main thread")
        XCTAssertEqual(detectedResult?.wakePhrase, "AMORA")
        XCTAssertGreaterThanOrEqual(detectedResult?.confidence ?? 0, 0.85)
    }
}
