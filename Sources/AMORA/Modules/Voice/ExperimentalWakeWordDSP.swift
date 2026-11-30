import Accelerate
import AVFoundation
import Foundation

enum ExperimentalWakeWordRuntimeError: LocalizedError {
    case unsupportedRate(Int)
    case invalidWindowLength(expected: Int, actual: Int)
    case invalidFeatureShape
    case unsupportedPCMFormat
    case sampleRateChanged(expected: Int, actual: Int)
    case invalidModelScore

    var errorDescription: String? {
        switch self {
        case .unsupportedRate(let rate): return "Unsupported input sample rate: \(rate) Hz."
        case .invalidWindowLength(let expected, let actual): return "Expected \(expected) samples, received \(actual)."
        case .invalidFeatureShape: return "The experimental wake-word feature tensor has an invalid shape."
        case .unsupportedPCMFormat: return "The microphone PCM format is not supported by the experimental wake-word path."
        case .sampleRateChanged(let expected, let actual): return "Microphone sample rate changed from \(expected) to \(actual) Hz."
        case .invalidModelScore: return "Core ML produced a non-finite score or logit."
        }
    }
}

/// Streaming rational resampler matching scipy.signal.resample_poly's default
/// Kaiser-windowed FIR, including its zero-phase alignment and output length.
final class PythonPolyphaseResampler {
    let sourceRate: Int
    let targetRate: Int
    private let up: Int
    private let down: Int
    private let halfLength: Int
    private let prePadding: Int
    private let preRemove: Int
    private let filter: [Float]
    private var sourceSamples: [Float] = []
    private var baseSourceIndex = 0
    private var totalSourceSamples = 0
    private var nextOutputIndex = 0

    init?(sourceRate: Int, targetRate: Int = 16_000) {
        guard sourceRate > 0, targetRate > 0 else { return nil }
        self.sourceRate = sourceRate
        self.targetRate = targetRate
        if sourceRate == targetRate {
            up = 1; down = 1; halfLength = 0; prePadding = 0; preRemove = 0; filter = [1]
            return
        }
        let divisor = Self.gcd(sourceRate, targetRate)
        let computedUp = targetRate / divisor
        let computedDown = sourceRate / divisor
        let computedHalfLength = 10 * max(computedUp, computedDown)
        let computedPrePadding = computedDown - (computedHalfLength % computedDown)
        let computedPreRemove = (computedHalfLength + computedPrePadding) / computedDown
        up = computedUp
        down = computedDown
        halfLength = computedHalfLength
        prePadding = computedPrePadding
        preRemove = computedPreRemove
        let maxRate = max(computedUp, computedDown)
        let taps = 2 * computedHalfLength + 1
        let cutoff = 1.0 / Double(maxRate)
        let beta = 5.0
        let denominator = PythonPolyphaseResampler.besselI0(beta)
        var coefficients = (0..<taps).map { index -> Double in
            let centered = Double(index - computedHalfLength)
            let sinc: Double
            if centered == 0 {
                sinc = cutoff
            } else {
                let x = Double.pi * cutoff * centered
                sinc = cutoff * sin(x) / x
            }
            let ratio = centered / Double(computedHalfLength)
            let window = PythonPolyphaseResampler.besselI0(beta * sqrt(max(0, 1 - ratio * ratio))) / denominator
            return sinc * window
        }
        let coefficientSum = coefficients.reduce(0, +)
        coefficients = coefficients.map { ($0 / coefficientSum) * Double(computedUp) }
        filter = coefficients.map(Float.init)
    }

    func append(_ samples: [Float]) -> [Float] {
        guard sourceRate != targetRate else { return samples }
        sourceSamples.append(contentsOf: samples)
        totalSourceSamples += samples.count
        return produce(final: false)
    }

    func finish() -> [Float] {
        guard sourceRate != targetRate else { return [] }
        return produce(final: true)
    }

    private func produce(final: Bool) -> [Float] {
        let outputLimit = final ? (totalSourceSamples * up + down - 1) / down : Int.max
        var output: [Float] = []
        let paddedFilterCount = filter.count + prePadding
        while nextOutputIndex < outputLimit {
            let rawOutputIndex = nextOutputIndex + preRemove
            let rawTime = rawOutputIndex * down
            let latestInput = rawTime / up
            if !final && latestInput >= totalSourceSamples { break }

            let lowerNumerator = rawTime - (paddedFilterCount - 1)
            let firstInput = max(0, Self.ceilDivide(lowerNumerator, up))
            let lastInput = min(totalSourceSamples - 1, latestInput)
            var sum: Float = 0
            if firstInput <= lastInput {
                for inputIndex in firstInput...lastInput {
                    let tapIndex = rawTime - inputIndex * up - prePadding
                    if tapIndex >= 0 && tapIndex < filter.count {
                        let retainedIndex = inputIndex - baseSourceIndex
                        if retainedIndex >= 0 && retainedIndex < sourceSamples.count {
                            sum += sourceSamples[retainedIndex] * filter[tapIndex]
                        }
                    }
                }
            }
            output.append(sum)
            nextOutputIndex += 1
            discardConsumedInput()
        }
        return output
    }

    private func discardConsumedInput() {
        let nextRawTime = (nextOutputIndex + preRemove) * down
        let earliestNeeded = max(0, Self.ceilDivide(nextRawTime - (filter.count + prePadding - 1), up))
        let discardCount = min(sourceSamples.count, max(0, earliestNeeded - baseSourceIndex))
        if discardCount > 0 {
            sourceSamples.removeFirst(discardCount)
            baseSourceIndex += discardCount
        }
    }

    private static func ceilDivide(_ numerator: Int, _ denominator: Int) -> Int {
        if numerator >= 0 { return (numerator + denominator - 1) / denominator }
        return numerator / denominator
    }

    private static func gcd(_ lhs: Int, _ rhs: Int) -> Int {
        var a = lhs; var b = rhs
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }

    private static func besselI0(_ value: Double) -> Double {
        let quarterSquare = value * value / 4
        var term = 1.0
        var sum = 1.0
        for index in 1...40 {
            term *= quarterSquare / Double(index * index)
            sum += term
            if term < sum * 1e-16 { break }
        }
        return sum
    }
}

enum ExperimentalWakeWordFrontend {
    static let sampleRate = 16_000
    static let windowSamples = 20_480
    static let windowSeconds = 1.28
    static let strideSamples = 1_280
    static let fftSize = 512
    static let frameSamples = 400
    static let frameHop = 160
    static let melBins = 40
    static let frameCount = 126
    private static let hannWindow: [Float] = (0..<frameSamples).map { index in
        Float(0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(frameSamples - 1)))
    }
    private final class SendableFFTSetup: @unchecked Sendable {
        let raw: FFTSetup
        init?() {
            guard let setup = vDSP_create_fftsetup(vDSP_Length(log2(Float(fftSize))), FFTRadix(kFFTRadix2)) else {
                return nil
            }
            self.raw = setup
        }
        deinit { vDSP_destroy_fftsetup(raw) }
    }
    private static let cachedFFTSetup = SendableFFTSetup()

    /// Zero-allocation time-domain RMS using Accelerate vDSP_rmsqv.
    static func fastRMS(_ pointer: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(pointer, 1, &rms, vDSP_Length(count))
        return rms
    }

    private static let melBankTranspose: [Float] = {
        let bank = makeMelBank()
        var transpose = [Float](repeating: 0, count: (fftSize / 2 + 1) * melBins)
        for mel in 0..<melBins {
            for frequencyBin in 0..<(fftSize / 2 + 1) {
                transpose[frequencyBin * melBins + mel] = bank[mel][frequencyBin]
            }
        }
        return transpose
    }()

    static func monoMean(_ channels: [[Float]]) -> [Float] {
        guard !channels.isEmpty else { return [] }
        let count = channels.map(\.count).min() ?? 0
        guard count > 0 else { return [] }
        var mono = [Float](repeating: 0, count: count)
        for channel in channels {
            for index in 0..<count { mono[index] += channel[index] }
        }
        let scale = 1.0 / Float(channels.count)
        for index in mono.indices { mono[index] *= scale }
        return mono
    }

    static func normalizeWaveformIfNeeded(_ samples: [Float]) -> [Float] {
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 1 else { return samples }
        return samples.map { $0 / peak }
    }

    static func logMel(window: [Float]) throws -> [Float] {
        guard window.count == windowSamples else {
            throw ExperimentalWakeWordRuntimeError.invalidWindowLength(expected: windowSamples, actual: window.count)
        }
        let windowFunction = hannWindow
        guard let setup = cachedFFTSetup?.raw else {
            throw ExperimentalWakeWordRuntimeError.invalidFeatureShape
        }

        var output = [Float](repeating: 0, count: frameCount * melBins)
        var spectra = [Float](repeating: 0, count: frameCount * (fftSize / 2 + 1))
        var melEnergies = [Float](repeating: 0, count: frameCount * melBins)
        var frame = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imaginary = [Float](repeating: 0, count: fftSize / 2)
        var power = [Float](repeating: 0, count: fftSize / 2 + 1)

        for frameIndex in 0..<frameCount {
            let start = frameIndex * frameHop
            for index in 0..<frameSamples { frame[index] = window[start + index] * windowFunction[index] }
            for index in frameSamples..<fftSize { frame[index] = 0 }
            for index in 0..<(fftSize / 2) {
                real[index] = frame[index * 2]
                imaginary[index] = frame[index * 2 + 1]
            }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Float(fftSize))), FFTDirection(FFT_FORWARD))
                }
            }
            // vDSP's real FFT is unscaled and stores the DC/Nyquist bins in
            // real[0]/imaginary[0]. scipy's rFFT used by the Python frontend
            // has half this amplitude for this packed representation.
            let dc = real[0] * 0.5
            let nyquist = imaginary[0] * 0.5
            power[0] = dc * dc
            power[fftSize / 2] = nyquist * nyquist
            if fftSize / 2 > 1 {
                for bin in 1..<(fftSize / 2) {
                    let re = real[bin] * 0.5
                    let im = imaginary[bin] * 0.5
                    power[bin] = re * re + im * im
                }
            }
            let row = frameIndex * power.count
            spectra.replaceSubrange(row..<(row + power.count), with: power)
        }
        // Use Accelerate's optimized matrix multiply for all frame-to-mel dot
        // products rather than doing 1.3M scalar multiplies on the audio path.
        vDSP_mmul(spectra, 1, melBankTranspose, 1, &melEnergies,
                  1, vDSP_Length(frameCount), vDSP_Length(melBins), vDSP_Length(fftSize / 2 + 1))
        for index in output.indices {
            output[index] = log(max(melEnergies[index], 1e-10))
        }
        return output
    }

    private static func makeMelBank() -> [[Float]] {
        func hzToMel(_ hz: Double) -> Double { 2595 * log10(1 + hz / 700) }
        let minMel = hzToMel(60)
        let maxMel = hzToMel(7_600)
        let melPoints = (0..<(melBins + 2)).map { minMel + Double($0) * (maxMel - minMel) / Double(melBins + 1) }
        let hzPoints = melPoints.map { 700 * (pow(10, $0 / 2595) - 1) }
        let bins = hzPoints.map { Int(floor(Double(fftSize + 1) * $0 / Double(sampleRate))) }
        var bank = [[Float]](repeating: [Float](repeating: 0, count: fftSize / 2 + 1), count: melBins)
        for index in 0..<melBins {
            let left = bins[index]
            var center = bins[index + 1]
            var right = bins[index + 2]
            if center <= left { center = left + 1 }
            if right <= center { right = center + 1 }
            if left < min(center, bank[index].count) {
                for point in max(0, left)..<min(center, bank[index].count) {
                    bank[index][point] = Float(point - left) / Float(center - left)
                }
            }
            if center < min(right, bank[index].count) {
                for point in max(0, center)..<min(right, bank[index].count) {
                    bank[index][point] = Float(right - point) / Float(right - center)
                }
            }
        }
        return bank
    }

    /// Computes peak sub-window RMS and noise floor RMS using 320ms sub-windows.
    public static func computeSubwindowRMSMetrics(
        samples: [Float],
        sampleRate: Int = 16000,
        subwindowDuration: Double = 0.320,
        hopDuration: Double = 0.080
    ) -> (peakSubwindowRMS: Float, noiseFloorRMS: Float) {
        let subwindowSamples = max(1, Int(subwindowDuration * Double(sampleRate)))
        let hopSamples = max(1, Int(hopDuration * Double(sampleRate)))
        guard samples.count >= subwindowSamples else {
            var sumSq: Float = 0
            for s in samples { sumSq += s * s }
            let r = sqrt(sumSq / Float(max(1, samples.count)))
            return (r, r)
        }

        var peakRMS: Float = 0.0
        var minRMS: Float = Float.infinity
        var offset = 0
        while offset + subwindowSamples <= samples.count {
            var sumSq: Float = 0
            for i in 0..<subwindowSamples {
                let s = samples[offset + i]
                sumSq += s * s
            }
            let subRMS = sqrt(sumSq / Float(subwindowSamples))
            if subRMS > peakRMS { peakRMS = subRMS }
            if subRMS < minRMS { minRMS = subRMS }
            offset += hopSamples
        }
        if minRMS == Float.infinity { minRMS = peakRMS }
        return (peakRMS, minRMS)
    }

    /// Adaptive SNR / Sub-Window Peak VAD Gate:
    /// Passes whenever peakSubwindowRMS >= 0.006 AND (peakSubwindowRMS / max(noiseFloorRMS, 0.0005) >= 2.2 OR peakSubwindowRMS >= 0.015).
    /// Blocks steady fan/room noise (ratio ~1.0-1.4) while letting soft and normal speech pass.
    public static func passesAdaptiveVADGate(peakSubwindowRMS: Float, noiseFloorRMS: Float) -> Bool {
        guard peakSubwindowRMS >= 0.006 else { return false }
        let snr = peakSubwindowRMS / max(noiseFloorRMS, 0.0005)
        return snr >= 2.2 || peakSubwindowRMS >= 0.015
    }

    // MARK: - Anti-Impulse / Loud-Transient Rejector

    /// Evaluates anti-impulse metrics on an audio buffer.
    /// Rejects sudden loud transients (claps, table knocks, desk bumps, sharp coughs)
    /// where voicedDurationMs < 280ms, extreme single-burst energy dominates (>= 0.90),
    /// or high-frequency transient energy dominates (zcr > 0.35 && impulseConcentrationRatio >= 0.55).
    /// Sustained 3-syllable speech like "A-MO-RA" naturally concentrates 0.58-0.87 of squared
    /// energy in its stressed middle vowel over >= 280ms and low ZCR, so it passes cleanly.
    public static func evaluateAntiImpulseMetrics(
        samples: [Float],
        sampleRate: Int = 16000,
        noiseFloorRMS: Float? = nil
    ) -> AntiImpulseMetrics {
        guard samples.count >= 1280 else {
            return AntiImpulseMetrics(
                voicedDurationMs: 0,
                impulseConcentrationRatio: 1.0,
                passesGate: false,
                rejectionReason: "insufficient_samples"
            )
        }

        let subwindowSamples = Int(0.080 * Double(sampleRate)) // 1280 samples = 80ms
        let hopSamples = Int(0.040 * Double(sampleRate))        // 640 samples = 40ms

        var subwindowRMSs: [Float] = []
        var subwindowEnergies: [Float] = []
        var offset = 0
        while offset + subwindowSamples <= samples.count {
            var sumSq: Float = 0.0
            for i in 0..<subwindowSamples {
                let s = samples[offset + i]
                sumSq += s * s
            }
            subwindowEnergies.append(sumSq)
            subwindowRMSs.append(sqrt(sumSq / Float(subwindowSamples)))
            offset += hopSamples
        }

        guard !subwindowRMSs.isEmpty else {
            return AntiImpulseMetrics(
                voicedDurationMs: 0,
                impulseConcentrationRatio: 1.0,
                passesGate: false,
                rejectionReason: "no_subwindows"
            )
        }

        let floorRMS = noiseFloorRMS ?? max(0.0005, subwindowRMSs.min() ?? 0.0005)
        let voiceThreshold = max(0.007, floorRMS * 2.2)

        var voicedCount = 0
        var firstVoiced: Int?
        var lastVoiced: Int?
        for (idx, rms) in subwindowRMSs.enumerated() {
            if rms >= voiceThreshold {
                voicedCount += 1
                if firstVoiced == nil { firstVoiced = idx }
                lastVoiced = idx
            }
        }

        guard let first = firstVoiced, let last = lastVoiced, voicedCount > 0 else {
            return AntiImpulseMetrics(
                voicedDurationMs: 0,
                impulseConcentrationRatio: 0.0,
                passesGate: false,
                rejectionReason: "no_voiced_frames"
            )
        }

        // Voiced duration in milliseconds
        let voicedSpanMs = Double(last - first + 1) * 40.0
        let voicedDurationMs = min(voicedSpanMs, Double(voicedCount) * 40.0 * 1.35)

        // b) Calculate impulseConcentrationRatio across 160ms windows (2560 samples):
        let win160Samples = Int(0.160 * Double(sampleRate)) // 2560 samples
        var max160Energy: Float = 0.0
        var offset160 = 0
        while offset160 + win160Samples <= samples.count {
            var energy160: Float = 0.0
            for i in 0..<win160Samples {
                let s = samples[offset160 + i]
                energy160 += s * s
            }
            if energy160 > max160Energy {
                max160Energy = energy160
            }
            offset160 += hopSamples
        }

        let activeStartSample = max(0, first * hopSamples)
        let activeEndSample = min(samples.count, (last + 1) * hopSamples + subwindowSamples)
        var totalActiveEnergy: Float = 0.0
        if activeEndSample > activeStartSample {
            for i in activeStartSample..<activeEndSample {
                let s = samples[i]
                totalActiveEnergy += s * s
            }
        }
        totalActiveEnergy = max(totalActiveEnergy, max160Energy)

        let impulseConcentrationRatio: Float
        if totalActiveEnergy > 1e-6 {
            impulseConcentrationRatio = min(1.0, max160Energy / totalActiveEnergy)
        } else {
            impulseConcentrationRatio = 0.0
        }

        // c) High-frequency / zero-crossing check on loudest 160ms segment
        var max160Start = 0
        var highestEnergy: Float = 0.0
        var off = 0
        while off + win160Samples <= samples.count {
            var e: Float = 0.0
            for i in 0..<win160Samples {
                let s = samples[off + i]
                e += s * s
            }
            if e > highestEnergy {
                highestEnergy = e
                max160Start = off
            }
            off += hopSamples
        }

        var zeroCrossings = 0
        let checkEnd = min(samples.count - 1, max160Start + win160Samples - 1)
        if checkEnd > max160Start {
            for i in max160Start..<checkEnd {
                if (samples[i] >= 0 && samples[i + 1] < 0) || (samples[i] < 0 && samples[i + 1] >= 0) {
                    zeroCrossings += 1
                }
            }
        }
        let zcr = Float(zeroCrossings) / Float(max(1, checkEnd - max160Start))

        if voicedDurationMs < 280.0 {
            return AntiImpulseMetrics(
                voicedDurationMs: voicedDurationMs,
                impulseConcentrationRatio: impulseConcentrationRatio,
                passesGate: false,
                rejectionReason: "voiced_duration_too_short (\(Int(voicedDurationMs))ms < 280ms)"
            )
        }
        if voicedDurationMs > 1250.0 {
            return AntiImpulseMetrics(
                voicedDurationMs: voicedDurationMs,
                impulseConcentrationRatio: impulseConcentrationRatio,
                passesGate: false,
                rejectionReason: "voiced_duration_too_long (\(Int(voicedDurationMs))ms > 1250ms)"
            )
        }
        if impulseConcentrationRatio >= 0.90 {
            return AntiImpulseMetrics(
                voicedDurationMs: voicedDurationMs,
                impulseConcentrationRatio: impulseConcentrationRatio,
                passesGate: false,
                rejectionReason: "impulse_concentration_too_high (\(String(format: "%.2f", impulseConcentrationRatio)) >= 0.90)"
            )
        }
        if zcr > 0.35 && impulseConcentrationRatio >= 0.55 {
            return AntiImpulseMetrics(
                voicedDurationMs: voicedDurationMs,
                impulseConcentrationRatio: impulseConcentrationRatio,
                passesGate: false,
                rejectionReason: "high_frequency_transient_zcr (\(String(format: "%.2f", zcr)) > 0.35, impulse=\(String(format: "%.2f", impulseConcentrationRatio)))"
            )
        }

        return AntiImpulseMetrics(
            voicedDurationMs: voicedDurationMs,
            impulseConcentrationRatio: impulseConcentrationRatio,
            passesGate: true,
            rejectionReason: nil
        )
    }

    // MARK: - 2D Log-Mel Extraction, DTW Template Matching & 13-MFCC Speaker Voiceprint

    /// Crops the active speech segment from raw 16 kHz samples (preserving a brief 80 ms pad on each side).
    public static func extractActiveSpeechSamples(
        samples: [Float],
        sampleRate: Int = 16000
    ) -> [Float] {
        guard samples.count >= 400 else { return samples }

        let subSamples = Int(0.080 * Double(sampleRate))
        let hop = Int(0.040 * Double(sampleRate))
        var minRMS = Float.infinity
        var offset = 0
        var subRMSs: [(offset: Int, rms: Float)] = []
        while offset + subSamples <= samples.count {
            var sumSq: Float = 0
            for i in 0..<subSamples {
                let s = samples[offset + i]
                sumSq += s * s
            }
            let r = sqrt(sumSq / Float(subSamples))
            subRMSs.append((offset, r))
            if r < minRMS { minRMS = r }
            offset += hop
        }

        let floor = max(0.0005, minRMS == Float.infinity ? 0.001 : minRMS)
        let thresh = max(0.0055, floor * 2.0)

        var firstOffset: Int?
        var lastOffset: Int?
        for item in subRMSs {
            if item.rms >= thresh {
                if firstOffset == nil { firstOffset = item.offset }
                lastOffset = item.offset
            }
        }

        if let first = firstOffset, let last = lastOffset, last >= first {
            let start = max(0, first - Int(0.080 * Double(sampleRate)))
            let end = min(samples.count, last + subSamples + Int(0.080 * Double(sampleRate)))
            if end - start >= 400 {
                return Array(samples[start..<end])
            }
        }
        return samples
    }

    /// Extracts active speech segment from raw samples, computes 40-bin log-mel filterbank frames,
    /// applies per-utterance CMVN normalization, and L2-normalizes each frame.
    public static func extractActiveSpeechFrames(
        samples: [Float],
        sampleRate: Int = 16000
    ) -> [[Float]] {
        guard samples.count >= 400 else { return [] }
        let cropped = extractActiveSpeechSamples(samples: samples, sampleRate: sampleRate)
        return computeLogMelFramesWithCMVN(samples: cropped)
    }

    private static let mfccBandCount = 13
    /// DCT-II basis for MFCC coefficients k = 1...13 over 40 mel bins (row-major [k * 40 + m]).
    private static let mfccDCTBasis: [Float] = {
        let mCount = melBins
        let scale = sqrt(2.0 / Float(mCount))
        var basis = [Float](repeating: 0, count: mfccBandCount * mCount)
        for k in 0..<mfccBandCount {
            let coeffIndex = Float(k + 1) // skip c0 energy term for gain invariance
            for m in 0..<mCount {
                basis[k * mCount + m] = scale * cos(Float.pi * coeffIndex * (Float(m) + 0.5) / Float(mCount))
            }
        }
        return basis
    }()

    /// Extracts a Personal Speaker Voiceprint from an utterance:
    /// L2-normalized mean vector of 13-band MFCCs (DCT-II of 40-bin log-mel over voiced frames)
    /// plus fundamental pitch (F0) and spectral centroid mean/std signatures.
    public static func computeSpeakerVoiceprint(
        samples: [Float],
        sampleRate: Int = 16000
    ) -> SpeakerVoiceprint? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }
        let mono16k: [Float]
        if sampleRate != self.sampleRate, let resampler = PythonPolyphaseResampler(sourceRate: sampleRate) {
            mono16k = resampler.append(samples) + resampler.finish()
        } else {
            mono16k = samples
        }

        let cropped = extractActiveSpeechSamples(samples: mono16k, sampleRate: self.sampleRate)
        let n = cropped.count
        guard n >= frameSamples else { return nil }
        let numFrames = (n - frameSamples) / frameHop + 1
        guard numFrames > 0, let setup = cachedFFTSetup?.raw else { return nil }

        let windowFunction = hannWindow
        let binCount = fftSize / 2 + 1
        var spectra = [Float](repeating: 0, count: numFrames * binCount)
        var melEnergies = [Float](repeating: 0, count: numFrames * melBins)
        var frameRMS = [Float](repeating: 0, count: numFrames)
        var frameCentroids = [Float](repeating: 0, count: numFrames)

        var frame = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imaginary = [Float](repeating: 0, count: fftSize / 2)
        var power = [Float](repeating: 0, count: binCount)

        var peakFrameRMS: Float = 0
        for frameIndex in 0..<numFrames {
            let start = frameIndex * frameHop
            var sqSum: Float = 0
            for index in 0..<frameSamples {
                let s = cropped[start + index]
                sqSum += s * s
                frame[index] = s * windowFunction[index]
            }
            let r = sqrt(sqSum / Float(frameSamples))
            frameRMS[frameIndex] = r
            if r > peakFrameRMS { peakFrameRMS = r }

            for index in frameSamples..<fftSize { frame[index] = 0 }
            for index in 0..<(fftSize / 2) {
                real[index] = frame[index * 2]
                imaginary[index] = frame[index * 2 + 1]
            }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Float(fftSize))), FFTDirection(FFT_FORWARD))
                }
            }
            let dc = real[0] * 0.5
            let nyquist = imaginary[0] * 0.5
            power[0] = dc * dc
            power[fftSize / 2] = nyquist * nyquist
            var weightedFreq: Float = 0
            var totalPower: Float = power[fftSize / 2]
            if fftSize / 2 > 1 {
                for bin in 1..<(fftSize / 2) {
                    let re = real[bin] * 0.5
                    let im = imaginary[bin] * 0.5
                    let p = re * re + im * im
                    power[bin] = p
                    let freq = Float(bin) * Float(self.sampleRate) / Float(fftSize)
                    weightedFreq += freq * p
                    totalPower += p
                }
            }
            weightedFreq += Float(self.sampleRate / 2) * power[fftSize / 2]
            frameCentroids[frameIndex] = totalPower > 1e-12 ? (weightedFreq / totalPower) : 0

            let row = frameIndex * binCount
            spectra.replaceSubrange(row..<(row + binCount), with: power)
        }

        vDSP_mmul(spectra, 1, melBankTranspose, 1, &melEnergies,
                  1, vDSP_Length(numFrames), vDSP_Length(melBins), vDSP_Length(binCount))

        let voicedFloor = max(0.004, peakFrameRMS * 0.15)
        var meanMFCC = [Float](repeating: 0, count: mfccBandCount)
        var voicedCount = 0
        var centroids: [Float] = []
        var pitches: [Float] = []

        let minLag = max(20, self.sampleRate / 400) // 400 Hz
        let maxLag = min(frameSamples - 20, self.sampleRate / 70) // 70 Hz

        for f in 0..<numFrames {
            guard frameRMS[f] >= voicedFloor else { continue }
            voicedCount += 1
            centroids.append(frameCentroids[f])

            // 13-band MFCC via DCT-II of 40 log-mel bins
            let melBase = f * melBins
            for k in 0..<mfccBandCount {
                let basisBase = k * melBins
                var sum: Float = 0
                for m in 0..<melBins {
                    let logVal = log(max(melEnergies[melBase + m], 1e-10))
                    sum += logVal * mfccDCTBasis[basisBase + m]
                }
                meanMFCC[k] += sum
            }

            // Sample F0 on every 2nd voiced frame for low CPU overhead
            if voicedCount % 2 == 1, maxLag > minLag {
                let start = f * frameHop
                var bestLag = 0
                var bestNormCorr: Float = 0.38
                for lag in minLag...maxLag {
                    let compareCount = frameSamples - lag
                    guard compareCount >= 64 else { continue }
                    var dot: Float = 0
                    var e1: Float = 0
                    var e2: Float = 0
                    cropped.withUnsafeBufferPointer { buf in
                        guard let base = buf.baseAddress else { return }
                        let p1 = base.advanced(by: start)
                        let p2 = base.advanced(by: start + lag)
                        vDSP_dotpr(p1, 1, p2, 1, &dot, vDSP_Length(compareCount))
                        vDSP_dotpr(p1, 1, p1, 1, &e1, vDSP_Length(compareCount))
                        vDSP_dotpr(p2, 1, p2, 1, &e2, vDSP_Length(compareCount))
                    }
                    let denom = sqrt(e1 * e2)
                    if denom > 1e-6 {
                        let corr = dot / denom
                        if corr > bestNormCorr {
                            bestNormCorr = corr
                            bestLag = lag
                        }
                    }
                }
                if bestLag > 0 {
                    pitches.append(Float(self.sampleRate) / Float(bestLag))
                }
            }
        }

        guard voicedCount > 0 else { return nil }
        let invVoiced = 1.0 / Float(voicedCount)
        var mfccSq: Float = 0
        for k in 0..<mfccBandCount {
            meanMFCC[k] *= invVoiced
            mfccSq += meanMFCC[k] * meanMFCC[k]
        }
        let mfccNorm = sqrt(mfccSq)
        if mfccNorm > 1e-6 {
            for k in 0..<mfccBandCount { meanMFCC[k] /= mfccNorm }
        }

        let (centroidMean, centroidStd) = meanAndStd(centroids)
        let (pitchMean, pitchStd) = meanAndStd(pitches)

        return SpeakerVoiceprint(
            mfcc13: meanMFCC,
            pitchMeanHz: pitchMean,
            pitchStdHz: pitchStd,
            spectralCentroidMeanHz: centroidMean,
            spectralCentroidStdHz: centroidStd
        )
    }

    public static func computeMeanSpeakerVoiceprint(_ voiceprints: [SpeakerVoiceprint]) -> SpeakerVoiceprint? {
        let valid = voiceprints.filter { $0.mfcc13.count == mfccBandCount }
        guard !valid.isEmpty else { return nil }
        var meanMFCC = [Float](repeating: 0, count: mfccBandCount)
        for vp in valid {
            for k in 0..<mfccBandCount { meanMFCC[k] += vp.mfcc13[k] }
        }
        let invCount = 1.0 / Float(valid.count)
        var sumSq: Float = 0
        for k in 0..<mfccBandCount {
            meanMFCC[k] *= invCount
            sumSq += meanMFCC[k] * meanMFCC[k]
        }
        let norm = sqrt(sumSq)
        if norm > 1e-6 {
            for k in 0..<mfccBandCount { meanMFCC[k] /= norm }
        }

        let pitched = valid.filter { $0.pitchMeanHz > 0 }
        let pitchMean = pitched.isEmpty ? 0 : pitched.map(\.pitchMeanHz).reduce(0, +) / Float(pitched.count)
        let pitchStd = pitched.isEmpty ? 0 : pitched.map(\.pitchStdHz).reduce(0, +) / Float(pitched.count)
        let centroidMean = valid.map(\.spectralCentroidMeanHz).reduce(0, +) / Float(valid.count)
        let centroidStd = valid.map(\.spectralCentroidStdHz).reduce(0, +) / Float(valid.count)

        return SpeakerVoiceprint(
            mfcc13: meanMFCC,
            pitchMeanHz: pitchMean,
            pitchStdHz: pitchStd,
            spectralCentroidMeanHz: centroidMean,
            spectralCentroidStdHz: centroidStd
        )
    }

    /// Cosine similarity between two speaker voiceprints (13-band MFCC cosine modulated by F0/centroid timbre consistency).
    public static func computeSpeakerSimilarity(candidate: SpeakerVoiceprint, enrolled: SpeakerVoiceprint) -> Float {
        guard candidate.mfcc13.count == mfccBandCount, enrolled.mfcc13.count == mfccBandCount else { return 0.0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for k in 0..<mfccBandCount {
            dot += candidate.mfcc13[k] * enrolled.mfcc13[k]
            normA += candidate.mfcc13[k] * candidate.mfcc13[k]
            normB += enrolled.mfcc13[k] * enrolled.mfcc13[k]
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-6 else { return 0.0 }
        let mfccCos = max(0.0, min(1.0, dot / denom))

        var timbreFactor: Float = 1.0
        if candidate.spectralCentroidMeanHz > 0, enrolled.spectralCentroidMeanHz > 0 {
            let centroidDenom = max(500.0, (candidate.spectralCentroidMeanHz + enrolled.spectralCentroidMeanHz) * 0.5)
            let centroidDiff = abs(candidate.spectralCentroidMeanHz - enrolled.spectralCentroidMeanHz) / centroidDenom
            timbreFactor *= max(0.35, 1.0 - min(0.65, centroidDiff * 0.7))
        }
        if candidate.pitchMeanHz > 0, enrolled.pitchMeanHz > 0 {
            let pitchDenom = max(50.0, min(candidate.pitchMeanHz, enrolled.pitchMeanHz))
            let pitchDiff = abs(candidate.pitchMeanHz - enrolled.pitchMeanHz) / pitchDenom
            let excess = max(0.0, pitchDiff - 0.25)
            timbreFactor *= max(0.35, 1.0 - min(0.65, excess * 0.85))
        }
        return max(0.0, min(1.0, 0.82 * mfccCos + 0.18 * (mfccCos * timbreFactor)))
    }

    private static func meanAndStd(_ values: [Float]) -> (Float, Float) {
        guard !values.isEmpty else { return (0, 0) }
        let mean = values.reduce(0, +) / Float(values.count)
        let variance = values.reduce(Float(0)) { acc, v in
            let d = v - mean
            return acc + d * d
        } / Float(values.count)
        return (mean, sqrt(max(0, variance)))
    }

    /// Computes 40-bin log-mel frames with per-utterance CMVN and frame-wise L2 normalization.
    public static func computeLogMelFramesWithCMVN(samples: [Float]) -> [[Float]] {
        let N = samples.count
        guard N >= frameSamples else { return [] }
        let numFrames = (N - frameSamples) / frameHop + 1
        guard numFrames > 0 else { return [] }

        let windowFunction = hannWindow
        guard let setup = cachedFFTSetup?.raw else { return [] }

        var rawFrames = [[Float]](repeating: [Float](repeating: 0, count: melBins), count: numFrames)
        var spectra = [Float](repeating: 0, count: numFrames * (fftSize / 2 + 1))
        var melEnergies = [Float](repeating: 0, count: numFrames * melBins)
        var frame = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imaginary = [Float](repeating: 0, count: fftSize / 2)
        var power = [Float](repeating: 0, count: fftSize / 2 + 1)

        for frameIndex in 0..<numFrames {
            let start = frameIndex * frameHop
            for index in 0..<frameSamples { frame[index] = samples[start + index] * windowFunction[index] }
            for index in frameSamples..<fftSize { frame[index] = 0 }
            for index in 0..<(fftSize / 2) {
                real[index] = frame[index * 2]
                imaginary[index] = frame[index * 2 + 1]
            }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Float(fftSize))), FFTDirection(FFT_FORWARD))
                }
            }
            let dc = real[0] * 0.5
            let nyquist = imaginary[0] * 0.5
            power[0] = dc * dc
            power[fftSize / 2] = nyquist * nyquist
            if fftSize / 2 > 1 {
                for bin in 1..<(fftSize / 2) {
                    let re = real[bin] * 0.5
                    let im = imaginary[bin] * 0.5
                    power[bin] = re * re + im * im
                }
            }
            let row = frameIndex * power.count
            spectra.replaceSubrange(row..<(row + power.count), with: power)
        }

        vDSP_mmul(spectra, 1, melBankTranspose, 1, &melEnergies,
                  1, vDSP_Length(numFrames), vDSP_Length(melBins), vDSP_Length(fftSize / 2 + 1))

        for frameIndex in 0..<numFrames {
            for b in 0..<melBins {
                rawFrames[frameIndex][b] = log(max(melEnergies[frameIndex * melBins + b], 1e-10))
            }
        }

        // Per-utterance CMVN
        let T = Float(numFrames)
        var mean = [Float](repeating: 0, count: melBins)
        var variance = [Float](repeating: 0, count: melBins)
        for f in 0..<numFrames {
            for b in 0..<melBins {
                mean[b] += rawFrames[f][b]
            }
        }
        for b in 0..<melBins { mean[b] /= T }

        for f in 0..<numFrames {
            for b in 0..<melBins {
                let diff = rawFrames[f][b] - mean[b]
                variance[b] += diff * diff
            }
        }
        for b in 0..<melBins {
            variance[b] = max(1e-4, sqrt(variance[b] / T))
        }

        var normalized = rawFrames
        for f in 0..<numFrames {
            var sumSq: Float = 0.0
            for b in 0..<melBins {
                normalized[f][b] = (rawFrames[f][b] - mean[b]) / variance[b]
                sumSq += normalized[f][b] * normalized[f][b]
            }
            let norm = sqrt(sumSq)
            if norm > 1e-6 {
                for b in 0..<melBins { normalized[f][b] /= norm }
            }
        }

        return normalized
    }

    /// Dynamic Time Warping (DTW) with Sakoe-Chiba band constraint (default 20% band width)
    /// comparing candidate frames against 2D user voice templates.
    public static func computeDTWTemplateSimilarity(
        candidateFrames: [[Float]],
        templates: [[[Float]]],
        bandFraction: Double = 0.20
    ) -> Float {
        guard !candidateFrames.isEmpty, !templates.isEmpty else { return 0.0 }
        var bestSimilarity: Float = 0.0
        for template in templates {
            let sim = dtwPairwiseSimilarity(candidate: candidateFrames, template: template, bandFraction: bandFraction)
            if sim > bestSimilarity {
                bestSimilarity = sim
            }
        }
        return bestSimilarity
    }

    public static func dtwPairwiseSimilarity(
        candidate: [[Float]],
        template: [[Float]],
        bandFraction: Double = 0.20
    ) -> Float {
        let Tc = candidate.count
        let Tm = template.count
        guard Tc >= 4, Tm >= 4 else { return 0.0 }

        let ratio = Double(max(Tc, Tm)) / Double(min(Tc, Tm))
        guard ratio <= 2.8 else { return 0.0 }

        let bandWidth = max(3, Int(bandFraction * Double(max(Tc, Tm))))
        var dp = [[Float]](repeating: [Float](repeating: Float.infinity, count: Tm), count: Tc)

        for i in 0..<Tc {
            let jCenter = Int(round(Double(i) * Double(Tm - 1) / Double(max(1, Tc - 1))))
            let jMin = max(0, jCenter - bandWidth)
            let jMax = min(Tm - 1, jCenter + bandWidth)

            for j in jMin...jMax {
                var dot: Float = 0.0
                for b in 0..<40 {
                    dot += candidate[i][b] * template[j][b]
                }
                let frameSim = max(-1.0, min(1.0, dot))
                let cost = 1.0 - frameSim

                if i == 0 && j == 0 {
                    dp[0][0] = cost
                } else {
                    var minPrev = Float.infinity
                    if i > 0 && j > 0 { minPrev = min(minPrev, dp[i - 1][j - 1]) }
                    if i > 0 { minPrev = min(minPrev, dp[i - 1][j]) }
                    if j > 0 { minPrev = min(minPrev, dp[i][j - 1]) }
                    if minPrev != Float.infinity {
                        dp[i][j] = cost + minPrev
                    }
                }
            }
        }

        let totalCost = dp[Tc - 1][Tm - 1]
        guard totalCost.isFinite else { return 0.0 }

        let pathLength = Float(max(Tc, Tm))
        let normalizedCost = totalCost / pathLength
        return max(0.0, min(1.0, 1.0 - normalizedCost))
    }
}

public struct SpeakerVoiceprint: Codable, Equatable, Sendable {
    public let mfcc13: [Float]
    public let pitchMeanHz: Float
    public let pitchStdHz: Float
    public let spectralCentroidMeanHz: Float
    public let spectralCentroidStdHz: Float

    public init(
        mfcc13: [Float],
        pitchMeanHz: Float,
        pitchStdHz: Float,
        spectralCentroidMeanHz: Float,
        spectralCentroidStdHz: Float
    ) {
        self.mfcc13 = mfcc13
        self.pitchMeanHz = pitchMeanHz
        self.pitchStdHz = pitchStdHz
        self.spectralCentroidMeanHz = spectralCentroidMeanHz
        self.spectralCentroidStdHz = spectralCentroidStdHz
    }
}

public struct AntiImpulseMetrics: Sendable {
    public let voicedDurationMs: Double
    public let impulseConcentrationRatio: Float
    public let passesGate: Bool
    public let rejectionReason: String?

    public init(
        voicedDurationMs: Double,
        impulseConcentrationRatio: Float,
        passesGate: Bool,
        rejectionReason: String? = nil
    ) {
        self.voicedDurationMs = voicedDurationMs
        self.impulseConcentrationRatio = impulseConcentrationRatio
        self.passesGate = passesGate
        self.rejectionReason = rejectionReason
    }
}

struct ExperimentalWakeWordWindow: Sendable {
    let startSample: Int64
    let endSample: Int64
    let features: [Float]
    /// Transient in-memory source window used only for DEBUG marker replay.
    /// It is never written to disk or included in diagnostic reports.
    let samples: [Float]
}

/// Bounded overlapping window assembler. Defaults to 1,280-sample (80ms) stride
/// for offline parity tests, or supports 2,560-sample (160ms) throttled standby stride.
final class ExperimentalWakeWordWindowBuffer {
    private let strideSamples: Int
    private var samples: [Float] = []
    private var baseSample: Int64 = 0
    private var totalSamples: Int64 = 0
    private var nextWindowStart: Int64 = 0

    init(strideSamples: Int = ExperimentalWakeWordFrontend.strideSamples) {
        self.strideSamples = max(ExperimentalWakeWordFrontend.strideSamples, strideSamples)
    }

    var retainedSampleCount: Int { samples.count }
    var consumedSampleCount: Int64 { totalSamples }

    func append(_ chunk: [Float]) throws -> [ExperimentalWakeWordWindow] {
        guard !chunk.isEmpty else { return [] }
        samples.append(contentsOf: chunk)
        totalSamples += Int64(chunk.count)
        var windows: [ExperimentalWakeWordWindow] = []
        while nextWindowStart + Int64(ExperimentalWakeWordFrontend.windowSamples) <= totalSamples {
            let localStart = Int(nextWindowStart - baseSample)
            let localEnd = localStart + ExperimentalWakeWordFrontend.windowSamples
            guard localStart >= 0, localEnd <= samples.count else { throw ExperimentalWakeWordRuntimeError.invalidFeatureShape }
            let windowSamples = Array(samples[localStart..<localEnd])
            let features = try ExperimentalWakeWordFrontend.logMel(window: windowSamples)
            let start = nextWindowStart
            let end = start + Int64(ExperimentalWakeWordFrontend.windowSamples)
            windows.append(ExperimentalWakeWordWindow(startSample: start, endSample: end, features: features, samples: windowSamples))
            nextWindowStart += Int64(strideSamples)
        }
        let discard = min(samples.count, max(0, Int(nextWindowStart - baseSample)))
        if discard > 0 {
            samples.removeFirst(discard)
            baseSample += Int64(discard)
        }
        return windows
    }

    func reset() {
        samples.removeAll(keepingCapacity: true)
        baseSample = 0; totalSamples = 0; nextWindowStart = 0
    }
}

struct ExperimentalWakeWordTrigger: Sendable {
    let score: Float
    let timestampSeconds: Double
}

struct ExperimentalWakeWordTriggerGate {
    let threshold: Float
    let requiredConsecutiveWindows: Int
    let cooldownSeconds: Double
    private(set) var consecutive = 0
    private(set) var latched = false
    private(set) var lastEventTime = -Double.infinity
    private(set) var cooldownUntil = -Double.infinity

    init(
        threshold: Float = ExperimentalCoreMLModel.threshold,
        requiredConsecutiveWindows: Int = ExperimentalCoreMLModel.minimumConsecutiveWindows,
        cooldownSeconds: Double = ExperimentalCoreMLModel.cooldown
    ) {
        self.threshold = threshold
        self.requiredConsecutiveWindows = requiredConsecutiveWindows
        self.cooldownSeconds = max(1.5, cooldownSeconds)
    }

    mutating func consume(
        score: Float,
        timestamp: Double,
        overrideThreshold: Float? = nil,
        overrideConsecutive: Int? = nil
    ) -> ExperimentalWakeWordTrigger? {
        guard timestamp >= cooldownUntil else { return nil }
        let effectiveThreshold = overrideThreshold ?? threshold
        let subThreshold = effectiveThreshold - 0.06
        let req = overrideConsecutive ?? requiredConsecutiveWindows

        let active: Bool
        let satisfiesRequirement: Bool
        if req <= 1 {
            // Relaxed mode: 1 window at >= effectiveThreshold OR 2 consecutive windows at >= subThreshold (effectiveThreshold - 0.06)
            active = score >= subThreshold
            consecutive = active ? consecutive + 1 : 0
            if !active { latched = false }
            satisfiesRequirement = (score >= effectiveThreshold && consecutive >= 1) || (consecutive >= 2)
        } else {
            // Explicit multi-frame mode: requires 'req' consecutive frames at >= effectiveThreshold
            active = score >= effectiveThreshold
            consecutive = active ? consecutive + 1 : 0
            if !active { latched = false }
            satisfiesRequirement = consecutive >= req
        }

        guard active, !latched, satisfiesRequirement else { return nil }
        guard timestamp - lastEventTime >= cooldownSeconds else { latched = true; return nil }
        latched = true
        lastEventTime = timestamp
        return ExperimentalWakeWordTrigger(score: score, timestampSeconds: timestamp)
    }

    mutating func setCooldownUntil(_ timestamp: Double) {
        cooldownUntil = timestamp
        latched = true
    }

    mutating func reset() {
        consecutive = 0
        latched = false
        lastEventTime = -Double.infinity
        cooldownUntil = -Double.infinity
    }
}

/// Decision returned by `StandbyAcousticGate.process(...)` on each incoming audio buffer.
struct StandbyGateDecision: Sendable {
    let shouldProcess: Bool
    let justEnteredSilence: Bool
    let justWokeUp: Bool
    let rms: Float
    let preRollSamples: [Float]
}

/// Thread-safe, zero-allocation energy gate with a fixed circular pre-roll ring buffer
/// and speech-burst hangover used on the audio tap thread so Core ML / DSP / ASR never
/// run during silent standby while still preserving soft speech onsets ("A-").
final class StandbyAcousticGate: @unchecked Sendable {
    private let lock = NSLock()
    private let rmsThreshold: Float
    private let hangoverSeconds: TimeInterval
    private let preRollSeconds: TimeInterval
    private var activeUntil: CFAbsoluteTime = -Double.infinity
    private var isActive = false
    private var lastSilencedResetNeeded = false

    // Fixed pre-allocated circular pre-roll ring buffer (zero allocations in steady-state standby)
    private var configuredSampleRate: Int = 0
    private var preRollStorage: [Float] = []
    private var preRollCapacity: Int = 0
    private var preRollWriteIndex: Int = 0
    private var preRollCount: Int = 0
    private var scratchMono: [Float] = [Float](repeating: 0, count: 8192)

    init(
        rmsThreshold: Float = 0.005,
        hangoverSeconds: TimeInterval = 1.8,
        preRollSeconds: TimeInterval = 0.60
    ) {
        self.rmsThreshold = rmsThreshold
        self.hangoverSeconds = hangoverSeconds
        self.preRollSeconds = preRollSeconds
    }

    /// Pre-allocates fixed circular pre-roll storage for `sampleRate` Hz so tap callbacks do zero heap allocations.
    func configure(sampleRate: Int) {
        lock.lock()
        defer { lock.unlock() }
        ensurePreRollCapacityLocked(sampleRate: sampleRate)
    }

    /// Evaluates whether the buffer belongs to an active speech burst (or its trailing hangover).
    /// Returns `(shouldProcess: Bool, justEnteredSilence: Bool)`.
    func evaluate(rms: Float, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> (shouldProcess: Bool, justEnteredSilence: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if rms >= rmsThreshold {
            isActive = true
            activeUntil = now + hangoverSeconds
            lastSilencedResetNeeded = true
            return (true, false)
        }
        if isActive && now <= activeUntil {
            return (true, false)
        }
        isActive = false
        let enteredSilence = lastSilencedResetNeeded
        lastSilencedResetNeeded = false
        return (false, enteredSilence)
    }

    /// Evaluates an `AVAudioPCMBuffer` on the audio tap thread with zero steady-state allocations during silence.
    /// Continuously retains the trailing `0.60s` of raw mono audio in a circular pre-roll ring buffer and
    /// drains it once upon transitioning `silent -> active`.
    func process(
        buffer: AVAudioPCMBuffer,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> (decision: StandbyGateDecision, activeSamples: [Float]?) {
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        let sampleRate = Int(buffer.format.sampleRate.rounded())
        guard channels > 0, frames > 0, sampleRate > 0 else {
            return (StandbyGateDecision(shouldProcess: false, justEnteredSilence: false, justWokeUp: false, rms: 0, preRollSamples: []), nil)
        }

        lock.lock()
        defer { lock.unlock() }

        ensurePreRollCapacityLocked(sampleRate: sampleRate)

        // Fast zero-allocation mono pointer extraction for standard macOS Float32 non-interleaved input
        if !buffer.format.isInterleaved, buffer.format.commonFormat == .pcmFormatFloat32, let channelData = buffer.floatChannelData {
            if channels == 1 {
                return evaluateLocked(pointer: channelData[0], count: frames, now: now, copyActiveSamples: true)
            }
            ensureScratchCapacityLocked(frames)
            scratchMono.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                memcpy(dstBase, channelData[0], frames * MemoryLayout<Float>.size)
                for ch in 1..<channels {
                    vDSP_vadd(dstBase, 1, channelData[ch], 1, dstBase, 1, vDSP_Length(frames))
                }
                var scale = 1.0 / Float(channels)
                vDSP_vsmul(dstBase, 1, &scale, dstBase, 1, vDSP_Length(frames))
            }
            return scratchMono.withUnsafeBufferPointer { buf in
                evaluateLocked(pointer: buf.baseAddress!, count: frames, now: now, copyActiveSamples: true)
            }
        }

        // General fallback (Int16/Int32 or interleaved) using the pre-allocated scratch buffer
        ensureScratchCapacityLocked(frames)
        guard fillScratchMonoLocked(from: buffer, channels: channels, frames: frames) else {
            return (StandbyGateDecision(shouldProcess: false, justEnteredSilence: false, justWokeUp: false, rms: 0, preRollSamples: []), nil)
        }
        return scratchMono.withUnsafeBufferPointer { buf in
            evaluateLocked(pointer: buf.baseAddress!, count: frames, now: now, copyActiveSamples: true)
        }
    }

    /// Evaluates a raw mono `[Float]` chunk directly (used by unit tests and offline streams).
    func process(
        monoSamples: [Float],
        sampleRate: Int,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> StandbyGateDecision {
        guard !monoSamples.isEmpty, sampleRate > 0 else {
            return StandbyGateDecision(shouldProcess: false, justEnteredSilence: false, justWokeUp: false, rms: 0, preRollSamples: [])
        }
        lock.lock()
        defer { lock.unlock() }
        ensurePreRollCapacityLocked(sampleRate: sampleRate)
        return monoSamples.withUnsafeBufferPointer { buf in
            evaluateLocked(pointer: buf.baseAddress!, count: monoSamples.count, now: now, copyActiveSamples: false).decision
        }
    }

    func reset() {
        lock.lock()
        activeUntil = -Double.infinity
        isActive = false
        lastSilencedResetNeeded = false
        preRollWriteIndex = 0
        preRollCount = 0
        lock.unlock()
    }

    private func ensurePreRollCapacityLocked(sampleRate: Int) {
        guard sampleRate > 0, sampleRate != configuredSampleRate else { return }
        configuredSampleRate = sampleRate
        let newCapacity = max(1, Int((preRollSeconds * Double(sampleRate)).rounded()))
        if newCapacity != preRollCapacity {
            preRollCapacity = newCapacity
            preRollStorage = [Float](repeating: 0, count: newCapacity)
        }
        preRollWriteIndex = 0
        preRollCount = 0
    }

    private func ensureScratchCapacityLocked(_ frames: Int) {
        if scratchMono.count < frames {
            scratchMono = [Float](repeating: 0, count: frames)
        }
    }

    private func evaluateLocked(
        pointer: UnsafePointer<Float>,
        count: Int,
        now: CFAbsoluteTime,
        copyActiveSamples: Bool
    ) -> (decision: StandbyGateDecision, activeSamples: [Float]?) {
        let rms = ExperimentalWakeWordFrontend.fastRMS(pointer, count: count)

        if rms >= rmsThreshold {
            let wasActive = isActive
            isActive = true
            activeUntil = now + hangoverSeconds
            lastSilencedResetNeeded = true

            if !wasActive {
                let preRoll = drainPreRollLocked()
                appendToPreRollLocked(pointer, count: count)
                let active = copyActiveSamples ? Array(UnsafeBufferPointer(start: pointer, count: count)) : nil
                return (
                    StandbyGateDecision(
                        shouldProcess: true,
                        justEnteredSilence: false,
                        justWokeUp: true,
                        rms: rms,
                        preRollSamples: preRoll
                    ),
                    active
                )
            }

            appendToPreRollLocked(pointer, count: count)
            let active = copyActiveSamples ? Array(UnsafeBufferPointer(start: pointer, count: count)) : nil
            return (
                StandbyGateDecision(
                    shouldProcess: true,
                    justEnteredSilence: false,
                    justWokeUp: false,
                    rms: rms,
                    preRollSamples: []
                ),
                active
            )
        }

        if isActive && now <= activeUntil {
            appendToPreRollLocked(pointer, count: count)
            let active = copyActiveSamples ? Array(UnsafeBufferPointer(start: pointer, count: count)) : nil
            return (
                StandbyGateDecision(
                    shouldProcess: true,
                    justEnteredSilence: false,
                    justWokeUp: false,
                    rms: rms,
                    preRollSamples: []
                ),
                active
            )
        }

        // Silent standby (zero allocations)
        isActive = false
        let enteredSilence = lastSilencedResetNeeded
        lastSilencedResetNeeded = false
        appendToPreRollLocked(pointer, count: count)
        return (
            StandbyGateDecision(
                shouldProcess: false,
                justEnteredSilence: enteredSilence,
                justWokeUp: false,
                rms: rms,
                preRollSamples: []
            ),
            nil
        )
    }

    private func appendToPreRollLocked(_ pointer: UnsafePointer<Float>, count: Int) {
        guard preRollCapacity > 0, count > 0 else { return }
        if count >= preRollCapacity {
            let startPtr = pointer.advanced(by: count - preRollCapacity)
            preRollStorage.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                memcpy(dstBase, startPtr, preRollCapacity * MemoryLayout<Float>.size)
            }
            preRollWriteIndex = 0
            preRollCount = preRollCapacity
            return
        }

        let firstChunk = min(count, preRollCapacity - preRollWriteIndex)
        let secondChunk = count - firstChunk
        preRollStorage.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            memcpy(dstBase.advanced(by: preRollWriteIndex), pointer, firstChunk * MemoryLayout<Float>.size)
            if secondChunk > 0 {
                memcpy(dstBase, pointer.advanced(by: firstChunk), secondChunk * MemoryLayout<Float>.size)
            }
        }
        preRollWriteIndex = (preRollWriteIndex + count) % preRollCapacity
        preRollCount = min(preRollCapacity, preRollCount + count)
    }

    private func drainPreRollLocked() -> [Float] {
        guard preRollCount > 0, preRollCapacity > 0 else { return [] }
        let count = preRollCount
        let startIndex = (preRollWriteIndex - count + preRollCapacity) % preRollCapacity
        var output = [Float](repeating: 0, count: count)
        preRollStorage.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            output.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                let firstChunk = min(count, preRollCapacity - startIndex)
                let secondChunk = count - firstChunk
                memcpy(dstBase, srcBase.advanced(by: startIndex), firstChunk * MemoryLayout<Float>.size)
                if secondChunk > 0 {
                    memcpy(dstBase.advanced(by: firstChunk), srcBase, secondChunk * MemoryLayout<Float>.size)
                }
            }
        }
        preRollWriteIndex = 0
        preRollCount = 0
        return output
    }

    private func fillScratchMonoLocked(from buffer: AVAudioPCMBuffer, channels: Int, frames: Int) -> Bool {
        if buffer.format.isInterleaved {
            let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            guard audioBuffers.count == 1, let raw = audioBuffers[0].mData else { return false }
            let invChannels = 1.0 / Float(channels)
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                let values = raw.assumingMemoryBound(to: Float.self)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += values[f * channels + c] }
                    scratchMono[f] = sum * invChannels
                }
                return true
            case .pcmFormatInt16:
                let values = raw.assumingMemoryBound(to: Int16.self)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += Float(values[f * channels + c]) / 32_768 }
                    scratchMono[f] = sum * invChannels
                }
                return true
            case .pcmFormatInt32:
                let values = raw.assumingMemoryBound(to: Int32.self)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += Float(values[f * channels + c]) / 2_147_483_648 }
                    scratchMono[f] = sum * invChannels
                }
                return true
            default:
                return false
            }
        }

        let invChannels = 1.0 / Float(channels)
        switch buffer.format.commonFormat {
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return false }
            for f in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += Float(data[c][f]) / 32_768 }
                scratchMono[f] = sum * invChannels
            }
            return true
        case .pcmFormatInt32:
            guard let data = buffer.int32ChannelData else { return false }
            for f in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += Float(data[c][f]) / 2_147_483_648 }
                scratchMono[f] = sum * invChannels
            }
            return true
        default:
            return false
        }
    }
}

/// Thread-safe rate limiter for throttling audio-level UI updates to ~15–18 Hz from audio callbacks.
final class AudioCallbackRateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastEmitTime: CFAbsoluteTime = 0

    init(maxHz: Double = 16.0) {
        self.minimumInterval = 1.0 / max(1.0, maxHz)
    }

    func shouldEmit(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard now - lastEmitTime >= minimumInterval else { return false }
        lastEmitTime = now
        return true
    }

    func reset() {
        lock.lock()
        lastEmitTime = 0
        lock.unlock()
    }
}
