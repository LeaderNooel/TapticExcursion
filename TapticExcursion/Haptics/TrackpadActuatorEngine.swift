import CoreFoundation
import Darwin
import Foundation
import IOKit
import os

/// Snapshot of capacitive touch contact on the active Force Touch trackpad.
struct TrackpadTouchState: Equatable, Sendable {
    var isTouching: Bool = false
    var activeContactCount: Int = 0
    var lastTouchUptimeNanoseconds: UInt64 = 0
}

/// Shared lock-protected storage for the C `@convention(c)` MultitouchSupport callback.
private final class TouchContactRegistry: @unchecked Sendable {
    static let shared = TouchContactRegistry()

    private var lock = os_unfair_lock()
    private var state = TrackpadTouchState()

    func update(activeCount: Int) {
        let now = DispatchTime.now().uptimeNanoseconds
        os_unfair_lock_lock(&lock)
        state.isTouching = activeCount > 0
        state.activeContactCount = activeCount
        if activeCount > 0 {
            state.lastTouchUptimeNanoseconds = now
        }
        os_unfair_lock_unlock(&lock)
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        state = TrackpadTouchState()
        os_unfair_lock_unlock(&lock)
    }

    func snapshot(holdNanoseconds: UInt64 = 120_000_000) -> TrackpadTouchState {
        let now = DispatchTime.now().uptimeNanoseconds
        os_unfair_lock_lock(&lock)
        var copy = state
        os_unfair_lock_unlock(&lock)

        if !copy.isTouching, copy.lastTouchUptimeNanoseconds > 0, now >= copy.lastTouchUptimeNanoseconds {
            if now - copy.lastTouchUptimeNanoseconds <= holdNanoseconds {
                copy.isTouching = true
            }
        }
        return copy
    }
}

/// C-callable MultitouchSupport contact frame callback.
/// Record layout (verified against MultitouchSupport / nospeaker):
/// - Stride: 96 bytes per touch point
/// - Byte offset 20 (Int32): touch state (3 = touching, 4 = active, 5 = lifting/lingering)
private let multitouchContactFrameCallback: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32 = { _, data, count, _, _ in
    var activeCount = 0
    if let data, count > 0 {
        let total = Int(count)
        for index in 0..<total {
            let record = data.advanced(by: index * 96)
            let state = record.load(fromByteOffset: 20, as: Int32.self)
            if (3...5).contains(state) {
                activeCount += 1
            }
        }
    }
    TouchContactRegistry.shared.update(activeCount: activeCount)
    return 0
}

/// Clean Swift bridge over Apple's private `MultitouchSupport.framework` loaded dynamically at runtime.
/// Drives the Force Touch trackpad Taptic Engine with custom sine-wave actuation packets via
/// `MTActuationCreateFromDictionary` + `MTActuationActuate`, without disabling SIP or linking private libraries.
final class TrackpadActuatorEngine: @unchecked Sendable {

    struct SineTone: Sendable {
        var frequencyHz: Double
        var relativeAmplitude: Double
    }

    // MARK: - Private MultitouchSupport C Function Signatures

    private typealias MTDeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias MTDeviceGetDeviceIDFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias MTDeviceIsBuiltInFn = @convention(c) (UnsafeMutableRawPointer) -> Bool
    private typealias MTActuatorCreateFromDeviceIDFn = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias MTActuatorOpenFn = @convention(c) (CFTypeRef) -> Int32
    private typealias MTActuatorCloseFn = @convention(c) (CFTypeRef) -> Int32
    private typealias MTActuationCreateFromDictionaryFn = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    private typealias MTActuationActuateFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32
    private typealias MTContactFrameCallbackFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias MTRegisterContactFrameCallbackFn = @convention(c) (UnsafeMutableRawPointer, MTContactFrameCallbackFn) -> Void
    private typealias MTUnregisterContactFrameCallbackFn = @convention(c) (UnsafeMutableRawPointer, MTContactFrameCallbackFn) -> Void
    private typealias MTDeviceStartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias MTDeviceStopFn = @convention(c) (UnsafeMutableRawPointer) -> Void

    private struct Symbols {
        let handle: UnsafeMutableRawPointer
        let createList: MTDeviceCreateListFn
        let getDeviceID: MTDeviceGetDeviceIDFn
        let isBuiltIn: MTDeviceIsBuiltInFn?
        let actuatorCreate: MTActuatorCreateFromDeviceIDFn
        let actuatorOpen: MTActuatorOpenFn
        let actuatorClose: MTActuatorCloseFn
        let actuationCreate: MTActuationCreateFromDictionaryFn
        let actuationActuate: MTActuationActuateFn
        let registerCallback: MTRegisterContactFrameCallbackFn?
        let unregisterCallback: MTUnregisterContactFrameCallbackFn?
        let deviceStart: MTDeviceStartFn?
        let deviceStop: MTDeviceStopFn?

        static func load() -> Symbols? {
            let frameworkPath = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
            guard let handle = dlopen(frameworkPath, RTLD_NOW) else {
                return nil
            }

            func resolve<T>(_ name: String, as _: T.Type) -> T? {
                guard let pointer = dlsym(handle, name) else { return nil }
                return unsafeBitCast(pointer, to: T.self)
            }

            guard
                let createList = resolve("MTDeviceCreateList", as: MTDeviceCreateListFn.self),
                let getDeviceID = resolve("MTDeviceGetDeviceID", as: MTDeviceGetDeviceIDFn.self),
                let actuatorCreate = resolve("MTActuatorCreateFromDeviceID", as: MTActuatorCreateFromDeviceIDFn.self),
                let actuatorOpen = resolve("MTActuatorOpen", as: MTActuatorOpenFn.self),
                let actuatorClose = resolve("MTActuatorClose", as: MTActuatorCloseFn.self),
                let actuationCreate = resolve("MTActuationCreateFromDictionary", as: MTActuationCreateFromDictionaryFn.self),
                let actuationActuate = resolve("MTActuationActuate", as: MTActuationActuateFn.self)
            else {
                return nil
            }

            return Symbols(
                handle: handle,
                createList: createList,
                getDeviceID: getDeviceID,
                isBuiltIn: resolve("MTDeviceIsBuiltIn", as: MTDeviceIsBuiltInFn.self),
                actuatorCreate: actuatorCreate,
                actuatorOpen: actuatorOpen,
                actuatorClose: actuatorClose,
                actuationCreate: actuationCreate,
                actuationActuate: actuationActuate,
                registerCallback: resolve("MTRegisterContactFrameCallback", as: MTRegisterContactFrameCallbackFn.self),
                unregisterCallback: resolve("MTUnregisterContactFrameCallback", as: MTUnregisterContactFrameCallbackFn.self),
                deviceStart: resolve("MTDeviceStart", as: MTDeviceStartFn.self),
                deviceStop: resolve("MTDeviceStop", as: MTDeviceStopFn.self)
            )
        }
    }

    // MARK: - Instance State

    private var lock = os_unfair_lock()
    private let symbols: Symbols?
    private var retainedDevices: CFArray?
    private var matchedDevicePointer: UnsafeMutableRawPointer?
    private var retainedActuator: CFTypeRef?
    private var actuatorPointer: UnsafeMutableRawPointer?
    private var activeDeviceID: UInt64 = 0
    private var activeIsBuiltIn: Bool = false
    private var touchMonitoringActive: Bool = false
    private var hardwareState: ActuatorHardwareState = .notInitialized

    init() {
        self.symbols = Symbols.load()
    }

    deinit {
        close()
    }

    // MARK: - Lifecycle

    /// Opens the preferred Force Touch trackpad actuator (prefers built-in MacBook trackpad,
    /// falling back to a connected Magic Trackpad 2+).
    @discardableResult
    func open(preferExternal: Bool = false) -> ActuatorHardwareState {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if case .ready = hardwareState, actuatorPointer != nil {
            return hardwareState
        }

        guard let symbols else {
            let state = ActuatorHardwareState.unavailable("MultitouchSupport.framework symbols unavailable on this macOS version.")
            hardwareState = state
            return state
        }

        guard let list = symbols.createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
            let state = ActuatorHardwareState.unavailable("No Force Touch trackpad detected.")
            hardwareState = state
            return state
        }

        struct Candidate {
            let pointer: UnsafeMutableRawPointer
            let deviceID: UInt64
            let isBuiltIn: Bool
        }

        var candidates: [Candidate] = []
        let count = CFArrayGetCount(list)
        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let devPtr = UnsafeMutableRawPointer(mutating: raw)
            var deviceID: UInt64 = 0
            if symbols.getDeviceID(devPtr, &deviceID) == 0 {
                let builtIn = symbols.isBuiltIn?(devPtr) ?? false
                candidates.append(Candidate(pointer: devPtr, deviceID: deviceID, isBuiltIn: builtIn))
            }
        }

        let orderedCandidates = candidates.sorted { lhs, rhs in
            preferExternal ? (!lhs.isBuiltIn && rhs.isBuiltIn) : (lhs.isBuiltIn && !rhs.isBuiltIn)
        }

        for candidate in orderedCandidates {
            if let ref = symbols.actuatorCreate(candidate.deviceID)?.takeRetainedValue(),
               symbols.actuatorOpen(ref) == 0 {
                retainedDevices = list
                matchedDevicePointer = candidate.pointer
                retainedActuator = ref
                actuatorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
                activeDeviceID = candidate.deviceID
                activeIsBuiltIn = candidate.isBuiltIn
                let state = ActuatorHardwareState.ready(isBuiltIn: candidate.isBuiltIn, deviceID: candidate.deviceID)
                hardwareState = state
                return state
            }
        }

        let state = ActuatorHardwareState.unavailable("Trackpad found, but no Force Touch haptic actuator could be opened.")
        hardwareState = state
        return state
    }

    /// Closes the actuator and stops any active capacitive touch callback.
    func close() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        stopTouchMonitoringLocked()

        if let symbols, let actuator = retainedActuator {
            _ = symbols.actuatorClose(actuator)
        }
        retainedActuator = nil
        actuatorPointer = nil
        matchedDevicePointer = nil
        retainedDevices = nil
        activeDeviceID = 0
        activeIsBuiltIn = false
        hardwareState = .notInitialized
    }

    var currentHardwareState: ActuatorHardwareState {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return hardwareState
    }

    // MARK: - Capacitive Touch Awareness

    /// Enables or disables live MultitouchSupport capacitive contact monitoring on the active trackpad.
    @discardableResult
    func setTouchMonitoringEnabled(_ enabled: Bool) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if enabled {
            return startTouchMonitoringLocked()
        } else {
            stopTouchMonitoringLocked()
            return true
        }
    }

    /// Returns the current capacitive touch state (with brief release hysteresis so light palm contact doesn't chatter).
    func currentTouchState(holdMilliseconds: Double = 120.0) -> TrackpadTouchState {
        let holdNs = UInt64(max(0.0, holdMilliseconds) * 1_000_000.0)
        return TouchContactRegistry.shared.snapshot(holdNanoseconds: holdNs)
    }

    private func startTouchMonitoringLocked() -> Bool {
        if touchMonitoringActive { return true }
        guard
            let symbols,
            let registerCallback = symbols.registerCallback,
            let deviceStart = symbols.deviceStart,
            let devPtr = matchedDevicePointer
        else {
            return false
        }
        TouchContactRegistry.shared.reset()
        registerCallback(devPtr, multitouchContactFrameCallback)
        deviceStart(devPtr, 0)
        touchMonitoringActive = true
        return true
    }

    private func stopTouchMonitoringLocked() {
        guard touchMonitoringActive else { return }
        if let symbols, let devPtr = matchedDevicePointer {
            symbols.unregisterCallback?(devPtr, multitouchContactFrameCallback)
            symbols.deviceStop?(devPtr)
        }
        TouchContactRegistry.shared.reset()
        touchMonitoringActive = false
    }

    // MARK: - Sine-Wave Packet Dispatch

    /// Dispatches a single sub-bass sine-wave packet to the Force Touch Taptic Engine.
    /// - Parameters:
    ///   - frequencyHz: Target fundamental frequency in Hz (clamped to 18...250 Hz for clean tactile motion).
    ///   - amplitude: Normalized excursion level in 0.0...1.0 (never exceeds hardware maximum).
    ///   - durationMs: Packet duration in milliseconds (typically one full cycle: `1000 / frequencyHz`).
    @discardableResult
    func playSinePacket(frequencyHz: Double, amplitude: Float, durationMs: Double? = nil) -> Bool {
        let cycleMs = durationMs ?? (1000.0 / max(20.0, frequencyHz))
        return playTones(
            [SineTone(frequencyHz: frequencyHz, relativeAmplitude: 1.0)],
            durationMs: cycleMs,
            level: amplitude
        )
    }

    /// Dispatches a composite smooth packet combining an optional round `Gaussian` base thump
    /// and pure `Sine` tones. Total normalized weight (`baseGaussianWeight + sum(toneWeights)`)
    /// is always scaled to 1.0 so the haptic driver never clips or stalls.
    @discardableResult
    func playTones(
        _ tones: [SineTone],
        durationMs: Double,
        level: Float,
        baseGaussianWeight: Double = 0.0
    ) -> Bool {
        let clampedLevel = min(1.0, max(0.0, level))
        let clampedBase = max(0.0, baseGaussianWeight)
        guard clampedLevel > 0.001, (!tones.isEmpty || clampedBase > 0.001) else { return false }

        let clampedDuration = min(65.0, max(4.0, durationMs))

        os_unfair_lock_lock(&lock)
        guard let symbols, let actuatorPointer else {
            os_unfair_lock_unlock(&lock)
            return false
        }

        let toneSum = tones.reduce(0.0) { $0 + max(0.0, $1.relativeAmplitude) }
        let totalWeight = max(clampedBase + toneSum, 0.0001)
        let normalizedBase = clampedBase / totalWeight

        let toneDictionaries: [[String: Any]] = tones.compactMap { tone in
            let amp = max(0.0, tone.relativeAmplitude) / totalWeight
            guard amp > 0.0001 else { return nil }
            let safeHz = min(400.0, max(18.0, tone.frequencyHz))
            return [
                "Type": "Sine",
                "Amplitude": amp,
                "DurationMS": clampedDuration,
                "DelayMS": 0.0,
                "FrequencykHz": safeHz / 1000.0
            ]
        }

        var shape: [String: Any] = [
            "BaseWaveform": [
                "Type": "Gaussian",
                "Amplitude": normalizedBase,
                "DurationMS": clampedDuration
            ]
        ]
        if !toneDictionaries.isEmpty {
            shape["Tones"] = toneDictionaries
        }

        guard let actuation = symbols.actuationCreate(shape as CFDictionary, 0) else {
            os_unfair_lock_unlock(&lock)
            return false
        }

        let status = symbols.actuationActuate(actuation, actuatorPointer, 0, clampedLevel, 0)
        Unmanaged<AnyObject>.fromOpaque(actuation).release()
        os_unfair_lock_unlock(&lock)

        return status == 0
    }
}
