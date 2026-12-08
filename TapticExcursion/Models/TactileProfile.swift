import Foundation

/// Selectable acoustic / tactile operating modes for the trackpad transducer.
enum TactileMode: String, CaseIterable, Identifiable, Sendable {
    case palm = "palm"
    case deskResonator = "deskResonator"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .palm:
            return "Palm Mode"
        case .deskResonator:
            return "Desk Resonator"
        case .custom:
            return "Custom"
        }
    }

    var subtitle: String {
        switch self {
        case .palm:
            return "Skin-Coupled Tactile"
        case .deskResonator:
            return "Tabletop Acoustic Coupling"
        case .custom:
            return "Manual Tuning"
        }
    }

    var shortSpec: String {
        switch self {
        case .palm:
            return "25–75 Hz · +4 dB · 65% cap"
        case .deskResonator:
            return "32–85 Hz · +7.5 dB · 95% cap"
        case .custom:
            return "User sliders"
        }
    }

    /// Preset DSP parameters for built-in modes.
    var presetParameters: DSPParameters {
        switch self {
        case .palm:
            return DSPParameters(
                lowPassCutoffHz: 75.0,
                activeBandMinHz: 25.0,
                activeBandMaxHz: 75.0,
                sub55BoostDB: 4.0,
                masterIntensity: 0.65,
                gainCeiling: 0.65
            )
        case .deskResonator:
            return DSPParameters(
                lowPassCutoffHz: 85.0,
                activeBandMinHz: 32.0,
                activeBandMaxHz: 85.0,
                sub55BoostDB: 7.5,
                masterIntensity: 0.95,
                gainCeiling: 0.95
            )
        case .custom:
            return DSPParameters(
                lowPassCutoffHz: 80.0,
                activeBandMinHz: 20.0,
                activeBandMaxHz: 80.0,
                sub55BoostDB: 5.0,
                masterIntensity: 0.80,
                gainCeiling: 0.80
            )
        }
    }
}

/// Real-time configurable DSP parameters passed lock-free to the sub-bass processor.
struct DSPParameters: Equatable, Sendable {
    /// 24 dB/octave Butterworth low-pass cutoff frequency (50 Hz – 120 Hz).
    var lowPassCutoffHz: Double

    /// Lower bound of dominant fundamental frequency search (20 Hz – 95 Hz).
    var activeBandMinHz: Double

    /// Upper bound of dominant fundamental frequency search (20 Hz – 95 Hz).
    var activeBandMaxHz: Double

    /// Sub-55 Hz low-shelf boost in dB (0 dB – 12 dB).
    var sub55BoostDB: Double

    /// Master user intensity control (0.0 – 1.0).
    var masterIntensity: Double

    /// Excursion ceiling (0.0 – 1.0) applied by the soft-knee limiter.
    var gainCeiling: Double

    static let cutoffRange: ClosedRange<Double> = 50.0...120.0
    static let boostRange: ClosedRange<Double> = 0.0...12.0
    static let intensityRange: ClosedRange<Double> = 0.0...1.0

    /// Effective soft-knee excursion ceiling, bounded to hardware-safe [0, 1].
    var effectiveCeiling: Double {
        min(1.0, max(0.0, min(masterIntensity, gainCeiling)))
    }

    /// Clamped pitch search window inside the 20–95 Hz sub-bass tracker band.
    var clampedPitchBand: ClosedRange<Double> {
        let lo = min(90.0, max(20.0, activeBandMinHz))
        let hi = min(95.0, max(lo + 5.0, min(activeBandMaxHz, lowPassCutoffHz)))
        return lo...hi
    }

    /// Checks whether current slider values match a named preset within slider quantization tolerance.
    func matchesPreset(_ mode: TactileMode) -> Bool {
        guard mode != .custom else { return false }
        let preset = mode.presetParameters
        return abs(lowPassCutoffHz - preset.lowPassCutoffHz) < 0.25
            && abs(sub55BoostDB - preset.sub55BoostDB) < 0.05
            && abs(masterIntensity - preset.masterIntensity) < 0.005
    }
}

/// Status of the CoreAudio Process Tap system audio capture.
enum AudioCaptureState: Equatable, Sendable {
    case stopped
    case starting
    case listeningSilent(everReceivedAudio: Bool)
    case active
    case permissionDenied
    case error(String)

    var label: String {
        switch self {
        case .stopped:
            return "Audio Tap Off"
        case .starting:
            return "Starting Tap…"
        case .listeningSilent(let everReceived):
            return everReceived ? "Listening (Quiet)" : "Listening (No Signal)"
        case .active:
            return "Capturing Audio"
        case .permissionDenied:
            return "Audio Permission Needed"
        case .error:
            return "Audio Tap Error"
        }
    }

    var isRunning: Bool {
        switch self {
        case .starting, .listeningSilent, .active:
            return true
        case .stopped, .permissionDenied, .error:
            return false
        }
    }
}

/// Status of the Force Touch trackpad actuator bridge.
enum ActuatorHardwareState: Equatable, Sendable {
    case notInitialized
    case ready(isBuiltIn: Bool, deviceID: UInt64)
    case unavailable(String)

    var label: String {
        switch self {
        case .notInitialized:
            return "Initializing Actuator…"
        case .ready(let isBuiltIn, _):
            return isBuiltIn ? "Built-in Force Touch" : "Magic Trackpad"
        case .unavailable:
            return "Trackpad Unavailable"
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// Live telemetry snapshot updated from the real-time DSP/actuator pipeline for the SwiftUI HUD.
struct TelemetrySnapshot: Equatable, Sendable {
    var trackedFrequencyHz: Double = 0.0
    var excursionLevel: Double = 0.0
    var rawSubBassRMS: Double = 0.0
    var transientBoost: Double = 0.0
    var thermalGain: Double = 1.0
    var isThermalThrottling: Bool = false
    var isTouchingTrackpad: Bool = false
    var activeTouchCount: Int = 0
    var isGatedByTouch: Bool = false
    var sampleRate: Double = 48_000.0
    var packetsPerSecond: Int = 0
}
