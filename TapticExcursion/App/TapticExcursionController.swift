import AppKit
import Darwin
import Foundation
import Observation
import os
import Synchronization

/// Latest real-time DSP analysis output consumed immediately by the 1× cycle-locked haptic synthesizer.
private struct HapticControlTarget {
    var frequencyHz: Double = 48.0
    var amplitude: Float = 0.0
    var transientSequence: UInt64 = 0
    var shouldActuate: Bool = false
    var updatedAtUptimeNs: UInt64 = 0
}

/// Event-driven, low-latency DSP + 1× cycle-locked haptic synthesizer pipeline.
///
/// Architecture:
/// 1. CoreAudio HAL writes samples into `LockFreeRingBuffer` and immediately triggers `dspWakeSource`
///    (wait-free `DispatchSourceUserDataOr`, zero polling delay).
/// 2. `dspQueue` processes 2.67 ms hops via `SubBassDSPProcessor` and wakes `synthQueue` immediately
///    whenever audio starts or a fresh kick transient hits.
/// 3. `synthQueue` runs a dedicated `mach_absolute_time()`-anchored 1× cycle-locked loop (`1 / f` + 1.5 ms bridge)
///    with zero double-slew and immediate transient retriggering for tight speaker lock.
final class HapticSubBassPipeline: @unchecked Sendable {
    private let ringBuffer: LockFreeRingBuffer
    private let actuator: TrackpadActuatorEngine

    private let dspQueue = DispatchQueue(label: "com.tapticexcursion.dsp-analysis", qos: .userInteractive)
    private let synthQueue = DispatchQueue(label: "com.tapticexcursion.haptic-synth", qos: .userInteractive)
    private let testGlideQueue = DispatchQueue(label: "com.tapticexcursion.test-glide", qos: .userInteractive)

    private let dspWakeSource: DispatchSourceUserDataOr
    private var silenceWatchdogTimer: DispatchSourceTimer?
    private let synthWakeSemaphore = DispatchSemaphore(value: 0)
    private var dspProcessor: SubBassDSPProcessor
    private var hopScratch: [Float]

    private var configLock = os_unfair_lock()
    private var currentParameters: DSPParameters
    private var requireTouchContact: Bool = false

    private var controlLock = os_unfair_lock()
    private var controlTarget = HapticControlTarget()

    private var telemetryLock = os_unfair_lock()
    private var latestTelemetry = TelemetrySnapshot()

    private var lastHopUptimeNs: UInt64 = 0
    private var transientCounter: UInt64 = 0
    private var previousTransientWasHigh: Bool = false
    private var previousShouldActuate: Bool = false

    private let pipelineRunning = Atomic<Bool>(false)
    private let synthLoopActive = Atomic<Bool>(false)
    private let testGlideRunning = Atomic<Bool>(false)
    private let testGlideCancelled = Atomic<Bool>(false)
    private let synthInterruptRequested = Atomic<Bool>(false)

    private let ticksPerSecond: Double

    init(
        ringBuffer: LockFreeRingBuffer,
        actuator: TrackpadActuatorEngine,
        initialParameters: DSPParameters
    ) {
        self.ringBuffer = ringBuffer
        self.actuator = actuator
        self.currentParameters = initialParameters
        self.dspProcessor = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: initialParameters)
        self.hopScratch = [Float](repeating: 0.0, count: self.dspProcessor.hopSize)

        self.dspWakeSource = DispatchSource.makeUserDataOrSource(queue: self.dspQueue)

        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        self.ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)

        self.dspWakeSource.setEventHandler { [weak self] in
            self?.drainAndAnalyzeHops()
        }
        self.dspWakeSource.resume()
    }

    deinit {
        stop()
        dspWakeSource.cancel()
    }

    func updateParameters(_ parameters: DSPParameters) {
        os_unfair_lock_lock(&configLock)
        currentParameters = parameters
        os_unfair_lock_unlock(&configLock)
    }

    func setRequireTouchContact(_ required: Bool) {
        os_unfair_lock_lock(&configLock)
        requireTouchContact = required
        os_unfair_lock_unlock(&configLock)
        _ = actuator.setTouchMonitoringEnabled(required)
    }

    /// Wait-free signal invoked directly from the CoreAudio HAL I/O callback when new samples arrive.
    func notifyAudioAvailable() {
        dspWakeSource.or(data: 1)
    }

    func updateSampleRate(_ newSampleRate: Double) {
        dspQueue.async { [weak self] in
            guard let self else { return }
            let clamped = max(16_000.0, newSampleRate)
            guard abs(clamped - self.dspProcessor.sampleRate) > 1.0 else { return }
            let params = self.snapshotParameters()
            self.dspProcessor = SubBassDSPProcessor(sampleRate: clamped, parameters: params)
            self.hopScratch = [Float](repeating: 0.0, count: self.dspProcessor.hopSize)
            self.updateTelemetry { $0.sampleRate = clamped }
        }
    }

    func start() {
        pipelineRunning.store(true, ordering: .releasing)
        synthInterruptRequested.store(false, ordering: .releasing)

        dspQueue.async { [weak self] in
            guard let self else { return }
            self.dspProcessor.resetState()
            self.ringBuffer.reset()
            self.lastHopUptimeNs = DispatchTime.now().uptimeNanoseconds
            self.previousTransientWasHigh = false
            self.previousShouldActuate = false
            self.publishControlTarget(HapticControlTarget())

            if self.silenceWatchdogTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: self.dspQueue)
                timer.schedule(deadline: .now() + .milliseconds(30), repeating: .milliseconds(30), leeway: .milliseconds(5))
                timer.setEventHandler { [weak self] in
                    self?.checkAudioSilenceWatchdog()
                }
                self.silenceWatchdogTimer = timer
                timer.resume()
            }
        }

        ensureSynthLoopRunning()
        synthWakeSemaphore.signal()
    }

    private func ensureSynthLoopRunning() {
        let (exchanged, _) = synthLoopActive.compareExchange(
            expected: false,
            desired: true,
            ordering: .acquiringAndReleasing
        )
        if exchanged {
            synthQueue.async { [weak self] in
                self?.runCycleLockedSynthLoop()
            }
        }
    }

    func stop() {
        pipelineRunning.store(false, ordering: .releasing)
        synthInterruptRequested.store(true, ordering: .releasing)
        publishControlTarget(HapticControlTarget())
        synthWakeSemaphore.signal()

        dspQueue.async { [weak self] in
            guard let self else { return }
            self.silenceWatchdogTimer?.cancel()
            self.silenceWatchdogTimer = nil
            self.dspProcessor.resetState()
            self.ringBuffer.reset()
            self.previousShouldActuate = false
            self.updateTelemetry { telemetry in
                telemetry.trackedFrequencyHz = 0
                telemetry.excursionLevel = 0
                telemetry.rawSubBassRMS = 0
                telemetry.transientBoost = 0
                telemetry.isThermalThrottling = false
                telemetry.thermalGain = 1.0
                telemetry.isGatedByTouch = false
                telemetry.packetsPerSecond = 0
            }
        }
    }

    func snapshotTelemetry() -> TelemetrySnapshot {
        os_unfair_lock_lock(&telemetryLock)
        let copy = latestTelemetry
        os_unfair_lock_unlock(&telemetryLock)
        return copy
    }

    // MARK: - Cycle-Locked Test 808 Glide (65 Hz -> 32 Hz, 2.0 s)

    func triggerTest808Glide(
        onProgress: @escaping @Sendable (Double, Bool) -> Void
    ) {
        if testGlideRunning.load(ordering: .acquiring) {
            testGlideCancelled.store(true, ordering: .releasing)
            return
        }

        testGlideRunning.store(true, ordering: .releasing)
        testGlideCancelled.store(false, ordering: .releasing)
        onProgress(0.0, true)

        testGlideQueue.async { [weak self] in
            guard let self else { return }
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

            defer {
                self.testGlideRunning.store(false, ordering: .releasing)
                self.testGlideCancelled.store(false, ordering: .releasing)
                self.updateTelemetry { telemetry in
                    telemetry.excursionLevel = 0
                    telemetry.trackedFrequencyHz = 0
                    telemetry.transientBoost = 0
                }
                onProgress(0.0, false)
            }

            _ = self.actuator.open()

            let totalDuration = 2.0
            let startTicks = mach_absolute_time()
            var elapsed = 0.0

            while elapsed < totalDuration && !self.testGlideCancelled.load(ordering: .acquiring) {
                let params = self.snapshotParameters()
                let progress = min(1.0, elapsed / totalDuration)

                // Crisp 808 kick transient dive (88 Hz -> 65 Hz over first 45 ms),
                // then smooth exponential sub-bass glide from 65 Hz down to 32 Hz.
                let frequencyHz: Double
                let isPunchPhase = elapsed < 0.045
                if isPunchPhase {
                    let punchProgress = elapsed / 0.045
                    frequencyHz = 88.0 * pow(65.0 / 88.0, punchProgress)
                } else {
                    let glideProgress = (elapsed - 0.045) / (totalDuration - 0.045)
                    frequencyHz = 65.0 * pow(32.0 / 65.0, glideProgress)
                }

                // Clean 1× full-cycle packet (`1 / f` + 1.5 ms IPC bridge).
                let stepSeconds = 1.0 / frequencyHz
                let packetDurationMs = stepSeconds * 1000.0 + 1.5

                let attack = min(1.0, elapsed / 0.012)
                let release = elapsed > (totalDuration - 0.22)
                    ? max(0.0, (totalDuration - elapsed) / 0.22)
                    : 1.0
                let subShelfBonus = frequencyHz < 55.0
                    ? pow(10.0, (params.sub55BoostDB * 0.25) / 20.0)
                    : 1.0

                let targetCeiling = params.effectiveCeiling > 0.04 ? params.effectiveCeiling : 0.65
                let rawAmplitude = 0.92 * attack * release * subShelfBonus * targetCeiling
                let limited = Float(SubBassDSPProcessor.softKneeLimit(rawAmplitude, ceiling: targetCeiling))

                // Pure symmetric bipolar sine packet (BaseWaveform Amplitude = 0.0).
                _ = self.actuator.playSinePacket(
                    frequencyHz: frequencyHz,
                    amplitude: limited,
                    durationMs: packetDurationMs
                )

                self.updateTelemetry { telemetry in
                    telemetry.trackedFrequencyHz = frequencyHz
                    telemetry.excursionLevel = Double(limited)
                    telemetry.rawSubBassRMS = Double(limited) * 0.4
                    telemetry.transientBoost = isPunchPhase ? 0.85 : 0.0
                    telemetry.isGatedByTouch = false
                }
                onProgress(progress, true)

                elapsed += stepSeconds
                let deadline = startTicks + UInt64(elapsed * self.ticksPerSecond)
                Self.waitUntil(deadline, ticksPerSecond: self.ticksPerSecond) {
                    self.testGlideCancelled.load(ordering: .acquiring)
                }
            }
        }
    }

    func cancelTestGlide() {
        testGlideCancelled.store(true, ordering: .releasing)
    }

    // MARK: - Thread 1: 100 Hz DSP Analysis Worker (Non-blocking)

    private func drainAndAnalyzeHops() {
        let hopSize = dspProcessor.hopSize

        guard !testGlideRunning.load(ordering: .acquiring) else {
            while ringBuffer.availableToRead >= hopSize {
                _ = hopScratch.withUnsafeMutableBufferPointer { dst in
                    guard let base = dst.baseAddress else { return 0 }
                    return ringBuffer.read(into: base, count: hopSize)
                }
            }
            return
        }

        guard pipelineRunning.load(ordering: .acquiring) else { return }

        let (params, touchRequired) = snapshotConfig()
        dspProcessor.updateParameters(params)

        let nowNs = DispatchTime.now().uptimeNanoseconds
        var latestOutput: DSPFrameOutput?

        // Drain all ready 2.67 ms hops immediately (fast vDSP + YIN ~0.015 ms/hop, never blocks on HID IPC).
        var drained = 0
        var newTransientTriggered = false
        while ringBuffer.availableToRead >= hopSize && drained < 16 {
            let readCount = hopScratch.withUnsafeMutableBufferPointer { dst -> Int in
                guard let base = dst.baseAddress else { return 0 }
                return ringBuffer.read(into: base, count: hopSize)
            }
            guard readCount == hopSize else { break }

            drained += 1
            lastHopUptimeNs = nowNs

            let output = dspProcessor.processFrame(hopScratch)
            latestOutput = output

            let isHighTransient = output.transientAmount > 0.38
            if isHighTransient && !previousTransientWasHigh {
                transientCounter &+= 1
                newTransientTriggered = true
            }
            previousTransientWasHigh = isHighTransient
        }

        if let output = latestOutput {
            let touchState = touchRequired ? actuator.currentTouchState(holdMilliseconds: 120.0) : TrackpadTouchState()
            let gatedByTouch = touchRequired && !touchState.isTouching
            let shouldActuateNow = output.shouldActuate && !gatedByTouch

            let target = HapticControlTarget(
                frequencyHz: output.dominantFrequencyHz,
                amplitude: output.limitedAmplitude,
                transientSequence: transientCounter,
                shouldActuate: shouldActuateNow,
                updatedAtUptimeNs: nowNs
            )
            publishControlTarget(target)

            // Wake synth immediately on idle -> active transition or fresh kick transient.
            if shouldActuateNow && (!previousShouldActuate || newTransientTriggered) {
                if newTransientTriggered {
                    synthInterruptRequested.store(true, ordering: .releasing)
                }
                synthWakeSemaphore.signal()
            }
            previousShouldActuate = shouldActuateNow

            updateTelemetry { telemetry in
                telemetry.trackedFrequencyHz = output.shouldActuate ? output.dominantFrequencyHz : 0.0
                telemetry.excursionLevel = gatedByTouch ? 0.0 : Double(output.limitedAmplitude)
                telemetry.rawSubBassRMS = Double(output.rawSubBassRMS)
                telemetry.transientBoost = Double(output.transientAmount)
                telemetry.thermalGain = Double(output.thermalGain)
                telemetry.isThermalThrottling = output.isThermalThrottling
                telemetry.isTouchingTrackpad = touchState.isTouching
                telemetry.activeTouchCount = touchState.activeContactCount
                telemetry.isGatedByTouch = gatedByTouch && output.shouldActuate
                telemetry.sampleRate = self.dspProcessor.sampleRate
            }
        }
    }

    private func checkAudioSilenceWatchdog() {
        guard pipelineRunning.load(ordering: .acquiring),
              !testGlideRunning.load(ordering: .acquiring) else { return }

        if ringBuffer.availableToRead >= dspProcessor.hopSize {
            drainAndAnalyzeHops()
            return
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        if nowNs >= lastHopUptimeNs && (nowNs - lastHopUptimeNs) > 45_000_000 {
            let (_, touchRequired) = snapshotConfig()
            let touchState = touchRequired ? actuator.currentTouchState(holdMilliseconds: 120.0) : TrackpadTouchState()
            previousShouldActuate = false
            publishControlTarget(HapticControlTarget())
            updateTelemetry { telemetry in
                telemetry.excursionLevel *= 0.72
                if telemetry.excursionLevel < 0.005 {
                    telemetry.excursionLevel = 0.0
                    telemetry.trackedFrequencyHz = 0.0
                }
                telemetry.isTouchingTrackpad = touchState.isTouching
                telemetry.activeTouchCount = touchState.activeContactCount
                telemetry.isGatedByTouch = false
                telemetry.packetsPerSecond = 0
            }
        }
    }

    // MARK: - Thread 2: Immediate 1× Cycle-Locked Haptic Synthesizer

    private func runCycleLockedSynthLoop() {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        defer {
            synthLoopActive.store(false, ordering: .releasing)
            if pipelineRunning.load(ordering: .acquiring) {
                ensureSynthLoopRunning()
            }
        }

        var nextCycleDeadline: UInt64 = 0
        var lastHandledTransient: UInt64 = 0
        var cyclesInWindow = 0
        var rateWindowStartNs = DispatchTime.now().uptimeNanoseconds

        while pipelineRunning.load(ordering: .acquiring) {
            if testGlideRunning.load(ordering: .acquiring) {
                nextCycleDeadline = 0
                usleep(3_000)
                continue
            }

            let target = snapshotControlTarget()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let isStale = target.updatedAtUptimeNs == 0
                || nowNs < target.updatedAtUptimeNs
                || (nowNs - target.updatedAtUptimeNs) > 60_000_000

            let shouldRun = target.shouldActuate && target.amplitude > 0.015 && !isStale

            if !shouldRun {
                nextCycleDeadline = 0
                synthInterruptRequested.store(false, ordering: .releasing)
                // Sleep event-driven until dspQueue signals audio start (zero polling latency!).
                _ = synthWakeSemaphore.wait(timeout: .now() + .milliseconds(25))
                continue
            }

            // Direct tracked frequency & full immediate amplitude (zero double-slew, zero muted entry).
            let activeFreqHz = min(95.0, max(20.0, target.frequencyHz))
            let periodSeconds = 1.0 / activeFreqHz
            let stepTicks = UInt64(periodSeconds * ticksPerSecond)
            let packetDurationMs = periodSeconds * 1000.0 + 1.5
            let cycleAmplitude = target.amplitude

            let isFreshTransient = target.transientSequence != lastHandledTransient
            lastHandledTransient = target.transientSequence
            synthInterruptRequested.store(false, ordering: .releasing)

            let nowTicks = mach_absolute_time()
            if nextCycleDeadline == 0 || isFreshTransient || nowTicks > nextCycleDeadline + (stepTicks / 2) {
                nextCycleDeadline = nowTicks
            }

            if actuator.playSinePacket(
                frequencyHz: activeFreqHz,
                amplitude: cycleAmplitude,
                durationMs: packetDurationMs
            ) {
                cyclesInWindow += 1
            }

            let elapsedRateNs = nowNs &- rateWindowStartNs
            if elapsedRateNs >= 500_000_000 {
                let rate = Int((Double(cyclesInWindow) / max(0.1, Double(elapsedRateNs) / 1e9)).rounded())
                cyclesInWindow = 0
                rateWindowStartNs = nowNs
                updateTelemetry { $0.packetsPerSecond = rate }
            }

            let minGuardTicks = nextCycleDeadline + UInt64(0.007 * ticksPerSecond)
            nextCycleDeadline += stepTicks
            Self.waitUntil(nextCycleDeadline, ticksPerSecond: ticksPerSecond) {
                if !self.pipelineRunning.load(ordering: .acquiring)
                    || self.testGlideRunning.load(ordering: .acquiring) {
                    return true
                }
                // Allow a brand-new kick transient to retrigger immediately after a 7 ms safety guard
                // (cuts kick lag from up to 31 ms down to ~7 ms without mid-cycle buzz during sustain).
                if self.synthInterruptRequested.load(ordering: .acquiring)
                    && mach_absolute_time() >= minGuardTicks {
                    return true
                }
                return false
            }
        }
    }

    // MARK: - Synchronization Helpers

    private func snapshotParameters() -> DSPParameters {
        os_unfair_lock_lock(&configLock)
        let copy = currentParameters
        os_unfair_lock_unlock(&configLock)
        return copy
    }

    private func snapshotConfig() -> (DSPParameters, Bool) {
        os_unfair_lock_lock(&configLock)
        let result = (currentParameters, requireTouchContact)
        os_unfair_lock_unlock(&configLock)
        return result
    }

    private func publishControlTarget(_ target: HapticControlTarget) {
        os_unfair_lock_lock(&controlLock)
        controlTarget = target
        os_unfair_lock_unlock(&controlLock)
    }

    private func snapshotControlTarget() -> HapticControlTarget {
        os_unfair_lock_lock(&controlLock)
        let copy = controlTarget
        os_unfair_lock_unlock(&controlLock)
        return copy
    }

    private func updateTelemetry(_ mutate: (inout TelemetrySnapshot) -> Void) {
        os_unfair_lock_lock(&telemetryLock)
        mutate(&latestTelemetry)
        os_unfair_lock_unlock(&telemetryLock)
    }

    private static func waitUntil(
        _ targetTicks: UInt64,
        ticksPerSecond: Double,
        shouldInterrupt: () -> Bool
    ) {
        let spinMargin = UInt64(0.0012 * ticksPerSecond)
        let maxSleepChunk = UInt64(0.003 * ticksPerSecond)
        while !shouldInterrupt() {
            let now = mach_absolute_time()
            if now >= targetTicks { return }
            let remaining = targetTicks - now
            if remaining > spinMargin {
                let sleepTicks = min(remaining - spinMargin, maxSleepChunk)
                let sleepMicros = useconds_t(Double(sleepTicks) / ticksPerSecond * 1_000_000.0)
                if sleepMicros > 0 {
                    usleep(sleepMicros)
                }
            }
        }
    }
}

/// Main-actor coordinator exposed to SwiftUI views for Taptic Excursion.
@MainActor
@Observable
final class TapticExcursionController {

    // MARK: - User Controls

    var isEnabled: Bool = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled {
                startEngine()
            } else {
                stopEngine()
            }
        }
    }

    var selectedMode: TactileMode = .palm

    var masterIntensity: Double = TactileMode.palm.presetParameters.masterIntensity {
        didSet { handleManualSliderChange() }
    }

    var lowPassCutoffHz: Double = TactileMode.palm.presetParameters.lowPassCutoffHz {
        didSet { handleManualSliderChange() }
    }

    var sub55BoostDB: Double = TactileMode.palm.presetParameters.sub55BoostDB {
        didSet { handleManualSliderChange() }
    }

    var requireTouchContact: Bool = false {
        didSet {
            pipeline.setRequireTouchContact(requireTouchContact)
        }
    }

    // MARK: - Live Status & Telemetry

    var audioState: AudioCaptureState = .stopped
    var actuatorState: ActuatorHardwareState = .notInitialized
    var telemetry: TelemetrySnapshot = TelemetrySnapshot()
    var isPlayingTestGlide: Bool = false
    var testGlideProgress: Double = 0.0

    // MARK: - Subsystems

    private let ringBuffer: LockFreeRingBuffer
    private let actuatorEngine: TrackpadActuatorEngine
    private let audioTapEngine: SystemAudioTapEngine
    private let pipeline: HapticSubBassPipeline
    private var uiRefreshTimer: Timer?
    private var isApplyingPreset: Bool = false

    init() {
        let buffer = LockFreeRingBuffer(minimumCapacity: 16_384)
        let actuator = TrackpadActuatorEngine()
        let audioTap = SystemAudioTapEngine(ringBuffer: buffer)
        let initialParams = TactileMode.palm.presetParameters
        let hapticPipeline = HapticSubBassPipeline(
            ringBuffer: buffer,
            actuator: actuator,
            initialParameters: initialParams
        )

        self.ringBuffer = buffer
        self.actuatorEngine = actuator
        self.audioTapEngine = audioTap
        self.pipeline = hapticPipeline

        // Open Force Touch trackpad actuator immediately so hardware readiness & Test 808 Glide work right away.
        self.actuatorState = actuator.open()

        audioTap.onStateChange = { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.audioState = newState
                if case .permissionDenied = newState {
                    self?.isEnabled = false
                }
            }
        }

        audioTap.onSampleRateChange = { [weak hapticPipeline] sampleRate in
            hapticPipeline?.updateSampleRate(sampleRate)
        }

        audioTap.onAudioWritten = { [weak hapticPipeline] in
            hapticPipeline?.notifyAudioAvailable()
        }

        startTelemetryTimer()
    }

    // MARK: - Mode Selection & Parameters

    func selectPreset(_ mode: TactileMode) {
        guard mode != .custom else { return }
        let preset = mode.presetParameters
        isApplyingPreset = true
        selectedMode = mode
        masterIntensity = preset.masterIntensity
        lowPassCutoffHz = preset.lowPassCutoffHz
        sub55BoostDB = preset.sub55BoostDB
        isApplyingPreset = false
        pushDSPParameters()
    }

    var activeDSPParameters: DSPParameters {
        let minHz: Double
        let maxHz: Double
        let ceiling: Double

        switch selectedMode {
        case .palm:
            let p = TactileMode.palm.presetParameters
            minHz = p.activeBandMinHz
            maxHz = p.activeBandMaxHz
            ceiling = p.gainCeiling
        case .deskResonator:
            let p = TactileMode.deskResonator.presetParameters
            minHz = p.activeBandMinHz
            maxHz = p.activeBandMaxHz
            ceiling = p.gainCeiling
        case .custom:
            minHz = 20.0
            maxHz = min(95.0, lowPassCutoffHz)
            ceiling = masterIntensity
        }

        return DSPParameters(
            lowPassCutoffHz: lowPassCutoffHz,
            activeBandMinHz: minHz,
            activeBandMaxHz: maxHz,
            sub55BoostDB: sub55BoostDB,
            masterIntensity: masterIntensity,
            gainCeiling: ceiling
        )
    }

    private func handleManualSliderChange() {
        guard !isApplyingPreset else { return }
        let params = activeDSPParameters
        if params.matchesPreset(.palm) {
            selectedMode = .palm
        } else if params.matchesPreset(.deskResonator) {
            selectedMode = .deskResonator
        } else {
            selectedMode = .custom
        }
        pushDSPParameters()
    }

    private func pushDSPParameters() {
        pipeline.updateParameters(activeDSPParameters)
    }

    // MARK: - Engine Lifecycle

    private func startEngine() {
        actuatorState = actuatorEngine.open()
        pipeline.setRequireTouchContact(requireTouchContact)
        pushDSPParameters()
        pipeline.start()
        audioTapEngine.start()
    }

    private func stopEngine() {
        audioTapEngine.stop()
        pipeline.stop()
    }

    func retryActuatorConnection() {
        actuatorEngine.close()
        actuatorState = actuatorEngine.open()
        if requireTouchContact {
            _ = actuatorEngine.setTouchMonitoringEnabled(true)
        }
    }

    func triggerTest808Glide() {
        if !actuatorState.isReady {
            actuatorState = actuatorEngine.open()
        }
        pushDSPParameters()
        pipeline.triggerTest808Glide { [weak self] progress, playing in
            Task { @MainActor [weak self] in
                self?.testGlideProgress = progress
                self?.isPlayingTestGlide = playing
            }
        }
    }

    func openAudioCaptureSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    func shutdownAndQuit() {
        uiRefreshTimer?.invalidate()
        uiRefreshTimer = nil
        pipeline.cancelTestGlide()
        audioTapEngine.stop()
        pipeline.stop()
        actuatorEngine.close()
        NSApplication.shared.terminate(nil)
    }

    // MARK: - UI Telemetry Refresh (~30 Hz)

    private func startTelemetryTimer() {
        uiRefreshTimer?.invalidate()
        uiRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry = self.pipeline.snapshotTelemetry()
                if self.isEnabled, let liveState = self.audioTapEngine.evaluateLiveSignalState() {
                    self.audioState = liveState
                }
            }
        }
    }
}
