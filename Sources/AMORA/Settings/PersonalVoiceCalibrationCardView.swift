import SwiftUI

/// Siri-Style Interactive Voice Enrollment Card.
/// Displays live 5-step microphone recording progress with strict phrase rejection feedback,
/// animated audio level meter, and Step 6 live voice verification.
public struct PersonalVoiceCalibrationCardView: View {
    @Bindable var calibration = PersonalVoiceCalibrationService.shared
    @State private var pulseGlow = false
    @State private var shakeOffset: CGFloat = 0

    public init(calibration: PersonalVoiceCalibrationService = .shared) {
        self.calibration = calibration
    }

    private var isCompleteOrVerified: Bool {
        calibration.liveVerified || calibration.stepStatus == "Complete!"
    }

    private var completedStepsCount: Int {
        if calibration.isLiveVerifying || isCompleteOrVerified {
            return 5
        }
        return calibration.promptScores.count
    }

    public var body: some View {
        VStack(spacing: 16) {
            // Header: Siri-style Title and Step count
            HStack(alignment: .center) {
                Label("Personal Voice Enrollment", systemImage: "waveform.badge.mic")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)

                Spacer()

                if calibration.liveVerified {
                    Text("Verified")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.18))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                } else if calibration.isLiveVerifying {
                    Text("Live Check")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.18))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                } else if isCompleteOrVerified {
                    Text("Enrolled")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.18))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                } else {
                    Text("Sample \(min(5, calibration.currentStepIndex + 1)) of 5")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.18))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                }
            }

            // Step Progress Circles (Steps 1–5)
            HStack(spacing: 8) {
                ForEach(0..<5, id: \.self) { index in
                    ZStack {
                        if index < completedStepsCount {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 26, height: 26)
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        } else if index == calibration.currentStepIndex && !calibration.isLiveVerifying && !isCompleteOrVerified {
                            Circle()
                                .fill(Color.accentColor.opacity(0.2))
                                .frame(width: 26, height: 26)
                            Circle()
                                .stroke(calibration.rejectionReason != nil ? Color.orange : Color.accentColor, lineWidth: 2)
                                .frame(width: 26, height: 26)
                                .scaleEffect(pulseGlow && calibration.isCalibrating ? 1.08 : 1.0)
                                .animation(
                                    calibration.isCalibrating ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true) : .default,
                                    value: pulseGlow && calibration.isCalibrating
                                )
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(calibration.rejectionReason != nil ? Color.orange : Color.accentColor)
                        } else {
                            Circle()
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: 26, height: 26)
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if index < 4 {
                        Rectangle()
                            .fill(index < completedStepsCount ? Color.green : Color.primary.opacity(0.12))
                            .frame(height: 2)
                    }
                }
            }
            .padding(.vertical, 2)
            .onAppear {
                pulseGlow = true
            }

            // Large Clear Prompt Text / Step 6 Live Verification
            VStack(spacing: 6) {
                if calibration.liveVerified {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text("Verified! AMORA recognized your voice")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundStyle(.green)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.14))
                    .clipShape(Capsule())

                    if let threshold = calibration.calibratedThreshold {
                        Text("Speaker voiceprint & threshold (\(String(format: "%.2f", threshold))) active.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if calibration.isLiveVerifying {
                    Text("Almost done — say \"Hey Amora\" to test")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)

                    Text("Listening with your personal speaker voiceprint...")
                        .font(.caption)
                        .foregroundStyle(.blue)
                } else if isCompleteOrVerified {
                    Text("Voice Profile Calibrated!")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    if let threshold = calibration.calibratedThreshold {
                        Text("Personal sensitivity adapted to \(String(format: "%.2f", threshold)) with speaker voiceprint.")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                } else {
                    Text("Say \"\(calibration.currentPromptText)\"")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)

                    Text(calibration.currentPromptInstructions)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if let rejection = calibration.rejectionReason {
                        Label(rejection, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(Color.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.orange.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        Text(calibration.stepStatus)
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }

                if let error = calibration.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .offset(x: shakeOffset)
            .padding(.vertical, 4)

            // Animated Real-Time Live Microphone Meter
            if !calibration.liveVerified && calibration.stepStatus != "Complete!" {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: "mic.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(calibration.isLiveVerifying ? "Live Wake Detection" : "Microphone Input")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if calibration.liveAudioLevel > 0.05 {
                            Text("\(Int(calibration.liveAudioLevel * 100))%")
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: calibration.rejectionReason != nil
                                            ? [.orange, .red]
                                            : [.blue, .purple, .pink],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(6, geo.size.width * CGFloat(min(1.0, calibration.liveAudioLevel))))
                                .animation(.spring(response: 0.12, dampingFraction: 0.65), value: calibration.liveAudioLevel)
                        }
                    }
                    .frame(height: 8)
                }
                .padding(.vertical, 2)
            }

            // Action Buttons
            HStack(spacing: 12) {
                if calibration.liveVerified {
                    Button("Done") {
                        calibration.finishAndEnableWakeWord()
                    }
                    .buttonStyle(.amoraPill)
                } else if calibration.isLiveVerifying {
                    Button("Skip") {
                        calibration.finishAndEnableWakeWord()
                    }
                    .buttonStyle(.amoraPill)

                    Button("Done") {
                        calibration.finishAndEnableWakeWord()
                    }
                    .buttonStyle(.amoraPill)
                } else if isCompleteOrVerified {
                    Button("Test My Voice Now") {
                        calibration.finishAndEnableWakeWord()
                    }
                    .buttonStyle(.amoraPill)

                    Button("Done") {
                        calibration.finishAndEnableWakeWord()
                    }
                    .buttonStyle(.amoraPill)
                } else {
                    Button("Cancel") {
                        calibration.cancelCalibration()
                    }
                    .buttonStyle(.amoraPill)

                    if calibration.errorMessage != nil {
                        Button("Retry") {
                            calibration.startCalibration()
                        }
                        .buttonStyle(.amoraPill)
                    }
                }
            }
            .padding(.top, 4)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(
                    calibration.liveVerified
                        ? Color.green.opacity(0.45)
                        : (calibration.rejectionReason != nil ? Color.orange.opacity(0.50) : Color.primary.opacity(0.12)),
                    lineWidth: 1
                )
        )
        .onChange(of: calibration.rejectionCount) { _, newValue in
            guard newValue > 0 else { return }
            Task { @MainActor in
                for offset in [-8.0, 8.0, -6.0, 6.0, -3.0, 0.0] {
                    withAnimation(.easeInOut(duration: 0.055)) {
                        shakeOffset = CGFloat(offset)
                    }
                    try? await Task.sleep(nanoseconds: 55_000_000)
                }
            }
        }
        .onDisappear {
            guard calibration.isCalibrating else { return }
            if calibration.isLiveVerifying || calibration.liveVerified {
                calibration.finishAndEnableWakeWord()
            } else {
                calibration.cancelCalibration()
            }
        }
    }
}
