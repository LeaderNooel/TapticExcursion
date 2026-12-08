import Accelerate
import Foundation

/// Output of a single low-latency (~2.67 ms / 375 Hz) sub-bass DSP analysis frame.
struct DSPFrameOutput: Equatable, Sendable {
    /// Dominant fundamental sub-bass frequency in Hz (tracked in 20...95 Hz).
    var dominantFrequencyHz: Double
    /// Raw RMS amplitude of the filtered & low-shelf-boosted sub-bass frame.
    var rawSubBassRMS: Float
    /// Transient onset punch contribution (0...1).
    var transientAmount: Float
    /// Final soft-knee-limited and thermally-governed actuator excursion (0...1).
    var limitedAmplitude: Float
    /// Current thermal duty-cycle governor multiplier (0.65...1.0).
    var thermalGain: Float
    /// True while thermal protection is actively tapering sustained >85% excursion.
    var isThermalThrottling: Bool
    /// True when the frame has enough energy to dispatch a haptic sine packet.
    var shouldActuate: Bool
    /// Exact one-cycle sine packet duration in ms (`1000 / f`).
    var recommendedPacketDurationMs: Double
}

/// Immediate, low-latency real-time sub-bass DSP engine built on Apple's `Accelerate / vDSP`.
///
/// Signal path (runs on ~2.67 ms / 128-sample hops at 48 kHz with zero heap allocations):
/// 1. Flat crossover (`vDSP_biquadD`, 3 sections): 16 Hz HPF -> 24 dB/oct Butterworth LPF (50–120 Hz).
/// 2. Immediate time-domain YIN (CMNDF + parabolic lag interpolation) on the flat decimated 2 kHz
///    sub-bass wave (20 ms newest-sample window): locks onto the true fundamental even when 2nd
///    harmonics are louder and is completely unaffected by the Sub-55 Hz boost slider.
/// 3. Sub-55 Hz low-shelf boost (`vDSP_biquadD`, 1 section) -> instant-attack RMS envelope + kick onset boost.
/// 4. Smooth `tanh` soft-knee excursion limiter + 12-second >85% thermal duty-cycle governor.
final class SubBassDSPProcessor: @unchecked Sendable {

    // MARK: - Constants & Configuration

    let sampleRate: Double
    let hopSize: Int
    let hopDurationSeconds: Double

    // Decimate 24 dB/oct low-passed signal to ~2 kHz for ultra-fast YIN pitch tracking (~4.5 us/hop).
    private let decimationFactor: Int
    private let decimatedSampleRate: Double
    private let yinWindowLength: Int
    private let yinMaxLag: Int
    private let yinRingLength: Int

    // MARK: - Active Parameters

    private var parameters: DSPParameters
    private var configuredCutoffHz: Double = -1
    private var configuredBoostDB: Double = -1

    // MARK: - vDSP Filter State (Split Flat Crossover + Low-Shelf Boost)

    private let crossoverSectionCount: vDSP_Length = 3 // 16 Hz HPF + 24 dB/oct Butterworth LPF
    private var crossoverSetup: vDSP_biquad_SetupD?
    private var crossoverDelay: [Double]

    private let shelfSectionCount: vDSP_Length = 1     // Sub-55 Hz low-shelf boost
    private var shelfSetup: vDSP_biquad_SetupD?
    private var shelfDelay: [Double]

    private var doubleInputBuffer: [Double]
    private var doubleCrossoverBuffer: [Double]
    private var doubleBoostedBuffer: [Double]

    private let rmsWindowLength: Int
    private var rmsSquaredHistory: [Double]
    private var rmsHistoryWritePos: Int = 0
    private var rmsRunningSumSq: Double = 0.0

    // MARK: - YIN Time-Domain Pitch Tracker Buffers (Zero Allocation)

    private var decimationPhase: Int = 0
    private var yinRing: [Float]
    private var yinWritePos: Int = 0
    private var yinFilledCount: Int = 0
    private var yinLinearBuffer: [Float]
    private var yinCMNDF: [Float]

    // MARK: - Envelope, Direct Pitch State & Thermal Governor

    private var fastEnvelope: Double = 0.0
    private var slowEnvelope: Double = 0.0
    private var trackedFrequencyHz: Double = 48.0
    private var hasLockedPitch: Bool = false
    private var previousFrameActive: Bool = false
    private var sustainedHighDutySeconds: Double = 0.0

    // MARK: - Initialization

    init(sampleRate: Double = 48_000.0, parameters: DSPParameters = TactileMode.palm.presetParameters) {
        let validSampleRate = max(16_000.0, sampleRate)
        self.sampleRate = validSampleRate
        // 128-sample hop (~2.67 ms at 48 kHz) aligns 1:1 with low-latency CoreAudio I/O callbacks.
        self.hopSize = max(64, Int((validSampleRate * (128.0 / 48_000.0)).rounded()))
        self.hopDurationSeconds = Double(self.hopSize) / validSampleRate

        self.decimationFactor = max(1, Int((validSampleRate / 2_000.0).rounded()))
        self.decimatedSampleRate = validSampleRate / Double(self.decimationFactor)

        // 20 ms uniform integration window on the newest samples (no Hann trailing attenuation!)
        self.yinWindowLength = max(24, Int((self.decimatedSampleRate * 0.020).rounded()))
        self.yinMaxLag = max(32, Int((self.decimatedSampleRate / 18.5).rounded(.up)))
        self.yinRingLength = self.yinWindowLength + self.yinMaxLag + 2

        self.parameters = parameters

        self.crossoverDelay = [Double](repeating: 0.0, count: 2 * Int(crossoverSectionCount) + 2)
        self.shelfDelay = [Double](repeating: 0.0, count: 2 * Int(shelfSectionCount) + 2)
        self.doubleInputBuffer = [Double](repeating: 0.0, count: hopSize)
        self.doubleCrossoverBuffer = [Double](repeating: 0.0, count: hopSize)
        self.doubleBoostedBuffer = [Double](repeating: 0.0, count: hopSize)

        // 14 ms sliding RMS window (~half cycle at 35 Hz, full cycle at 71 Hz):
        // phase-invariant sustain while `hopRMS * 0.707` gives instant 2.67 ms kick attack with zero ripple.
        self.rmsWindowLength = max(self.hopSize, Int((validSampleRate * 0.014).rounded()))
        self.rmsSquaredHistory = [Double](repeating: 0.0, count: self.rmsWindowLength)

        self.yinRing = [Float](repeating: 0.0, count: self.yinRingLength)
        self.yinLinearBuffer = [Float](repeating: 0.0, count: self.yinRingLength)
        self.yinCMNDF = [Float](repeating: 1.0, count: self.yinMaxLag + 2)

        rebuildBiquadFiltersIfNeeded(force: true)
    }

    deinit {
        if let crossoverSetup {
            vDSP_biquad_DestroySetupD(crossoverSetup)
        }
        if let shelfSetup {
            vDSP_biquad_DestroySetupD(shelfSetup)
        }
    }

    // MARK: - Configuration & State Reset

    func updateParameters(_ newParameters: DSPParameters) {
        self.parameters = newParameters
        rebuildBiquadFiltersIfNeeded(force: false)
    }

    func resetState() {
        for i in crossoverDelay.indices { crossoverDelay[i] = 0.0 }
        for i in shelfDelay.indices { shelfDelay[i] = 0.0 }
        for i in rmsSquaredHistory.indices { rmsSquaredHistory[i] = 0.0 }
        rmsHistoryWritePos = 0
        rmsRunningSumSq = 0.0
        for i in yinRing.indices { yinRing[i] = 0.0 }
        decimationPhase = 0
        yinWritePos = 0
        yinFilledCount = 0
        fastEnvelope = 0.0
        slowEnvelope = 0.0
        trackedFrequencyHz = 48.0
        hasLockedPitch = false
        previousFrameActive = false
        sustainedHighDutySeconds = 0.0
    }

    // MARK: - Core Low-Latency Frame Processing

    /// Processes `hopSize` mono Float samples (~2.67 ms) with zero heap allocations.
    func processFrame(_ samples: UnsafeBufferPointer<Float>) -> DSPFrameOutput {
        let count = min(samples.count, hopSize)
        guard count > 0, let baseAddress = samples.baseAddress, let crossoverSetup, let shelfSetup else {
            return DSPFrameOutput(
                dominantFrequencyHz: trackedFrequencyHz,
                rawSubBassRMS: 0,
                transientAmount: 0,
                limitedAmplitude: 0,
                thermalGain: 1.0,
                isThermalThrottling: false,
                shouldActuate: false,
                recommendedPacketDurationMs: 1000.0 / max(20.0, trackedFrequencyHz)
            )
        }

        // 1a. Flat sub-bass crossover: 16 Hz HPF -> 24 dB/oct Butterworth LPF.
        //     Pitch detection runs on this flat output so Sub-55 Hz Boost never tilts pitch downward.
        vDSP_vspdp(baseAddress, 1, &doubleInputBuffer, 1, vDSP_Length(count))
        vDSP_biquadD(
            crossoverSetup,
            &crossoverDelay,
            &doubleInputBuffer,
            1,
            &doubleCrossoverBuffer,
            1,
            vDSP_Length(count)
        )

        // 1b. Sub-55 Hz low-shelf boost for excursion amplitude.
        vDSP_biquadD(
            shelfSetup,
            &shelfDelay,
            &doubleCrossoverBuffer,
            1,
            &doubleBoostedBuffer,
            1,
            vDSP_Length(count)
        )

        // 2. Instant hop RMS + 10 ms sliding RMS (zero attack lag, ripple-free sustain).
        var hopRMSDouble: Double = 0.0
        vDSP_rmsqvD(&doubleBoostedBuffer, 1, &hopRMSDouble, vDSP_Length(count))

        for i in 0..<count {
            let s = doubleBoostedBuffer[i]
            let sq = s * s
            rmsRunningSumSq += sq - rmsSquaredHistory[rmsHistoryWritePos]
            rmsSquaredHistory[rmsHistoryWritePos] = sq
            rmsHistoryWritePos += 1
            if rmsHistoryWritePos >= rmsWindowLength {
                rmsHistoryWritePos = 0
            }
        }
        if rmsRunningSumSq < 0.0 { rmsRunningSumSq = 0.0 }
        let windowedRMSDouble = sqrt(rmsRunningSumSq / Double(rmsWindowLength))
        // Scaling short-hop RMS by 1/sqrt(2) guarantees steady sine peaks never exceed true RMS (zero 2f ripple)
        // while preserving instant 2.67 ms kick-drum attack from silence.
        let rmsDouble = max(windowedRMSDouble, hopRMSDouble * 0.7071067811865476)

        // 3. Decimate flat crossover output to 2 kHz for immediate YIN pitch tracking.
        var idx = decimationPhase
        while idx < count {
            yinRing[yinWritePos] = Float(doubleCrossoverBuffer[idx])
            yinWritePos += 1
            if yinWritePos >= yinRingLength {
                yinWritePos = 0
            }
            if yinFilledCount < yinRingLength {
                yinFilledCount += 1
            }
            idx += decimationFactor
        }
        decimationPhase = idx - count

        // 4. Immediate envelope tracking & kick transient onset detection.
        //    Attack is instantaneous (1.0) so kicks hit with zero envelope lag.
        if rmsDouble >= fastEnvelope {
            fastEnvelope = rmsDouble
        } else {
            // Exponential release calibrated for 2.67 ms hops (~18 ms time constant).
            fastEnvelope += 0.14 * (rmsDouble - fastEnvelope)
        }

        let slowAlpha = rmsDouble > slowEnvelope ? 0.042 : 0.030
        slowEnvelope += slowAlpha * (rmsDouble - slowEnvelope)

        let rawOnset = max(0.0, rmsDouble - slowEnvelope * 1.15)
        let transientBoost = min(0.35, rawOnset * 2.6)
        let isStrongTransient = rawOnset > 0.025

        // Noise gate (~ -49 dBFS) with smooth ramp so floor noise never buzzes the trackpad.
        let gateOpen = 0.008
        let gateClosed = 0.0032
        let gateFactor: Double
        if rmsDouble <= gateClosed {
            gateFactor = 0.0
        } else if rmsDouble >= gateOpen {
            gateFactor = 1.0
        } else {
            gateFactor = (rmsDouble - gateClosed) / (gateOpen - gateClosed)
        }

        // 5. Direct YIN fundamental pitch tracking (zero hysteresis, zero median lag).
        if gateFactor > 0.05 {
            if let estimatedHz = estimateFundamentalYIN() {
                if !hasLockedPitch || !previousFrameActive || isStrongTransient {
                    trackedFrequencyHz = estimatedHz
                    hasLockedPitch = true
                } else {
                    // Fast direct tracking (0.65 per 2.67 ms hop -> settles in <6 ms).
                    trackedFrequencyHz += 0.65 * (estimatedHz - trackedFrequencyHz)
                }
            }
        }

        // 6. Perceptual amplitude mapping + soft-knee excursion limiter.
        let effectiveCeiling = parameters.effectiveCeiling
        let intensity = min(1.0, max(0.0, parameters.masterIntensity))
        let shapedRMS = pow(min(2.2, fastEnvelope * 2.9), 0.78)
        let preLimiter = (shapedRMS + transientBoost) * gateFactor * intensity
        let softLimited = Self.softKneeLimit(preLimiter, ceiling: effectiveCeiling)

        // 7. Thermal duty-cycle governor:
        //    Gently tapers gain if continuous >85% output runs for more than 12 seconds.
        let thermal = updateThermalGovernor(postLimiterLevel: softLimited)
        let finalAmplitude = Float(min(1.0, max(0.0, softLimited * thermal.gain)))
        let shouldActuate = finalAmplitude > 0.015

        previousFrameActive = shouldActuate

        let packetMs = 1000.0 / max(20.0, trackedFrequencyHz)

        return DSPFrameOutput(
            dominantFrequencyHz: trackedFrequencyHz,
            rawSubBassRMS: Float(rmsDouble),
            transientAmount: Float(min(1.0, transientBoost / 0.35)),
            limitedAmplitude: finalAmplitude,
            thermalGain: Float(thermal.gain),
            isThermalThrottling: thermal.isThrottling,
            shouldActuate: shouldActuate,
            recommendedPacketDurationMs: packetMs
        )
    }

    /// Convenience overload accepting a Swift `[Float]` array.
    func processFrame(_ samples: [Float]) -> DSPFrameOutput {
        samples.withUnsafeBufferPointer { processFrame($0) }
    }

    // MARK: - Immediate Time-Domain YIN Fundamental Pitch Tracker

    private func estimateFundamentalYIN() -> Double? {
        let band = parameters.clampedPitchBand
        let minLag = max(2, Int((decimatedSampleRate / band.upperBound).rounded(.down)))
        let desiredMaxLag = min(yinMaxLag, Int((decimatedSampleRate / band.lowerBound).rounded(.up)))
        let availableMaxLag = min(desiredMaxLag, yinFilledCount - yinWindowLength - 1)
        guard availableMaxLag > minLag + 1 else { return nil }

        // Unroll chronological decimated buffer so the newest sample is at the very end.
        let tailCount = yinRingLength - yinWritePos
        yinLinearBuffer.withUnsafeMutableBufferPointer { dst in
            yinRing.withUnsafeBufferPointer { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: yinWritePos), count: tailCount)
                if yinWritePos > 0 {
                    dstBase.advanced(by: tailCount).update(from: srcBase, count: yinWritePos)
                }
            }
        }

        // Compute YIN Cumulative Mean Normalized Difference Function (CMNDF) directly
        // against the NEWEST `yinWindowLength` samples (20 ms, uniform weight).
        let winStart = yinRingLength - yinWindowLength
        let W = vDSP_Length(yinWindowLength)
        let evalMaxLag = min(yinMaxLag + 1, availableMaxLag + 1)

        var runningSum: Float = 0.0
        yinCMNDF[0] = 1.0

        yinLinearBuffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let newestPtr = base.advanced(by: winStart)
            for tau in 1...evalMaxLag {
                var diffSq: Float = 0.0
                vDSP_distancesq(newestPtr, 1, newestPtr.advanced(by: -tau), 1, &diffSq, W)
                runningSum += diffSq
                yinCMNDF[tau] = runningSum > 1e-12 ? (diffSq * Float(tau) / runningSum) : 1.0
            }
        }

        // Pick the FIRST dip below 0.14 inside [minLag...availableMaxLag]:
        // naturally selects the true fundamental over any stronger 2nd harmonic and never locks on sub-multiples.
        var bestTau = -1
        var tau = minLag
        while tau <= availableMaxLag {
            if yinCMNDF[tau] < 0.14 {
                while tau + 1 <= availableMaxLag && yinCMNDF[tau + 1] < yinCMNDF[tau] {
                    tau += 1
                }
                bestTau = tau
                break
            }
            tau += 1
        }

        // Fallback: best periodic dip if clearly tonal (< 0.30). Skip unpitched broadband noise frames.
        if bestTau < 0 {
            var bestVal: Float = 1.0
            for t in minLag...availableMaxLag {
                if yinCMNDF[t] < bestVal {
                    bestVal = yinCMNDF[t]
                    bestTau = t
                }
            }
            if bestVal > 0.30 {
                return nil
            }
        }

        // Parabolic interpolation around `bestTau` for sub-0.05 Hz precision.
        let t0 = max(1, bestTau - 1)
        let t2 = min(evalMaxLag, bestTau + 1)
        let y0 = Double(yinCMNDF[t0])
        let y1 = Double(yinCMNDF[bestTau])
        let y2 = Double(yinCMNDF[t2])
        let denom = y0 - 2.0 * y1 + y2
        let shift: Double
        if abs(denom) > 1e-12 {
            shift = min(0.5, max(-0.5, 0.5 * (y0 - y2) / denom))
        } else {
            shift = 0.0
        }

        let refinedLag = Double(bestTau) + shift
        guard refinedLag > 0.5 else { return nil }
        let hz = decimatedSampleRate / refinedLag
        return min(band.upperBound, max(band.lowerBound, hz))
    }

    // MARK: - Soft-Knee Limiter & Thermal Duty-Cycle Governor

    /// Smooth hyperbolic-tangent soft-knee limiter guaranteeing output in `[0, ceiling]`.
    static func softKneeLimit(_ input: Double, ceiling: Double) -> Double {
        guard ceiling > 0.0001, input > 0.0 else { return 0.0 }
        let kneeStart = ceiling * 0.72
        if input <= kneeStart {
            return input
        }
        let headroom = max(0.0001, ceiling - kneeStart)
        return kneeStart + headroom * tanh((input - kneeStart) / headroom)
    }

    private func updateThermalGovernor(postLimiterLevel: Double) -> (gain: Double, isThrottling: Bool) {
        let highDutyThreshold = 0.85
        let recoveryThreshold = 0.75
        let maxContinuousSeconds = 12.0

        if postLimiterLevel > highDutyThreshold {
            sustainedHighDutySeconds += hopDurationSeconds
        } else if postLimiterLevel < recoveryThreshold {
            sustainedHighDutySeconds = max(0.0, sustainedHighDutySeconds - hopDurationSeconds * 1.5)
        }

        if sustainedHighDutySeconds > maxContinuousSeconds {
            let excess = sustainedHighDutySeconds - maxContinuousSeconds
            let taperedGain = max(0.65, 1.0 - 0.035 * excess)
            return (taperedGain, true)
        }

        return (1.0, false)
    }

    // MARK: - Biquad Filter Coefficient Design (RBJ Audio EQ Cookbook)

    private func rebuildBiquadFiltersIfNeeded(force: Bool) {
        let cutoff = min(DSPParameters.cutoffRange.upperBound, max(DSPParameters.cutoffRange.lowerBound, parameters.lowPassCutoffHz))
        let boost = min(DSPParameters.boostRange.upperBound, max(DSPParameters.boostRange.lowerBound, parameters.sub55BoostDB))

        if force || abs(cutoff - configuredCutoffHz) >= 0.05 {
            configuredCutoffHz = cutoff

            // Section 0: 16 Hz 2nd-order Butterworth HPF (subsonic/DC blocker)
            let hpf = Self.highPassBiquad(cutoffHz: 16.0, q: 0.7071067811865476, sampleRate: sampleRate)

            // Sections 1 & 2: 4th-order (24 dB/octave) Butterworth LPF cascade
            let q1 = 1.0 / (2.0 * cos(.pi / 8.0))       // 0.541196100146197
            let q2 = 1.0 / (2.0 * cos(3.0 * .pi / 8.0)) // 1.3065629648763766
            let lpf1 = Self.lowPassBiquad(cutoffHz: cutoff, q: q1, sampleRate: sampleRate)
            let lpf2 = Self.lowPassBiquad(cutoffHz: cutoff, q: q2, sampleRate: sampleRate)

            let crossoverCoeffs = hpf + lpf1 + lpf2
            if let existing = crossoverSetup {
                vDSP_biquad_DestroySetupD(existing)
            }
            crossoverSetup = vDSP_biquad_CreateSetupD(crossoverCoeffs, crossoverSectionCount)
        }

        if force || abs(boost - configuredBoostDB) >= 0.02 {
            configuredBoostDB = boost

            // Separate Sub-55 Hz Low-Shelf Boost (0...12 dB) applied after pitch extraction
            let shelf = Self.lowShelfBiquad(shelfHz: 55.0, gainDB: boost, slope: 1.0, sampleRate: sampleRate)
            if let existing = shelfSetup {
                vDSP_biquad_DestroySetupD(existing)
            }
            shelfSetup = vDSP_biquad_CreateSetupD(shelf, shelfSectionCount)
        }
    }

    /// Returns `[b0, b1, b2, a1, a2]` normalized by `a0` for a 2nd-order low-pass biquad.
    static func lowPassBiquad(cutoffHz: Double, q: Double, sampleRate: Double) -> [Double] {
        let w0 = 2.0 * .pi * cutoffHz / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)

        let b0 = (1.0 - cosW0) * 0.5
        let b1 = 1.0 - cosW0
        let b2 = (1.0 - cosW0) * 0.5
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW0
        let a2 = 1.0 - alpha

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Returns `[b0, b1, b2, a1, a2]` normalized by `a0` for a 2nd-order high-pass biquad.
    static func highPassBiquad(cutoffHz: Double, q: Double, sampleRate: Double) -> [Double] {
        let w0 = 2.0 * .pi * cutoffHz / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)

        let b0 = (1.0 + cosW0) * 0.5
        let b1 = -(1.0 + cosW0)
        let b2 = (1.0 + cosW0) * 0.5
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW0
        let a2 = 1.0 - alpha

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Returns `[b0, b1, b2, a1, a2]` normalized by `a0` for a 2nd-order RBJ low-shelf biquad.
    static func lowShelfBiquad(shelfHz: Double, gainDB: Double, slope: Double = 1.0, sampleRate: Double) -> [Double] {
        if abs(gainDB) < 0.01 {
            return [1.0, 0.0, 0.0, 0.0, 0.0]
        }

        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * .pi * shelfHz / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = (sinW0 / 2.0) * sqrt((a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0)
        let beta = 2.0 * sqrt(a) * alpha

        let b0 = a * ((a + 1.0) - (a - 1.0) * cosW0 + beta)
        let b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0)
        let b2 = a * ((a + 1.0) - (a - 1.0) * cosW0 - beta)
        let a0 = (a + 1.0) + (a - 1.0) * cosW0 + beta
        let a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW0)
        let a2 = (a + 1.0) + (a - 1.0) * cosW0 - beta

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }
}
