import SwiftUI
import AVFoundation
import WebRTC

struct CallScreen: View {
    @ObservedObject private var controller = CallController.shared
    @ObservedObject private var groupStore = GroupStore.shared

    @State private var callDuration: TimeInterval = 0
    @State private var callStartDate: Date? = nil
    @State private var tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var showAudioRoutePicker = false
    @State private var showAddParticipant = false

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
                        if controller.participants.count > 1 {
                            // Konferencia → spoločný skupinový chat všetkých účastníkov
                            Task {
                                if let group = await controller.ensureGroupForCurrentCall() {
                                    controller.showCallScreen = false
                                    NotificationCenter.default.post(
                                        name: NSNotification.Name("openGroupChat"),
                                        object: group.id
                                    )
                                }
                            }
                        } else {
                            NotificationCenter.default.post(
                                name: NSNotification.Name("openChatWithUserId"),
                                object: peerId
                            )
                            controller.showCallScreen = false
                        }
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

                // Konferencia: názov skupiny a pod ním jej účastníci — nech je
                // na prvý pohľad jasné, s kým človek hovorí.
                if controller.participants.count > 1 {
                    conferenceHeader()
                }

                // Krátke info hlášky ("X je v inom hovore", "X opustil hovor"…)
                if let info = controller.infoMessage {
                    Text(info)
                        .font(.system(.footnote, design: .rounded))
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if controller.participants.count > 1 {
                    conferenceGrid()
                } else {
                    // 1:1 — pôvodný vzhľad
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
                }

                Spacer()

                // Pridať účastníka — samostatne nad lištou, aby zavesenie ostalo v strede
                if isCallActive && controller.participants.count < 4 {
                    Button {
                        showAddParticipant = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "person.badge.plus")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Pridať účastníka")
                                .font(.system(.subheadline, design: .rounded))
                                .fontWeight(.semibold)
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))
                    }
                    .padding(.bottom, 16)
                    .transition(.scale.combined(with: .opacity))
                }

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
        .animation(.easeInOut(duration: 0.25), value: controller.infoMessage)
        .animation(.easeInOut(duration: 0.25), value: controller.participants)
        .sheet(isPresented: $showAddParticipant) {
            AddParticipantSheet()
        }
        .sheet(isPresented: $showAudioRoutePicker) {
            AudioRoutePickerSheet(
                currentRoute: getCurrentAudioRoute(),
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

    /// Hlavička konferencie: názov skupiny (ak konferencia zodpovedá existujúcej
    /// skupine) a zoznam ľudí v nej.
    @ViewBuilder
    private func conferenceHeader() -> some View {
        let me = UserDefaults.standard.string(forKey: "currentUserId") ?? ""
        let everyone = Set(controller.participants.map { $0.id } + (me.isEmpty ? [] : [me]))
        let title = groupStore.localGroup(members: everyone)?.name ?? "Konferenčný hovor"
        let people = controller.participants.map { $0.name }.joined(separator: ", ")

        VStack(spacing: 3) {
            Text(title)
                .font(.system(.title3, design: .rounded))
                .fontWeight(.semibold)
                .foregroundColor(.white)
                .lineLimit(1)

            if !people.isEmpty {
                Text(people)
                    .font(.system(.footnote, design: .rounded))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 14)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    // MARK: - Konferencia: mriežka dlaždíc

    /// Účastníci ako dlaždice 2 v rade. Šírka dlaždice sa počíta z reálnej šírky
    /// displeja (GeometryReader), takže obsah nikdy nepretečie cez okraj — to bol
    /// problém pri riadkoch cez celú šírku, ktoré si šírku „pýtali" samy.
    @ViewBuilder
    private func conferenceGrid() -> some View {
        let people = controller.participants
        let rowCount = (people.count + 1) / 2
        let tileHeight: CGFloat = 128
        let gap: CGFloat = 12

        VStack(spacing: 10) {
            Text("Konferencia · \(people.count + 1) účastníkov")
                .font(.system(.callout, design: .rounded))
                .foregroundColor(.white.opacity(0.75))

            GeometryReader { geo in
                let sideMargin: CGFloat = 24
                let contentWidth = max(0, geo.size.width - sideMargin * 2)
                let tileWidth = max(120, (contentWidth - gap) / 2)

                VStack(spacing: gap) {
                    ForEach(0..<rowCount, id: \.self) { row in
                        HStack(spacing: gap) {
                            ForEach(0..<2, id: \.self) { col in
                                let index = row * 2 + col
                                if index < people.count {
                                    participantTile(people[index], width: tileWidth, height: tileHeight)
                                }
                            }
                        }
                        // Pevná šírka riadku: pri nepárnom počte sa posledná
                        // dlaždica vycentruje, nikdy sa nič neroztiahne.
                        .frame(width: contentWidth)
                    }
                }
                .frame(width: geo.size.width)
            }
            .frame(height: CGFloat(rowCount) * tileHeight + CGFloat(max(0, rowCount - 1)) * gap)
        }
    }

    @ViewBuilder
    private func participantTile(_ p: CallParticipant, width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(.white.opacity(0.10))
                    .frame(width: 54, height: 54)
                Circle()
                    .stroke(p.state == .connected ? accent.opacity(0.9) : .white.opacity(0.22),
                            lineWidth: 2)
                    .frame(width: 54, height: 54)
                Text(String(p.name.prefix(1)).uppercased())
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.95))

                if p.isMuted && p.state == .connected {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .padding(5)
                        .background(Circle().fill(Color.red.opacity(0.9)))
                        .offset(x: 20, y: 20)
                }
            }

            Text(p.name)
                .font(.system(.subheadline, design: .rounded))
                .fontWeight(.semibold)
                .foregroundColor(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 5) {
                if p.state != .connected {
                    ProgressView()
                        .tint(.white.opacity(0.7))
                        .scaleEffect(0.6)
                }
                Text(participantStateLabel(p.state))
                    .font(.system(.caption2, design: .rounded))
                    .foregroundColor(p.state == .connected ? accent : .white.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: width, height: height)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(.white.opacity(0.10), lineWidth: 1)
        )
    }

    private func participantStateLabel(_ state: ParticipantState) -> String {
        switch state {
        case .ringing: return "Zvoní…"
        case .connecting: return "Pripája sa…"
        case .connected: return "V hovore"
        }
    }
}

// MARK: - Pridanie účastníka počas hovoru

struct AddParticipantSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ContactsStore.shared
    @ObservedObject private var controller = CallController.shared

    private var available: [CallContact] {
        let inCall = Set(controller.participants.map { $0.id })
        let myId = UserDefaults.standard.string(forKey: "currentUserId") ?? ""
        return store.contacts.filter { $0.hasVoip && !inCall.contains($0.id) && $0.id != myId }
    }

    var body: some View {
        NavigationView {
            Group {
                if available.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.2.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("Nikoho ďalšieho nemožno pridať")
                            .foregroundColor(.secondary)
                    }
                } else {
                    List(available) { contact in
                        Button {
                            let c = contact
                            dismiss()
                            Task {
                                await CallController.shared.inviteParticipant(userId: c.id, name: c.name)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(Color.blue.opacity(0.12))
                                        .frame(width: 40, height: 40)
                                    Text(String(contact.name.prefix(1)).uppercased())
                                        .font(.headline)
                                        .foregroundColor(.blue)
                                }
                                Text(contact.name)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "phone.badge.plus")
                                    .foregroundColor(.green)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Pridať účastníka")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Zrušiť") { dismiss() }
                }
            }
        }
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
