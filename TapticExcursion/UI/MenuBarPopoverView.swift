import SwiftUI

struct MenuBarPopoverView: View {
    @Bindable var controller: TapticExcursionController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            telemetryCard
            permissionBannerIfNeeded
            modeSelectorSection
            controlsSection
            touchGateSection
            calibrationSection
            Divider()
            footerSection
        }
        .padding(16)
        .frame(width: 348)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: controller.isEnabled
                                ? [Color.accentColor, Color.accentColor.opacity(0.75)]
                                : [Color.secondary.opacity(0.22), Color.secondary.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 32, height: 32)

                Image(systemName: "waveform.path")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(controller.isEnabled ? .white : .secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Taptic Excursion")
                    .font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 6, height: 6)
                    Text(statusSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Toggle("", isOn: $controller.isEnabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.regular)
                .accessibilityLabel("Enable Taptic Excursion")
        }
    }

    private var statusIndicatorColor: Color {
        if controller.isPlayingTestGlide {
            return .blue
        }
        switch controller.audioState {
        case .active:
            return controller.actuatorState.isReady ? .green : .orange
        case .listeningSilent:
            return controller.actuatorState.isReady ? .teal : .orange
        case .starting:
            return .yellow
        case .permissionDenied, .error:
            return .red
        case .stopped:
            return controller.actuatorState.isReady ? .secondary.opacity(0.6) : .orange
        }
    }

    private var statusSubtitle: String {
        if controller.isPlayingTestGlide {
            return "Playing 808 Test Glide…"
        }
        if !controller.actuatorState.isReady {
            return controller.actuatorState.label
        }
        return controller.audioState.label
    }

    // MARK: - Live Sub-Bass Telemetry Card

    private var telemetryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TRACKED SUB-BASS")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.5)

                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(formattedFrequency)
                            .font(.system(size: 24, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(controller.telemetry.trackedFrequencyHz > 0 ? .primary : .secondary)
                        Text("Hz")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("EXCURSION")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.5)

                    Text("\(Int((controller.telemetry.excursionLevel * 100.0).rounded()))%")
                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(excursionValueColor)
                }
            }

            // Live Excursion Meter Bar with soft-knee ceiling tick
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let fillFraction = min(1.0, max(0.0, controller.telemetry.excursionLevel))
                let ceilingFraction = min(1.0, max(0.0, controller.activeDSPParameters.effectiveCeiling))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.09))

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Color.cyan, Color.accentColor, Color.orange],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(fillFraction > 0.01 ? 6 : 0, width * fillFraction))
                        .animation(.linear(duration: 0.04), value: fillFraction)

                    // Ceiling marker tick
                    Rectangle()
                        .fill(Color.primary.opacity(0.45))
                        .frame(width: 1.5, height: 10)
                        .offset(x: max(0, min(width - 2, width * ceilingFraction - 1)))
                }
            }
            .frame(height: 8)

            // Telemetry status pills
            HStack(spacing: 6) {
                statusPill(
                    icon: controller.actuatorState.isReady ? "hand.tap.fill" : "exclamationmark.triangle.fill",
                    text: controller.actuatorState.label,
                    tint: controller.actuatorState.isReady ? .secondary : .orange
                )

                Spacer()

                if controller.telemetry.isThermalThrottling {
                    statusPill(
                        icon: "thermometer.high",
                        text: "Thermal \(Int((controller.telemetry.thermalGain * 100).rounded()))%",
                        tint: .orange
                    )
                } else if controller.requireTouchContact {
                    statusPill(
                        icon: controller.telemetry.isTouchingTrackpad ? "hand.raised.fill" : "hand.raised.slash",
                        text: controller.telemetry.isTouchingTrackpad ? "Contact" : "No Touch",
                        tint: controller.telemetry.isTouchingTrackpad ? .green : .secondary
                    )
                } else {
                    let band = controller.activeDSPParameters.clampedPitchBand
                    statusPill(
                        icon: "waveform",
                        text: "\(Int(band.lowerBound))–\(Int(band.upperBound)) Hz",
                        tint: .secondary
                    )
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                )
        )
    }

    private var formattedFrequency: String {
        let hz = controller.telemetry.trackedFrequencyHz
        guard hz >= 18.0 else { return "--.-" }
        return String(format: "%.1f", hz)
    }

    private var excursionValueColor: Color {
        if controller.telemetry.isThermalThrottling {
            return .orange
        }
        if controller.telemetry.excursionLevel > 0.85 {
            return .orange
        }
        if controller.telemetry.excursionLevel > 0.02 {
            return .accentColor
        }
        return .secondary
    }

    private func statusPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
    }

    // MARK: - Permission & Hardware Banners

    @ViewBuilder
    private var permissionBannerIfNeeded: some View {
        switch controller.audioState {
        case .permissionDenied:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("System Audio Recording Permission Needed")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text("Allow Taptic Excursion under System Settings → Privacy & Security → Screen & System Audio Recording, then toggle On again.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Audio Capture Settings") {
                    controller.openAudioCaptureSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )

        case .error(let message):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("Audio Capture Error")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.red.opacity(0.10))
            )

        case .listeningSilent(let everReceived) where !everReceived:
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text("Play music or grant System Audio Recording permission if audio stays silent.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Settings") {
                    controller.openAudioCaptureSettings()
                }
                .buttonStyle(.link)
                .font(.system(size: 10.5))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )

        default:
            if case .unavailable(let reason) = controller.actuatorState {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(reason)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Retry") {
                        controller.retryActuatorConnection()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }
        }
    }

    // MARK: - Mode Selector (Palm Mode / Desk Resonator / Custom badge)

    private var modeSelectorSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Acoustic Profile")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if controller.selectedMode == .custom {
                    Text("Custom")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                        .foregroundStyle(Color.accentColor)
                }
            }

            HStack(spacing: 8) {
                presetCard(mode: .palm, icon: "hand.point.up.left.fill")
                presetCard(mode: .deskResonator, icon: "speaker.wave.3.fill")
            }
        }
    }

    private func presetCard(mode: TactileMode, icon: String) -> some View {
        let isSelected = controller.selectedMode == mode
        return Button {
            controller.selectPreset(mode)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    Text(mode.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Text(mode.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(mode.shortSpec)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08),
                                lineWidth: 1
                            )
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - DSP Sliders

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            sliderRow(
                title: "Master Intensity",
                valueText: "\(Int((controller.masterIntensity * 100.0).rounded()))%",
                value: $controller.masterIntensity,
                range: DSPParameters.intensityRange,
                step: 0.01
            )

            sliderRow(
                title: "Low-Pass Cutoff",
                valueText: "\(Int(controller.lowPassCutoffHz.rounded())) Hz",
                value: $controller.lowPassCutoffHz,
                range: DSPParameters.cutoffRange,
                step: 1.0
            )

            sliderRow(
                title: "Sub-50 Hz Boost",
                valueText: String(format: "+%.1f dB", controller.sub55BoostDB),
                value: $controller.sub55BoostDB,
                range: DSPParameters.boostRange,
                step: 0.5
            )
        }
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
        }
    }

    // MARK: - Touch Contact Gate

    private var touchGateSection: some View {
        Toggle(isOn: $controller.requireTouchContact) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Require Touch Contact")
                    .font(.system(size: 12, weight: .medium))
                Text("Only vibrate when hands/fingers are on trackpad")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    // MARK: - Test 808 Glide Button

    private var calibrationSection: some View {
        Button {
            controller.triggerTest808Glide()
        } label: {
            ZStack(alignment: .leading) {
                if controller.isPlayingTestGlide {
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor.opacity(0.22))
                            .frame(width: geo.size.width * controller.testGlideProgress)
                            .animation(.linear(duration: 0.05), value: controller.testGlideProgress)
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: controller.isPlayingTestGlide ? "stop.circle.fill" : "waveform.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text(controller.isPlayingTestGlide
                         ? "Playing 808 Glide (65 Hz → 32 Hz)…"
                         : "Test 808 Glide (65 Hz → 32 Hz)")
                        .font(.system(size: 12, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
            }
        }
        .buttonStyle(.bordered)
        .tint(.accentColor)
        .disabled(!controller.actuatorState.isReady)
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Text("24 dB/oct LPF · Cycle-Locked Taptic Sync")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button("Quit") {
                controller.shutdownAndQuit()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}
