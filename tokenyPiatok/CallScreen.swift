import SwiftUI
import AVFoundation
import WebRTC

struct CallScreen: View {
    @ObservedObject private var controller = CallController.shared

    @State private var callDuration: TimeInterval = 0
    @State private var callStartDate: Date? = nil
    @State private var tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var showAudioRoutePicker = false
    @State private var isBluetoothEnabled = true

    private let accent = Color(red: 0.15, green: 0.85, blue: 0.46)

    private var isCallActive: Bool { controller.callActive }
    private var peerName: String { controller.peerName.isEmpty ? "Neznámy" : controller.peerName }
    private var peerId: String { controller.peerId }

    var body: some View {
        ZStack {
            WaveBackground(accent: accent).ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        NotificationCenter.default.post(
                            name: NSNotification.Name("openChatWithUserId"),
                            object: peerId
                        )
                        controller.showCallScreen = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "message.fill")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Chat")
                                .font(.system(.subheadline, design: .rounded))
                                .fontWeight(.semibold)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.15), radius: 12, x: 0, y: 6)
                    }

                    GlassPill {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isCallActive ? accent : .white.opacity(0.25))
                                .frame(width: 8, height: 8)

                            Text(isCallActive ? formatDuration(callDuration) : "Vyžváňa sa…")
                                .font(.system(.subheadline, design: .rounded))
                                .foregroundColor(.white.opacity(0.92))
                                .monospacedDigit()

                            if !isCallActive {
                                ProgressView()
                                    .tint(.white.opacity(0.85))
                                    .scaleEffect(0.85)
                            }
                        }
                    }
                }
                .padding(.top, 18)
                .frame(maxWidth: .infinity, alignment: .center)

                Spacer()

                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(accent.opacity(0.9), lineWidth: 3)
                            .frame(width: 126, height: 126)
                            .shadow(color: accent.opacity(0.35), radius: 18, x: 0, y: 10)

                        Circle()
                            .fill(.white.opacity(0.10))
                            .frame(width: 118, height: 118)

                        Text(String(peerName.prefix(1)).uppercased())
                            .font(.system(size: 54, weight: .bold, design: .rounded))
                            .foregroundColor(.white.opacity(0.95))
                    }

                    Text(peerName)
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)

                    Text(isCallActive ? "Hovor prebieha" : "Volanie…")
                        .font(.system(.callout, design: .rounded))
                        .foregroundColor(.white.opacity(0.75))
                }
                .frame(maxWidth: .infinity, alignment: .center)

                Spacer()

                GlassPill(cornerRadius: 28) {
                    HStack(spacing: 18) {
                        GlassCircleButton(
                            icon: controller.isMuted ? "mic.slash.fill" : "mic.fill",
                            label: "Mute",
                            active: controller.isMuted,
                            accent: accent,
                            action: { controller.toggleMute() }
                        )

                        Button {
                            controller.hangup()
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
                            icon: audioRouteIcon(),
                            label: audioRouteLabel(),
                            active: controller.isSpeakerOn,
                            accent: accent,
                            action: { showAudioRoutePicker = true }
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
        .sheet(isPresented: $showAudioRoutePicker) {
            AudioRoutePickerSheet(
                currentRoute: getCurrentAudioRoute(),
                isBluetoothEnabled: $isBluetoothEnabled,
                onRouteSelected: { route in
                    setAudioRoute(route)
                    showAudioRoutePicker = false
                }
            )
            .presentationDetents([.height(300)])
            .presentationDragIndicator(.visible)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("CallStartDateSet"))) { _ in
            if let savedTimestamp = UserDefaults.standard.value(forKey: "callStartDate") as? Double {
                callStartDate = Date(timeIntervalSince1970: savedTimestamp)
                if isCallActive {
                    callDuration = Date().timeIntervalSince(callStartDate!)
                }
            }
        }
        .onAppear {
            if let savedTimestamp = UserDefaults.standard.value(forKey: "callStartDate") as? Double {
                callStartDate = Date(timeIntervalSince1970: savedTimestamp)
            }
            if isCallActive, let start = callStartDate {
                callDuration = Date().timeIntervalSince(start)
            }
        }
        .onReceive(tick) { _ in
            guard isCallActive else { return }
            if let start = callStartDate {
                callDuration = Date().timeIntervalSince(start)
            } else {
                callDuration += 1
            }
        }
    }

    // MARK: - Audio Route helpers (lokálne UI)

    private func getCurrentAudioRoute() -> AudioRoute {
        let session = AVAudioSession.sharedInstance()
        if let output = session.currentRoute.outputs.first {
            switch output.portType {
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP:
                return .bluetooth(name: output.portName)
            case .builtInSpeaker: return .speaker
            case .builtInReceiver: return .earpiece
            case .headphones: return .headphones
            default: return .earpiece
            }
        }
        return .earpiece
    }

    private func setAudioRoute(_ route: AudioRoute) {
        let session = AVAudioSession.sharedInstance()
        RTCDispatcher.dispatchAsync(on: .typeAudioSession) {
            let rtcSession = RTCAudioSession.sharedInstance()
            rtcSession.lockForConfiguration()
            defer { rtcSession.unlockForConfiguration() }

            do {
                switch route {
                case .speaker:
                    try session.overrideOutputAudioPort(.speaker)
                case .earpiece:
                    try session.overrideOutputAudioPort(.none)
                    if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                        try session.setPreferredInput(builtInMic)
                    }
                case .bluetooth(let name):
                    try session.overrideOutputAudioPort(.none)
                    if let bluetoothInput = session.availableInputs?.first(where: {
                        ($0.portType == .bluetoothHFP || $0.portType == .bluetoothLE) && $0.portName == name
                    }) {
                        try session.setPreferredInput(bluetoothInput)
                    }
                case .headphones:
                    try session.overrideOutputAudioPort(.none)
                    if let headphones = session.availableInputs?.first(where: { $0.portType == .headsetMic }) {
                        try session.setPreferredInput(headphones)
                    }
                }
            } catch {
                print("❌ [CallScreen] setAudioRoute error: \(error.localizedDescription)")
            }
        }
    }

    private func audioRouteIcon() -> String {
        switch getCurrentAudioRoute() {
        case .speaker: return "speaker.wave.3.fill"
        case .bluetooth: return "airpodspro"
        case .headphones: return "headphones"
        case .earpiece: return "iphone"
        }
    }

    private func audioRouteLabel() -> String {
        switch getCurrentAudioRoute() {
        case .speaker: return "Repro"
        case .bluetooth(let name): return name.count > 8 ? String(name.prefix(8)) : name
        case .headphones: return "Slúch."
        case .earpiece: return "iPhone"
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

// MARK: - Glass UI components (zachované z pôvodného súboru)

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
                        .overlay(Circle().stroke(.white.opacity(0.10), lineWidth: 1))

                    if active {
                        Circle()
                            .fill(accent.opacity(0.25))
                            .frame(width: 60, height: 60)
                    }

                    Image(systemName: icon)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(active ? accent : .white.opacity(0.92))
                }

                Text(label)
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(.white.opacity(0.65))
            }
            .frame(width: 78)
        }
    }
}

struct WaveBackground: View {
    let accent: Color
    @State private var shift: CGFloat = 0

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.black, Color.black.opacity(0.9), accent.opacity(0.22)],
                startPoint: .top, endPoint: .bottom
            )
            Circle().fill(accent.opacity(0.20)).frame(width: 320, height: 320)
                .blur(radius: 40).offset(x: -120 + shift, y: -260)
            Circle().fill(accent.opacity(0.14)).frame(width: 380, height: 380)
                .blur(radius: 50).offset(x: 140 - shift, y: -120)
            Circle().fill(.white.opacity(0.06)).frame(width: 500, height: 500)
                .blur(radius: 60).offset(x: 0, y: 260)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 6).repeatForever(autoreverses: true)) {
                shift = 60
            }
        }
    }
}

// MARK: - Audio Route types & picker

enum AudioRoute: Identifiable, Equatable {
    case earpiece, speaker, bluetooth(name: String), headphones

    var id: String {
        switch self {
        case .earpiece: return "earpiece"
        case .speaker: return "speaker"
        case .bluetooth(let n): return "bluetooth-\(n)"
        case .headphones: return "headphones"
        }
    }

    var displayName: String {
        switch self {
        case .earpiece: return "iPhone"
        case .speaker: return "Reproduktor"
        case .bluetooth(let n): return n
        case .headphones: return "Slúchadlá"
        }
    }

    var icon: String {
        switch self {
        case .earpiece: return "iphone"
        case .speaker: return "speaker.wave.3.fill"
        case .bluetooth: return "airpodspro"
        case .headphones: return "headphones"
        }
    }

    static func == (lhs: AudioRoute, rhs: AudioRoute) -> Bool { lhs.id == rhs.id }
}

struct AudioRoutePickerSheet: View {
    let currentRoute: AudioRoute
    @Binding var isBluetoothEnabled: Bool
    let onRouteSelected: (AudioRoute) -> Void

    @State private var availableRoutes: [AudioRoute] = []

    var body: some View {
        NavigationView {
            List {
                ForEach(availableRoutes) { route in
                    Button {
                        onRouteSelected(route)
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: route.icon)
                                .font(.system(size: 24))
                                .foregroundColor(.blue)
                                .frame(width: 32)
                            Text(route.displayName).font(.body).foregroundColor(.primary)
                            Spacer()
                            if route == currentRoute {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.blue)
                                    .font(.system(size: 16, weight: .semibold))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Zvukový výstup")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear { detectAvailableRoutes() }
    }

    private func detectAvailableRoutes() {
        let session = AVAudioSession.sharedInstance()
        var routes: [AudioRoute] = [.earpiece, .speaker]
        for output in session.currentRoute.outputs {
            switch output.portType {
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP:
                routes.append(.bluetooth(name: output.portName))
            case .headphones:
                routes.append(.headphones)
            default: break
            }
        }
        for input in session.availableInputs ?? [] {
            if input.portType == .bluetoothHFP {
                let r = AudioRoute.bluetooth(name: input.portName)
                if !routes.contains(r) { routes.append(r) }
            }
        }
        availableRoutes = routes
    }
}
