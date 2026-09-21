import Foundation
import Combine
import AVFoundation
import WebRTC
import UserNotifications
import UIKit

// MARK: - Call State

enum CallState: Equatable {
    case idle
    case dialing(peerName: String, peerId: String)        // Outgoing, čakám na accept
    case connecting(peerName: String, peerId: String)     // SDP/ICE prebieha
    case active(peerName: String, peerId: String, startedAt: Date)
    case ended
}

// MARK: - Účastník konferencie

enum ParticipantState: String {
    case ringing      // zvoní mu, ešte neprijal
    case connecting   // prijal, spája sa
    case connected    // počujeme sa
}

struct CallParticipant: Identifiable, Equatable {
    let id: String        // email
    var name: String
    var state: ParticipantState
    var isMuted: Bool = false
}

// MARK: - CallController

@MainActor
final class CallController: ObservableObject {
    static let shared = CallController()

    // MARK: Published State (UI binding)
    @Published private(set) var callState: CallState = .idle {
        didSet {
            guard oldValue != callState else { return }
            callStateChangedAt = Date()
            AppLog.info("STAV", ["call": currentCallId, "z": "\(oldValue)", "na": "\(callState)"])
        }
    }
    /// Odkedy trvá aktuálny stav — na rozpoznanie hovoru, ktorý sa zasekol.
    private var callStateChangedAt = Date()
    @Published var isMuted: Bool = false
    @Published var isSpeakerOn: Bool = false
    /// Identita prezentácie CallScreen. `.fullScreenCover(item:)` je odolnejší než
    /// `isPresented:` — keď sa prezentácia raz nepodarí (napr. práve sa zatvára iný
    /// sheet), stav neostane „zaseknutý na true" a ďalší pokus dostane novú identitu.
    struct CallScreenSession: Identifiable, Equatable { let id: UUID }
    @Published var callScreen: CallScreenSession?

    /// Kompatibilné rozhranie pre existujúci kód (`showCallScreen = true/false`).
    /// Pri zapnutí vždy vytvorí NOVÚ identitu → prezentácia sa vynúti aj vtedy,
    /// keď predchádzajúci pokus systém zahodil („Návrat k hovoru" tak vždy funguje).
    var showCallScreen: Bool {
        get { callScreen != nil }
        set { callScreen = newValue ? CallScreenSession(id: UUID()) : nil }
    }
    @Published var showCallFailedAlert: Bool = false
    @Published var callFailedReason: String?
    @Published var showUnansweredAlert: Bool = false

    /// Ostatní účastníci hovoru (bez seba). 1:1 hovor = jeden účastník.
    @Published private(set) var participants: [CallParticipant] = []
    /// Krátka informačná hláška zobrazená v CallScreen (napr. „X je v inom hovore").
    @Published var infoMessage: String?

    /// True kým prichádzajúci hovor zvoní a ešte nebol prijatý — na rozlíšenie zmeškaného hovoru.
    private var isIncomingRinging = false
    /// True keď sme naozaj V hovore (začali sme ho alebo prijali) — až vtedy má
    /// zmysel nadväzovať WebRTC spojenia. Počas zvonenia sme síce v miestnosti,
    /// ale WebRTC vrstvu ešte nemáme.
    private var isLiveInCall = false
    /// Beží práve ukončovanie hovoru (bráni dvojitému čisteniu).
    private var isEndingCall = false
    /// Poistka: ak nedorazí hangup od volajúceho, zvonenie sa samo ukončí ako zmeškané.
    private var incomingRingTimeoutTask: Task<Void, Never>?

    // MARK: Internals
    private let callManager = CallManager.shared
    private let signaling = SignalingClient.shared
    private var rtc: WebRTCManager?
    private var callUUID: UUID?
    private var currentCallId: String?
    private var currentUserId: String?
    private var currentUserName: String?
    private var pushPrepTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var infoMessageTask: Task<Void, Never>?
    /// Opakovane doťahuje spojenia s účastníkmi, ktorí ešte nie sú prepojení
    /// (poistka pre prípad, že sa ponuka minula s prijatím hovoru).
    private var meshRetryTask: Task<Void, Never>?
    private var didBootstrap = false
    /// Mená účastníkov známe z conf-state správ (email -> meno) — aj pred prijatím hovoru.
    private var knownNames: [String: String] = [:]
    /// Ponuky a ICE kandidáti, ktoré dorazili KÝM hovor ešte len zvonil (vtedy
    /// WebRTC vrstva neexistuje). Po prijatí sa prehrajú — bez toho sa ponuka
    /// stratila a účastníci sa navzájom nikdy nespojili.
    /// Kto sa už ohlásil cez conf-state = je naozaj v hovore (nie len v miestnosti,
    /// kde môže byť aj počas zvonenia).
    private var announcedPeers: Set<String> = []
    /// Odkedy danému účastníkovi zvoní — po ~45 s ho zo zoznamu odstránime.
    private var ringingSince: [String: Date] = [:]
    /// Odkedy čakáme na spojenie s daným účastníkom (na poslednú záchranu).
    private var pendingSince: [String: Date] = [:]
    private var bufferedOffers: [String: String] = [:]
    private var bufferedCandidates: [(from: String, sdp: String, mLine: Int, mid: String?)] = []
    /// Posledný známy ICE stav — pre diagnostiku pri zlyhaní spojenia
    private var lastIceState: CallConnectionState = .new

    private let apiBase = AppConfig.apiBase

    // MARK: Computed (used by views)
    var isInCall: Bool {
        switch callState {
        case .idle, .ended: return false
        default: return true
        }
    }

    var callActive: Bool {
        if case .active = callState { return true }
        return false
    }

    var calling: Bool {
        switch callState {
        case .dialing, .connecting: return true
        default: return false
        }
    }

    var isConference: Bool { participants.count > 1 }

    /// VŽDY podľa aktuálneho zoznamu účastníkov. Keď niekto odíde, hlavička sa
    /// prepíše na tých, čo ostali (predtým tam visel pôvodný volaný natrvalo).
    var peerName: String {
        if !participants.isEmpty {
            return participants.map { $0.name }.joined(separator: ", ")
        }
        switch callState {
        case .dialing(let n, _), .connecting(let n, _), .active(let n, _, _): return n
        default: return ""
        }
    }

    var peerId: String {
        if let first = participants.first { return first.id }
        switch callState {
        case .dialing(_, let id), .connecting(_, let id), .active(_, let id, _): return id
        default: return ""
        }
    }

    private init() {}

    // MARK: - Bootstrap (raz po prihlásení, idempotentné)

    func bootstrap(userId: String, userName: String) {
        currentUserId = userId
        currentUserName = userName
        UserDefaults.standard.set(userId, forKey: "currentUserId")
        UserDefaults.standard.set(userName, forKey: "currentUserName")

        if !didBootstrap {
            didBootstrap = true
            setupCallKitHandlers()
            wireSignalingCallbacks()
            print("🚀 [CallController] Bootstrap done for \(userId)")
        }

        if !isInCall {
            signaling.start(username: userId)
        }
    }

    /// Po štarte appky upratať zvyšky po hovore, ktorý sa neukončil čisto
    /// (napr. appku zabil Xcode počas hovoru). Inak by z nich mohol vzniknúť
    /// „duch" hovoru pri ďalšom spustení.
    func clearStaleCallStateOnLaunch() {
        guard !isInCall else { return }
        for key in ["activeCallId", "activeCallUUID", "activeCallPeerId",
                    "otherPartyName", "incomingCallerId", "callStartDate"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        callManager.endAllStaleCalls()
    }

    /// Pre cold start z VoIP push, kde relácia ešte nie je načítaná.
    func bootstrapFromPersistedIfNeeded() {
        guard !didBootstrap else { return }
        guard let userId = UserDefaults.standard.string(forKey: "currentUserId") else { return }
        let userName = UserDefaults.standard.string(forKey: "currentUserName") ?? "User"
        bootstrap(userId: userId, userName: userName)
    }

    // MARK: - CallKit handlers

    private func setupCallKitHandlers() {
        callManager.onAnswer = { [weak self] in
            Task { @MainActor in await self?.handleIncomingAccepted() }
        }
        callManager.onEnd = { [weak self] in
            Task { @MainActor in await self?.endCallInternal(remote: false, sendSignal: false) }
        }
        callManager.onSendHangup = { [weak self] in
            guard let self, self.currentCallId != nil else { return }
            self.signaling.sendLeaveCall()
        }
        callManager.onAudioActivated = { [weak self] in
            guard let self else { return }
            self.rtc?.reactivateAfterCallKit()
            if case .dialing = self.callState {
                AudioManager.shared.playRingback()
            }
        }
        callManager.onAudioRouteChanged = { [weak self] isSpeaker in
            Task { @MainActor in self?.isSpeakerOn = isSpeaker }
        }
    }

    private func wireSignalingCallbacks() {
        // Media signály vlastní CallController — kým hovor len zvoní, WebRTC vrstva
        // ešte neexistuje, takže ich odložíme a prehráme po prijatí.
        signaling.onOffer = { [weak self] from, sdp in
            Task { @MainActor in
                guard let self else { return }
                if let rtc = self.rtc, self.isLiveInCall {
                    rtc.handleRemoteOffer(from: from, sdp: sdp)
                } else {
                    print("📥 [CallController] Buffering offer from \(from) (zvoní sa)")
                    self.bufferedOffers[from] = sdp
                }
            }
        }
        signaling.onAnswer = { [weak self] from, sdp in
            Task { @MainActor in self?.rtc?.handleRemoteAnswer(from: from, sdp: sdp) }
        }
        signaling.onCandidate = { [weak self] from, cand, idx, mid in
            Task { @MainActor in
                guard let self else { return }
                if let rtc = self.rtc, self.isLiveInCall {
                    rtc.handleRemoteCandidate(from: from, cand, mLine: idx, mid: mid)
                } else {
                    self.bufferedCandidates.append((from: from, sdp: cand, mLine: idx, mid: mid))
                }
            }
        }
        signaling.onCallAccepted = { [weak self] from, _ in
            Task { @MainActor in self?.handleSomeoneAccepted(from) }
        }
        signaling.onCallEnded = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Druhá strana ukončila ešte počas vyzváňania = nezdvihla/odmietla.
                if case .dialing = self.callState {
                    self.showUnansweredAlert = true
                }
                await self.endCallInternal(remote: true, sendSignal: false)
            }
        }
        signaling.onPeerJoined = { [weak self] peerId in
            Task { @MainActor in self?.handlePeerJoined(peerId) }
        }
        signaling.onPeerLeft = { [weak self] peerId in
            Task { @MainActor in self?.handlePeerLeft(peerId) }
        }
        signaling.onPeerBusy = { [weak self] from in
            Task { @MainActor in self?.handlePeerBusy(from) }
        }
        signaling.onConfState = { [weak self] from, name, muted in
            Task { @MainActor in self?.handleConfState(from: from, name: name, muted: muted) }
        }
        signaling.onRoomFull = { [weak self] in
            Task { @MainActor in
                guard let self, self.isInCall else { return }
                self.callFailedReason = "Hovor je plný (max 5 účastníkov)"
                self.showCallFailedAlert = true
                await self.endCallInternal(remote: false, sendSignal: false)
            }
        }
    }

    // MARK: - Outgoing Call (1:1 aj konferencia)

    func startOutgoingCall(toUserId: String, peerName: String) async {
        await startCall(callees: [(id: toUserId, name: peerName)])
    }

    /// Konferencia zvolená vopred — zavolá viacerým naraz (max 4 + ja).
    func startConferenceCall(callees: [(id: String, name: String)]) async {
        await startCall(callees: callees)
    }

    private func startCall(callees: [(id: String, name: String)]) async {
        guard let userId = currentUserId, let userName = currentUserName else {
            print("❌ [CallController] startCall — missing user")
            showCallFailedAlert = true
            return
        }
        guard !isInCall else {
            print("⚠️ [CallController] startCall — already in call")
            return
        }
        guard !callees.isEmpty, callees.count <= 4 else { return }

        let displayName = callees.map { $0.name }.joined(separator: ", ")
        print("📞 [CallController] Outgoing → \(displayName)")

        // Pozostatky po predchádzajúcom zlyhanom hovore — inak by sa zvonenia prekrývali.
        callManager.endAllStaleCalls()

        let uuid = UUID()
        callUUID = uuid
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")

        lastIceState = .new
        knownNames = [:]
        announcedPeers.removeAll()
        ringingSince.removeAll()
        pendingSince.removeAll()
        callState = .dialing(peerName: displayName, peerId: callees[0].id)
        participants = callees.map { CallParticipant(id: $0.id, name: $0.name, state: .ringing) }
        for c in callees { ringingSince[c.id] = Date() }
        showCallScreen = true
        UserDefaults.standard.set(displayName, forKey: "otherPartyName")
        UserDefaults.standard.removeObject(forKey: "callStartDate")

        callManager.startCall(uuid: uuid, handle: displayName)
        callManager.reportOutgoingCallConnecting(uuid: uuid)

        do {
            let callId = try await requestCallStart(
                callerId: userId, callerName: userName,
                calleeIds: callees.map { $0.id }
            )
            currentCallId = callId
            UserDefaults.standard.set(callId, forKey: "activeCallId")
            UserDefaults.standard.set(callees[0].id, forKey: "activeCallPeerId")
            AppLog.info("ODCHADZAJUCI", ["call": callId, "volam": callees.map { $0.id }.joined(separator: ",")])

            ensureRTC()

            let peers = await signaling.enterCallRoom(callId: callId)
            guard peers != nil else {
                AppLog.error("ODCHADZAJUCI-ZLYHAL", ["call": callId, "dovod": "nepodarilo sa vstúpiť do miestnosti"])
                callFailedReason = "Nepodarilo sa pripojiť k serveru hovorov. Skúste o chvíľu znova."
                throw NSError(domain: "CallController", code: -20)
            }

            isLiveInCall = true
            flushBufferedSignals()
            startMeshRetry()
            signaling.sendCall(callId: callId, callerName: userName)
            signaling.sendConfState(name: userName, muted: isMuted)
            AppLog.ok("ZVONI", ["call": callId, "v_miestnosti": (peers ?? []).joined(separator: ",")])
            startConnectTimeout(seconds: 30)

        } catch {
            AppLog.error("ODCHADZAJUCI-ZLYHAL", ["call": currentCallId, "chyba": error.localizedDescription])
            if callFailedReason == nil {
                callFailedReason = error.localizedDescription
            }
            showCallFailedAlert = true
            // sendSignal: nech volanému prestane zvoniť, ak sa socket medzitým pripojil
            await endCallInternal(remote: false, sendSignal: true)
        }
    }

    // MARK: - Pridanie účastníka počas hovoru

    /// Prizve ďalšieho človeka do prebiehajúceho hovoru (VoIP push cez backend).
    func inviteParticipant(userId: String, name: String) async {
        guard isInCall, let callId = currentCallId else { return }
        guard participants.count < 4 else {
            showInfo("Hovor je plný (max 5 účastníkov)")
            return
        }
        guard !participants.contains(where: { $0.id == userId }) else { return }

        participants.append(CallParticipant(id: userId, name: name, state: .ringing))
        // Ak neprijme, odstráni ho syncParticipants (po 45 s zvonenia).
        ringingSince[userId] = Date()

        do {
            guard let url = URL(string: "\(apiBase).call.invite"),
                  var req = AuthManager.shared.authorizedRequest(url: url, method: "POST") else { return }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "callId": callId, "inviteeId": userId
            ])
            let (data, _) = try await URLSession.shared.data(for: req)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = json["message"] as? [String: Any],
               let success = msg["success"] as? Bool, !success {
                participants.removeAll { $0.id == userId && $0.state == .ringing }
                ringingSince[userId] = nil
                showInfo((msg["error"] as? String) ?? "Pozvánku sa nepodarilo doručiť")
            }
        } catch {
            print("❌ [CallController] invite failed: \(error)")
            participants.removeAll { $0.id == userId && $0.state == .ringing }
            ringingSince[userId] = nil
            showInfo("Pozvánku sa nepodarilo doručiť")
        }
    }

    // MARK: - Incoming Call (CallKit answer)

    private func handleIncomingAccepted() async {
        print("📞 [CallController] Incoming accepted")
        isIncomingRinging = false
        incomingRingTimeoutTask?.cancel()
        incomingRingTimeoutTask = nil
        AudioManager.shared.stopRingback()

        bootstrapFromPersistedIfNeeded()

        guard let userId = currentUserId ?? UserDefaults.standard.string(forKey: "currentUserId") else {
            callFailedReason = "Chýba userId"
            showCallFailedAlert = true
            forceEndCallKit()
            return
        }
        guard let callId = UserDefaults.standard.string(forKey: "activeCallId") else {
            callFailedReason = "Chýba callId"
            showCallFailedAlert = true
            forceEndCallKit()
            return
        }

        let callerName = UserDefaults.standard.string(forKey: "otherPartyName") ?? "Volajúci"
        let callerId = UserDefaults.standard.string(forKey: "incomingCallerId") ?? ""
        UserDefaults.standard.set(callerId, forKey: "activeCallPeerId")
        // Dovolali sme sa → prípadné zmeškané hovory od tohto človeka už nie sú aktuálne.
        MissedCallStore.clear(for: callerId)
        if currentUserId == nil { currentUserId = userId }

        currentCallId = callId
        lastIceState = .new
        callState = .connecting(peerName: callerName, peerId: callerId)
        showCallScreen = true

        // Počkaj na pred-pripojenie z push (ak beží), nech accept ide do správnej miestnosti.
        if let task = pushPrepTask {
            await task.value
            pushPrepTask = nil
        }

        ensureRTC()
        rtc?.activateAudioSession()

        guard let peers = await signaling.enterCallRoom(callId: callId) else {
            AppLog.error("PRIJATIE-ZLYHALO", ["call": callId,
                                               "dovod": signaling.lastJoinRejectedAsFull ? "miestnosť plná" : "nepodarilo sa vstúpiť do miestnosti"])
            callFailedReason = signaling.lastJoinRejectedAsFull
                ? "Hovor je plný (max 5 účastníkov)"
                : "Nepodarilo sa pripojiť k hovoru. Skúste znova."
            showCallFailedAlert = true
            await endCallInternal(remote: false, sendSignal: false)
            return
        }

        if !callerName.isEmpty, !callerId.isEmpty, knownNames[callerId] == nil {
            knownNames[callerId] = callerName
        }
        // Volajúci je v hovore určite — ostatných doplní syncParticipants.
        if !callerId.isEmpty { announcedPeers.insert(callerId) }

        signaling.sendAccept(callId: callId)
        let myName = currentUserName ?? UserDefaults.standard.string(forKey: "currentUserName") ?? "User"
        signaling.sendConfState(name: myName, muted: isMuted)
        let acceptNote: String? = peers.isEmpty ? "volajúci v miestnosti NIE JE" : nil
        AppLog.ok("PRIJATE-ODOSLANE", ["call": callId,
                                        "v_miestnosti": peers.joined(separator: ","),
                                        "poznamka": acceptNote])

        // Mesh: spoj sa s každým, kto už v hovore je. Ponuku posiela len jedna
        // strana (menší e-mail) — druhá ju dostane a odpovie. Tí, ktorí ešte len
        // zvonia, sa ozvú sami cez conf-state, keď hovor prijmú.
        isLiveInCall = true
        flushBufferedSignals()
        syncParticipants()
        startMeshRetry()
        for p in signaling.currentRoomPeers {
            connectMesh(with: p)
        }
        startConnectTimeout(seconds: 30)
    }

    // MARK: - Signaling events

    /// Niekto prijal môj hovor (volajúci strana). Offer pošle on — my čakáme.
    private func handleSomeoneAccepted(_ from: String) {
        print("🎉 [CallController] \(from) accepted")
        AudioManager.shared.stopRingback()
        rtc?.activateAudioSession()

        let isNew = !announcedPeers.contains(from)
        announcedPeers.insert(from)
        ringingSince[from] = nil
        if isNew { announceMyself() }
        syncParticipants()

        if case .dialing(let n, let id) = callState {
            callState = .connecting(peerName: n, peerId: id)
        }
        connectMesh(with: from)
        // Prijal — daj ICE čas na spojenie.
        startConnectTimeout(seconds: 30)
    }

    /// Nadviaže spojenie s účastníkom. Ponuku posiela vždy len jedna strana —
    /// tá s abecedne menším e-mailom; druhá čaká. Volá sa vždy, keď sa dozvieme,
    /// že daný človek je naozaj v hovore (conf-state / prijatie).
    /// Každé 3 s: zosúladí zobrazený stav so skutočnými spojeniami a dotiahne tých,
    /// ktorí ešte nie sú prepojení. Beží po celý hovor — UI sa tak nemôže zaseknúť.
    private func startMeshRetry() {
        meshRetryTask?.cancel()
        meshRetryTask = Task { [weak self] in
            var tick = 0
            while true {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled, self.isLiveInCall else { return }
                tick += 1

                self.syncParticipants()

                let pending = self.participants.filter { $0.state != .connected }
                guard !pending.isEmpty else { continue }

                // Znova sa predstav — druhá strana sa mohla pripojiť neskôr a naše
                // ohlásenie (meno + „som v hovore") premeškať.
                if tick <= 5, let myName = self.currentUserName {
                    self.signaling.sendConfState(name: myName, muted: self.isMuted)
                }

                let room = Set(self.signaling.currentRoomPeers)
                for p in pending {
                    // Po ~12 s čakania prevezmeme iniciatívu aj vtedy, keď je
                    // podľa poradia na rade druhá strana — jej ponuka zjavne nepríde.
                    let waiting = Date().timeIntervalSince(self.pendingSince[p.id] ?? Date())
                    let force = room.contains(p.id) && waiting > 12
                    self.connectMesh(with: p.id, force: force)
                }
            }
        }
    }

    /// Zosúladí zoznam účastníkov so skutočnosťou: kto je v miestnosti (server),
    /// kto sa ohlásil (conf-state) a s kým máme nadviazané spojenie (WebRTC).
    /// Toto je JEDINÉ miesto, kde sa zoznam mení — preto sa nemôže rozísť s realitou.
    private func syncParticipants() {
        guard isLiveInCall else { return }
        let me = currentUserId ?? ""
        let room = Set(signaling.currentRoomPeers).subtracting([me])
        let connected = Set(rtc?.connectedPeerIds ?? [])

        // Pribudol niekto, koho v zozname nemáme (napr. ho prizval iný účastník)
        for id in room where !participants.contains(where: { $0.id == id }) {
            participants.append(CallParticipant(
                id: id,
                name: displayName(for: id),
                state: announcedPeers.contains(id) ? .connecting : .ringing
            ))
            if ringingSince[id] == nil { ringingSince[id] = Date() }
        }

        // Odišiel: v miestnosti už nie je, ešte mu nezvoní a ani s ním nemáme
        // živé spojenie. Posledná podmienka bráni tomu, aby krátky výpadok
        // signalizácie odstránil človeka, s ktorým práve hovoríme.
        participants.removeAll { p in
            p.state != .ringing && !room.contains(p.id) && !connected.contains(p.id)
        }

        // Vypršanie: „byť v miestnosti" ešte NEznamená prijatý hovor — telefón sa
        // do nej pripojí už počas zvonenia. Za skutočnú účasť sa berie až
        // ohlásenie (conf-state) alebo nadviazané spojenie.
        // Kto sa vôbec nepripojil: 45 s. Kto je v miestnosti, ale stále mlčí
        // (napr. nikto to nezdvihol): 90 s, nech má spojenie čas nabehnúť.
        let now = Date()
        let timedOut = participants.filter { p in
            guard !announcedPeers.contains(p.id), !connected.contains(p.id) else { return false }
            let limit: TimeInterval = room.contains(p.id) ? 90 : 45
            return now.timeIntervalSince(ringingSince[p.id] ?? now) > limit
        }
        for p in timedOut {
            showInfo("\(p.name) nedvíha")
            ringingSince[p.id] = nil
        }
        if !timedOut.isEmpty {
            let ids = Set(timedOut.map { $0.id })
            participants.removeAll { ids.contains($0.id) }
        }

        // Aktualizuj stavy a mená
        for i in participants.indices {
            let id = participants[i].id
            if connected.contains(id) {
                participants[i].state = .connected
            } else if announcedPeers.contains(id) {
                // Ohlásil sa → hovor prijal a spája sa.
                participants[i].state = .connecting
            } else {
                // Je síce v miestnosti, ale ešte neprijal — stále mu zvoní.
                participants[i].state = .ringing
            }
            let name = displayName(for: id)
            if !name.isEmpty { participants[i].name = name }
        }

        // Odkedy na koho čakáme (pre poslednú záchranu v retry slučke)
        for p in participants {
            if p.state == .connected {
                pendingSince[p.id] = nil
            } else if pendingSince[p.id] == nil {
                pendingSince[p.id] = Date()
            }
        }

        // Hlavička hovoru musí zodpovedať tomu, kto je v hovore TERAZ.
        // Bez toho tam po odchode účastníka visel pôvodný volaný.
        if case .active(_, _, let startedAt) = callState, let first = participants.first {
            callState = .active(
                peerName: participants.map { $0.name }.joined(separator: ", "),
                peerId: first.id,
                startedAt: startedAt
            )
        }
    }

    /// Prehrá signály, ktoré dorazili počas zvonenia.
    private func flushBufferedSignals() {
        guard let rtc else { return }
        for (from, sdp) in bufferedOffers {
            print("▶️ [CallController] Replaying buffered offer from \(from)")
            rtc.handleRemoteOffer(from: from, sdp: sdp)
        }
        for c in bufferedCandidates {
            rtc.handleRemoteCandidate(from: c.from, c.sdp, mLine: c.mLine, mid: c.mid)
        }
        bufferedOffers.removeAll()
        bufferedCandidates.removeAll()
    }

    /// `force` = pošli ponuku, aj keď je podľa poradia na rade druhá strana.
    /// Používa sa ako posledná záchrana, keď spojenie dlho nevzniká (napr. druhej
    /// strane sa ponuka stratila) — opakovanej ponuke bráni ochrana vo WebRTC vrstve.
    /// Pošle ostatným „som v hovore" (meno + stav mikrofónu).
    private func announceMyself() {
        guard isLiveInCall else { return }
        let myName = currentUserName
            ?? UserDefaults.standard.string(forKey: "currentUserName") ?? "User"
        signaling.sendConfState(name: myName, muted: isMuted)
    }

    private func connectMesh(with peerId: String, force: Bool = false) {
        guard isLiveInCall, let myId = currentUserId, peerId != myId else { return }
        // Spájame sa LEN s tým, kto hovor naozaj prijal (ohlásil sa cez conf-state).
        // Byť v miestnosti nestačí — telefón je v nej už počas zvonenia a ponuku
        // vtedy zahodí. Predtým sme takému človeku ponuku posielali, po 2 s ju
        // vyhodnotili ako stratenú, spojenie zbúrali a poslali novú — a tak
        // dookola každé 3 s. Keď hovor konečne prijal, jeho odpoveď dorazila na
        // spojenie, ktoré sme medzitým zbúrali, a hovor sa nikdy nespojil.
        guard signaling.currentRoomPeers.contains(peerId) else { return }
        guard announcedPeers.contains(peerId) else { return }
        let iSendOffer = force || myId < peerId
        Task { [weak self] in
            guard let rtc = self?.rtc else { return }
            do {
                try await rtc.connect(to: peerId, sendOffer: iSendOffer)
            } catch {
                print("❌ [CallController] connect(\(peerId)) failed: \(error)")
            }
        }
    }

    private func handlePeerJoined(_ peerId: String) {
        guard peerId != currentUserId else { return }
        print("👥 [CallController] Peer joined room: \(peerId)")
        if ringingSince[peerId] == nil && !announcedPeers.contains(peerId) {
            ringingSince[peerId] = Date()
        }
        syncParticipants()

        // Predstav sa novému účastníkovi (meno + mute stav).
        if isLiveInCall, let myName = currentUserName {
            signaling.sendConfState(name: myName, muted: isMuted)
        }
    }

    private func handlePeerLeft(_ peerId: String) {
        guard isInCall else { return }
        print("👋 [CallController] Peer left: \(peerId)")
        rtc?.removePeer(peerId)
        announcedPeers.remove(peerId)
        ringingSince[peerId] = nil

        let name = participants.first(where: { $0.id == peerId })?.name
        let wasConnected = participants.first(where: { $0.id == peerId })?.state == .connected
        participants.removeAll { $0.id == peerId }
        syncParticipants()

        if callActive, wasConnected, let name {
            // Zvyšok hovoru pokračuje — povedz, kto ostal.
            if participants.isEmpty {
                showInfo("\(name) opustil hovor")
            } else {
                let rest = participants.map { $0.name }.joined(separator: ", ")
                showInfo("\(name) opustil hovor · pokračujete s: \(rest)")
            }
        }
        // Koniec hovoru pre všetkých rieši server (call-ended keď ostane posledný).
    }

    private func handlePeerBusy(_ from: String) {
        print("📵 [CallController] \(from) is busy")
        let name = participants.first(where: { $0.id == from })?.name ?? displayName(for: from)
        participants.removeAll { $0.id == from }
        ringingSince[from] = nil

        if participants.isEmpty && isInCall {
            // 1:1 hovor — druhá strana telefonuje, ukonči s hláškou.
            callFailedReason = "\(name) práve telefonuje. Skúste neskôr."
            showCallFailedAlert = true
            Task { await endCallInternal(remote: false, sendSignal: true) }
        } else {
            showInfo("\(name) práve telefonuje")
        }
    }

    private func handleConfState(from: String, name: String?, muted: Bool?) {
        if let name, !name.isEmpty {
            knownNames[from] = name
        }
        // conf-state = „som naozaj v hovore". Pamätáme si to aj keď nám ešte len
        // zvoní — po prijatí sa vďaka tomu zoznam poskladá správne.
        let isNew = !announcedPeers.contains(from)
        announcedPeers.insert(from)
        ringingSince[from] = nil
        // Ohlás sa aj ja, nech vie, že som v hovore — inak by nový účastník
        // o starších nevedel a nikto by spojenie nezačal. Odpovedáme len na
        // prvé ohlásenie, takže nevzniká nekonečné preposielanie.
        if isNew { announceMyself() }

        connectMesh(with: from)
        syncParticipants()

        if let muted, let idx = participants.firstIndex(where: { $0.id == from }) {
            participants[idx].isMuted = muted
        }
    }

    /// Meno pre e-mail: 1) ohlásené druhou stranou, 2) z kontaktov, 3) čitateľne
    /// odvodené z e-mailu (nikdy nezobrazíme surové „test.poradca2").
    private func displayName(for userId: String) -> String {
        if let known = knownNames[userId], !known.isEmpty { return known }
        if let contact = ContactsStore.shared.contacts.first(where: { $0.id == userId }),
           !contact.name.isEmpty {
            return contact.name
        }
        let local = userId.components(separatedBy: "@").first ?? userId
        let words = local
            .components(separatedBy: CharacterSet(charactersIn: "._-"))
            .filter { !$0.isEmpty }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return words.isEmpty ? userId : words.joined(separator: " ")
    }

    /// Skupina pre práve prebiehajúci konferenčný hovor (vytvorí ju, ak ešte nie je).
    /// Vráti nil pri 1:1 hovore — tam sa otvára bežný chat.
    func ensureGroupForCurrentCall() async -> ChatGroup? {
        guard participants.count > 1, let me = currentUserId else { return nil }
        var emails = participants.map { $0.id }
        emails.append(me)
        // callId zaručí, že všetci účastníci toho istého hovoru skončia
        // v jednej skupine, aj keď chat otvoria v rôznom čase.
        return await GroupStore.shared.ensure(memberEmails: emails, callId: currentCallId)
    }

    private func showInfo(_ text: String) {
        infoMessage = text
        infoMessageTask?.cancel()
        infoMessageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.infoMessage = nil }
        }
    }

    // MARK: - Hangup

    func hangup() {
        print("🔚 [CallController] hangup() requested")
        if let uuid = activeUUID() {
            callManager.endCall(uuid: uuid) // CallKit → onEnd → endCallInternal
        } else {
            Task { await endCallInternal(remote: false, sendSignal: true) }
        }
    }

    // MARK: - Mute / Speaker

    func toggleMute() {
        isMuted.toggle()
        rtc?.setMicrophoneEnabled(!isMuted)
        if let myName = currentUserName, isInCall {
            signaling.sendConfState(name: myName, muted: isMuted)
        }
    }

    func setSpeaker(_ enabled: Bool) {
        callManager.setSpeakerEnabled(enabled)
    }

    // MARK: - WebRTC setup

    private func ensureRTC() {
        if rtc != nil { return }
        let manager = WebRTCManager(signaling: signaling)
        rtc = manager
        manager.onSpeakerChanged = { [weak self] enabled in
            Task { @MainActor in self?.isSpeakerOn = enabled }
        }
        manager.onMuteChanged = { [weak self] muted in
            Task { @MainActor in self?.isMuted = muted }
        }
        manager.onPeerIceStateChanged = { [weak self] peerId, state in
            Task { @MainActor in self?.handlePeerIceState(peerId, state) }
        }
    }

    private func handlePeerIceState(_ peerId: String, _ state: CallConnectionState) {
        let iceInfo: [String: Any?] = ["call": currentCallId, "peer": peerId, "stav": state.rawValue]
        switch state {
        case .connected: AppLog.ok("ICE", iceInfo)
        case .failed: AppLog.error("ICE", iceInfo)
        case .disconnected: AppLog.warn("ICE", iceInfo)
        default: AppLog.info("ICE", iceInfo)
        }
        lastIceState = state

        switch state {
        case .connected:
            announcedPeers.insert(peerId)
            ringingSince[peerId] = nil
            syncParticipants()
            transitionToActive()

        case .failed:
            let othersConnected = participants.contains { $0.id != peerId && $0.state == .connected }
            if othersConnected {
                // Konferencia beží ďalej — vypadol len jeden účastník.
                rtc?.removePeer(peerId)
                if let idx = participants.firstIndex(where: { $0.id == peerId }) {
                    let name = participants[idx].name
                    participants.remove(at: idx)
                    showInfo("\(name) stratil spojenie")
                }
            } else if isInCall {
                callFailedReason = callActive
                    ? "Hovor sa prerušil — spojenie zlyhalo (ICE \(state.rawValue))"
                    : "Spojenie sa nepodarilo nadviazať (ICE \(state.rawValue)) — možný problém siete/firewallu"
                showCallFailedAlert = true
                Task { await endCallInternal(remote: true, sendSignal: false) }
            }

        case .closed:
            // Normálne ukončenie spojenia s peerom — nie je to chyba.
            break

        default:
            break
        }
    }

    private func transitionToActive() {
        switch callState {
        case .dialing(let n, let id), .connecting(let n, let id):
            let now = Date()
            callState = .active(peerName: n, peerId: id, startedAt: now)
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "callStartDate")
            NotificationCenter.default.post(name: Notification.Name("CallStartDateSet"), object: nil)
            AudioManager.shared.stopRingback()
            if let uuid = callUUID {
                callManager.reportOutgoingCallConnected(uuid: uuid)
            }
            cancelConnectTimeout()
            print("✅ [CallController] CALL ACTIVE")
        case .active:
            break
        default:
            print("⚠️ [CallController] Cannot go active from \(callState)")
        }
    }

    // MARK: - End / cleanup

    private func endCallInternal(remote: Bool, sendSignal: Bool) async {
        // Ukončenie môže prísť z viacerých strán naraz (CallKit, signaling, timeout).
        // Bez tejto poistky by sa čistenie vykonalo viackrát.
        guard !isEndingCall else {
            print("🔚 [CallController] endCallInternal already in progress — skipping")
            return
        }
        isEndingCall = true
        defer { isEndingCall = false }

        AppLog.info("KONIEC", ["call": currentCallId ?? UserDefaults.standard.string(forKey: "activeCallId"),
                                "od_druhej_strany": remote ? "ano" : "nie",
                                "spojene": callActive ? "ano" : "NIE",
                                "ice": lastIceState.rawValue])
        cancelConnectTimeout()
        meshRetryTask?.cancel()
        meshRetryTask = nil

        let callId = currentCallId ?? UserDefaults.standard.string(forKey: "activeCallId") ?? ""

        if sendSignal && !callId.isEmpty {
            signaling.sendLeaveCall()
        }
        if !callId.isEmpty {
            sendEndToBackend(callId: callId)
        }

        // Zmeškaný hovor: druhá strana zrušila/vypršala, kým u nás ešte zvonilo.
        let wasMissedIncoming = remote && isIncomingRinging
        isIncomingRinging = false
        incomingRingTimeoutTask?.cancel()
        incomingRingTimeoutTask = nil

        if !remote, let uuid = activeUUID() {
            callManager.endCall(uuid: uuid)
        }
        if remote, let uuid = activeUUID() {
            callManager.reportCallEnded(uuid: uuid, reason: wasMissedIncoming ? .unanswered : .remoteEnded)
        }
        if wasMissedIncoming {
            let callerName = UserDefaults.standard.string(forKey: "otherPartyName") ?? "Neznámy"
            postMissedCallNotification(from: callerName)
            let callerId = UserDefaults.standard.string(forKey: "incomingCallerId") ?? ""
            MissedCallStore.increment(for: callerId)
        }

        rtc?.leave()
        rtc = nil
        AudioManager.shared.stopRingback()
        AudioManager.shared.resetAudioSession()

        // Daj leave signálu chvíľu doletieť, potom vráť socket do idle miestnosti.
        try? await Task.sleep(nanoseconds: 400_000_000)
        signaling.leaveCallRoom()

        callState = .ended
        showCallScreen = false
        isMuted = false
        isSpeakerOn = false
        callUUID = nil
        currentCallId = nil
        isLiveInCall = false
        bufferedOffers.removeAll()
        bufferedCandidates.removeAll()
        announcedPeers.removeAll()
        ringingSince.removeAll()
        pendingSince.removeAll()
        participants = []
        knownNames = [:]
        infoMessage = nil

        for key in ["activeCallId", "activeCallUUID", "activeCallPeerId", "otherPartyName", "incomingCallerId", "callStartDate"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        NotificationCenter.default.post(name: .init("RefreshBalance"), object: nil)

        try? await Task.sleep(nanoseconds: 300_000_000)
        if case .ended = callState { callState = .idle }
    }

    /// Synchrónne zhodí zvyšky po hovore, ktorý sa zasekol. Volá sa len z VoIP
    /// pushu, kde sa nedá čakať na asynchrónne upratovanie — inak by prichádzajúci
    /// hovor nezazvonil vôbec.
    private func hardResetStuckState() {
        isIncomingRinging = false
        isLiveInCall = false
        incomingRingTimeoutTask?.cancel(); incomingRingTimeoutTask = nil
        connectTimeoutTask?.cancel(); connectTimeoutTask = nil
        meshRetryTask?.cancel(); meshRetryTask = nil
        pushPrepTask?.cancel(); pushPrepTask = nil
        rtc?.leave(); rtc = nil
        AudioManager.shared.stopRingback()
        callManager.endAllStaleCalls()
        participants = []
        announcedPeers.removeAll()
        ringingSince.removeAll()
        pendingSince.removeAll()
        bufferedOffers.removeAll()
        bufferedCandidates.removeAll()
        knownNames = [:]
        callUUID = nil
        currentCallId = nil
        showCallScreen = false
        callState = .idle
        for key in ["activeCallId", "activeCallUUID", "activeCallPeerId",
                    "otherPartyName", "incomingCallerId", "callStartDate"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func forceEndCallKit() {
        if let uuid = activeUUID() { callManager.endCall(uuid: uuid) }
    }

    /// Lokálna notifikácia „Zmeškaný hovor" pre volaného. Zvýši badge na ikone o 1.
    private func postMissedCallNotification(from callerName: String) {
        let content = UNMutableNotificationContent()
        content.title = "Zmeškaný hovor"
        content.body = callerName
        content.sound = .default
        content.badge = NSNumber(value: UIApplication.shared.applicationIconBadgeNumber + 1)
        let request = UNNotificationRequest(
            identifier: "missed-call-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Watchdog

    private func startConnectTimeout(seconds: Int) {
        cancelConnectTimeout()
        let callIdAtStart = currentCallId
        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await MainActor.run {
                // Guard: timeout patrí stále tomu istému hovoru
                guard self.currentCallId == callIdAtStart else { return }
                if !self.callActive && self.isInCall {
                    print("⚠️ Connect timeout after \(seconds)s")
                    if case .dialing = self.callState {
                        // Volaný do 30 s nezdvihol — žiadny error, len pokojná hláška.
                        AppLog.warn("NEZDVIHOL", ["call": callIdAtStart, "po": "\(seconds)s"])
                        self.showUnansweredAlert = true
                    } else {
                        AppLog.error("SPOJENIE-NENABEHLO", [
                            "call": callIdAtStart,
                            "po": "\(seconds)s",
                            "ice": self.lastIceState.rawValue,
                            "ucastnici": self.participants.map { "\($0.id):\($0.state.rawValue)" }.joined(separator: ","),
                            "v_miestnosti": self.signaling.currentRoomPeers.joined(separator: ",")
                        ])
                        self.callFailedReason = "Spojenie sa nenadviazalo do \(seconds)s (ICE: \(self.lastIceState.rawValue)) — možný problém siete alebo TURN servera"
                        self.showCallFailedAlert = true
                    }
                    Task { await self.endCallInternal(remote: false, sendSignal: true) }
                }
            }
        }
    }

    private func cancelConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
    }

    // MARK: - Helpers

    private func activeUUID() -> UUID? {
        if let u = callUUID { return u }
        if let s = UserDefaults.standard.string(forKey: "activeCallUUID"), let u = UUID(uuidString: s) { return u }
        return nil
    }

    private func requestCallStart(callerId: String, callerName: String, calleeIds: [String]) async throws -> String {
        guard let url = URL(string: "\(apiBase).call.start") else {
            throw NSError(domain: "CallController", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Neplatná adresa servera"])
        }
        guard var req = AuthManager.shared.authorizedRequest(url: url, method: "POST") else {
            throw NSError(domain: "CallController", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Chýba prihlásenie (token)"])
        }

        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // advisorId = prvý volaný (spätná kompatibilita), calleeIds = všetci (konferencia).
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "callerId": callerId,
            "callerName": callerName,
            "advisorId": calleeIds[0],
            "calleeIds": calleeIds
        ])

        let (data, response) = try await URLSession.shared.data(for: req)
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = json["message"] as? [String: Any] else {
            let raw = String(data: data.prefix(300), encoding: .utf8) ?? "?"
            throw NSError(domain: "CallController", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "call.start: neplatná odpoveď (HTTP \(httpStatus)): \(raw)"])
        }
        if let success = msg["success"] as? Bool, !success {
            // Server posiela "message" (napr. piatkové tokeny) alebo "error"
            let serverReason = (msg["message"] as? String)
                ?? (msg["error"] as? String)
                ?? "Server hovor odmietol"
            throw NSError(domain: "CallController", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: serverReason])
        }
        guard let callId = msg["callId"] as? String else {
            throw NSError(domain: "CallController", code: -5,
                          userInfo: [NSLocalizedDescriptionKey: "call.start: chýba callId v odpovedi"])
        }

        // Backend vracia sent_to = počet zariadení, na ktoré poslal VoIP push.
        // 0 = volanému nikdy nezazvoní (nemá zaregistrovaný token / push zlyhal).
        if let sentTo = msg["sent_to"] as? Int, sentTo == 0 {
            throw NSError(domain: "CallController", code: -6,
                          userInfo: [NSLocalizedDescriptionKey: "Volanému sa nepodarilo doručiť notifikáciu (sent_to=0) — nemá zaregistrované zariadenie alebo push zlyhal"])
        }

        return callId
    }

    private func sendEndToBackend(callId: String) {
        // Skutočná dĺžka SPOJENIA (nie od začiatku vyzváňania). Nezdvihnutý hovor
        // má 0 → backend nič nefakturuje.
        var connectedSeconds = 0
        if let started = UserDefaults.standard.object(forKey: "callStartDate") as? Double {
            connectedSeconds = max(0, Int(Date().timeIntervalSince1970 - started))
        }
        Task {
            guard let url = URL(string: "\(apiBase).call.end"),
                  var req = AuthManager.shared.authorizedRequest(url: url, method: "POST") else { return }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "callId": callId,
                "duration_s": connectedSeconds
            ])
            _ = try? await URLSession.shared.data(for: req)
        }
    }
}

// MARK: - Push notification handling

extension CallController {
    /// Ako naložiť s prichádzajúcim VoIP pushom.
    enum IncomingPushDecision {
        case ring       // zvoň normálne
        case duplicate  // ten istý hovor prišiel druhýkrát — ticho zahoď
        case busy       // práve telefonujeme s niekým iným
    }

    /// Volá sa z PushRegistryManager keď príde VoIP push.
    @discardableResult
    func prepareForIncomingPush(callId: String, callerName: String, callerId: String) -> IncomingPushDecision {
        bootstrapFromPersistedIfNeeded()

        // Už telefonujem alebo mi už zvoní → NEprepisuj stav aktívneho hovoru!
        if isInCall || isIncomingRinging {
            let currentCall = UserDefaults.standard.string(forKey: "activeCallId")
            if currentCall == callId {
                // Duplicitný push pre TEN ISTÝ hovor (viac registrovaných tokenov)
                // — nie je to zmeškaný hovor, len druhá kópia tej istej správy.
                AppLog.info("PUSH-DUPLIKAT", ["call": callId])
                return .duplicate
            }

            // Poistka proti zaseknutému stavu. Hovor, ktorý nikdy nenabehol
            // a visí tu už minúty, je zvyšok po zlyhaní — bez tohto by ako
            // „obsadené" odmietal úplne všetky ďalšie prichádzajúce hovory
            // a telefón by už nikdy nezazvonil.
            let stuckFor = Int(Date().timeIntervalSince(callStateChangedAt))
            if !callActive && stuckFor > 120 {
                AppLog.error("PUSH-ZASEKNUTY-STAV", ["call": callId, "visel": "\(stuckFor)s",
                                                      "stav": "\(callState)", "cistim": "ano"])
                hardResetStuckState()
            } else {
                AppLog.warn("PUSH-OBSADENE", ["call": callId, "od": callerId,
                                               "prebieha": currentCall, "stav": "\(callState)"])
                if !callerId.isEmpty {
                    signaling.sendBusy(to: callerId, callId: callId)
                }
                return .busy
            }
        }

        guard UserDefaults.standard.string(forKey: "currentUserId") != nil else {
            print("⚠️ [CallController] No persisted userId — cannot pre-connect")
            return .ring
        }

        UserDefaults.standard.set(callId, forKey: "activeCallId")
        UserDefaults.standard.set(callerName, forKey: "otherPartyName")
        UserDefaults.standard.set(callerId, forKey: "incomingCallerId")
        isIncomingRinging = true
        AppLog.info("PRICHADZAJUCI", ["call": callId, "od": callerId])

        pushPrepTask = Task {
            let peers = await SignalingClient.shared.enterCallRoom(callId: callId)
            if let peers {
                AppLog.ok("PREDPRIPOJENIE", ["call": callId, "v_miestnosti": peers.joined(separator: ",")])
            } else {
                AppLog.warn("PREDPRIPOJENIE-ZLYHALO", ["call": callId, "poznamka": "skúsi sa znova pri prijatí"])
            }
        }

        // Poistka: keby hangup od volajúceho nedorazil, po 35 s ukonči zvonenie ako zmeškané.
        incomingRingTimeoutTask?.cancel()
        incomingRingTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 35 * 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.isIncomingRinging {
                print("⚠️ [CallController] Incoming ring timeout — ending as missed")
                await self.endCallInternal(remote: true, sendSignal: false)
            }
        }
        return .ring
    }
}
