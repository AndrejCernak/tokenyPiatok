import SwiftUI
import AVFoundation

struct CallScreen: View {
    @Binding var isPresented: Bool
    @Binding var isMuted: Bool
    @Binding var isSpeakerOn: Bool
    @Binding var callActive: Bool

    let otherPartyName: String
    let rtc: WebRTCManager?

    let onHangup: () -> Void
    let onMuteToggle: (Bool) -> Void
    let onSpeakerToggle: (Bool) -> Void

    @State private var callDuration: TimeInterval = 0
    @State private var timer: Timer?

    private let accent = Color(red: 0.15, green: 0.85, blue: 0.46)

    var body: some View {
        ZStack {
            WaveBackground(accent: accent).ignoresSafeArea()

            VStack(spacing: 0) {
                // Top centered status pill
                GlassPill {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(callActive ? accent : .white.opacity(0.25))
                            .frame(width: 8, height: 8)

                        Text(callActive ? formatDuration(callDuration) : "Vyžváňa sa…")
                            .font(.system(.subheadline, design: .rounded))
                            .foregroundColor(.white.opacity(0.92))
                            .monospacedDigit()

                        if !callActive {
                            ProgressView()
                                .tint(.white.opacity(0.85))
                                .scaleEffect(0.85)
                        }
                    }
                }
                .padding(.top, 18)
                .frame(maxWidth: .infinity, alignment: .center)

                Spacer()

                // Center block (avatar + name + subtitle)
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(accent.opacity(0.9), lineWidth: 3)
                            .frame(width: 126, height: 126)
                            .shadow(color: accent.opacity(0.35), radius: 18, x: 0, y: 10)

                        Circle()
                            .fill(.white.opacity(0.10))
                            .frame(width: 118, height: 118)

                        Text(String(otherPartyName.prefix(1)).uppercased())
                            .font(.system(size: 54, weight: .bold, design: .rounded))
                            .foregroundColor(.white.opacity(0.95))
                    }

                    Text(otherPartyName)
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)

                    Text(callActive ? "Hovor prebieha" : "Volanie…")
                        .font(.system(.callout, design: .rounded))
                        .foregroundColor(.white.opacity(0.75))
                }
                .frame(maxWidth: .infinity, alignment: .center)

                Spacer()

                // Bottom centered controls
                GlassPill(cornerRadius: 28) {
                    HStack(spacing: 18) {
                        GlassCircleButton(
                            icon: isMuted ? "mic.slash.fill" : "mic.fill",
                            label: "Mute",
                            active: isMuted,
                            accent: accent,
                            action: toggleMute
                        )

                        Button {
                            print("📞 [CallScreen] Hangup pressed")
                            onHangup()
                            isPresented = false
                            stopCallAudio()
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 74, height: 74)
                                    .shadow(color: .red.opacity(0.35), radius: 18, x: 0, y: 10)

                                Image(systemName: "phone.down.fill")
                                    .foregroundColor(.white)
                                    .font(.system(size: 28, weight: .semibold))
                            }
                        }
                        .accessibilityLabel("Zavesiť")

                        GlassCircleButton(
                            icon: isSpeakerOn ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                            label: "Repro",
                            active: isSpeakerOn,
                            accent: accent,
                            action: toggleSpeaker
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 18)
                .padding(.bottom, 34)
            }
        }
        .onChange(of: callActive) { newValue in
            if newValue {
                stopRingtoneSafely()
                startTimer()
            } else {
                stopTimer()
                callDuration = 0
            }
        }
        .onAppear {
            if !callActive { playRingtoneSafely() }
            else { startTimer() }
        }
        .onDisappear {
            stopCallAudio()
        }
    }

    // MARK: - Actions
    private func toggleMute() {
        isMuted.toggle()
        onMuteToggle(isMuted)

        guard let rtcManager = rtc else { return }
        rtcManager.setMicrophoneEnabled(!isMuted)

        if let sender = rtcManager.currentPeer?.senders.first(where: { $0.track?.kind == "audio" }) {
            sender.track?.isEnabled = !isMuted
        }
    }

    private func toggleSpeaker() {
        isSpeakerOn.toggle()
        onSpeakerToggle(isSpeakerOn)
    }

    // MARK: - Timer
    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            callDuration += 1
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Audio safety
    private func playRingtoneSafely() {
        AudioManager.shared.resetAudioSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            AudioManager.shared.playRingtone()
        }
    }

    private func stopRingtoneSafely() {
        AudioManager.shared.stopRingtone()
    }

    private func stopCallAudio() {
        stopTimer()
        AudioManager.shared.stopRingtone()
        AudioManager.shared.resetAudioSession()
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}


// MARK: - Modern "glass" pill container
struct GlassPill<Content: View>: View {
    var cornerRadius: CGFloat = 22
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.10), lineWidth: 1)
            )
    }
}

// MARK: - Modern circle control button
struct GlassCircleButton: View {
    let icon: String
    let label: String
    let active: Bool
    let accent: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 60, height: 60)
                        .overlay(
                            Circle().stroke(.white.opacity(0.10), lineWidth: 1)
                        )

                    if active {
                        Circle()
                            .fill(accent.opacity(0.18))
                            .frame(width: 60, height: 60)
                    }

                    Image(systemName: icon)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                }

                Text(label)
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(.white.opacity(0.65))
            }
            .frame(width: 78)
        }
    }
}

// MARK: - Animated background (no extra assets)
struct WaveBackground: View {
    let accent: Color
    @State private var shift: CGFloat = 0

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.black,
                    Color.black.opacity(0.9),
                    accent.opacity(0.22)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            // Soft blobs for modern depth
            Circle()
                .fill(accent.opacity(0.20))
                .frame(width: 320, height: 320)
                .blur(radius: 40)
                .offset(x: -120 + shift, y: -260)

            Circle()
                .fill(accent.opacity(0.14))
                .frame(width: 380, height: 380)
                .blur(radius: 50)
                .offset(x: 140 - shift, y: -120)

            Circle()
                .fill(.white.opacity(0.06))
                .frame(width: 500, height: 500)
                .blur(radius: 60)
                .offset(x: 0, y: 260)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 6).repeatForever(autoreverses: true)) {
                shift = 60
            }
        }
    }
}

