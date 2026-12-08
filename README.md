# Taptic Excursion

A native macOS menu-bar application in Swift that turns a MacBook's Force Touch trackpad into a real-time tactile sub-bass transducer alongside the built-in speakers.

## Features

- **CoreAudio Process Tap (`SystemAudioTapEngine`):** Captures system output audio in real time via `AudioHardwareCreateProcessTap` / `CATapDescription` (unmuted, low-latency 64-frame target buffer) with zero virtual audio drivers.
- **Real-Time Sub-Bass DSP (`SubBassDSPProcessor`):**
  - 16 Hz subsonic high-pass filter + 24 dB/octave Butterworth low-pass crossover (50–120 Hz) via `Accelerate / vDSP` (`vDSP_biquadD`).
  - Time-domain YIN fundamental pitch tracker (`vDSP_distancesq` + parabolic lag interpolation) running on the flat crossover output (20–95 Hz) so 808 pitch glides and harmonics lock tightly.
  - Configurable Sub-55 Hz low-shelf boost (0–12 dB), kick transient onset detection, `tanh` soft-knee excursion limiter, and a >85% / 12 s thermal duty-cycle governor.
- **Cycle-Locked Haptic Synthesizer (`TrackpadActuatorEngine` & `HapticSubBassPipeline`):**
  - Dynamically loads Apple's `MultitouchSupport.framework` at runtime (`MTActuationCreateFromDictionary` + `MTActuationActuate`) with no external dependencies and without disabling SIP.
  - Event-driven `DispatchSourceUserDataOr` + `mach_absolute_time()`-anchored 1× cycle-locked actuation (`1 / f`) for tight speaker sync.
  - Optional capacitive touch awareness (**Require Touch Contact**) using `MTRegisterContactFrameCallback`.
- **Menu-Bar UI (`MenuBarExtra`):**
  - Live tracked sub-bass frequency (Hz) and excursion meter.
  - **Palm Mode** (25–75 Hz, +4.0 dB, 65% cap) and **Desk Resonator** (32–85 Hz, +7.5 dB, 95% cap) presets, plus automatic **Custom** state.
  - Built-in **Test 808 Glide (65 Hz → 32 Hz)** sweep for instant calibration.

## Requirements

- Mac with Apple Silicon (`arm64`) and a Force Touch trackpad (built-in MacBook trackpad or Magic Trackpad 2+)
- **macOS 15.0 (Sequoia)** or later
- Xcode / Swift 6 Command Line Tools (to build from source)

## Build & Run

```sh
./build.sh
open TapticExcursion.app
```

On first launch, macOS will prompt for **System Audio Recording** permission (**System Settings → Privacy & Security → Screen & System Audio Recording**).

## Credits

- Built with **Antigravity** (**Gemini 4 Hydrogen**) in collaboration with [@LeaderNooel](https://github.com/LeaderNooel).
- Haptic `MultitouchSupport` actuation bridge inspired by [os6/nospeaker](https://github.com/os6/nospeaker).
