import Foundation
import CallKit
import AVFoundation
import WebRTC
// 🔔 Notifikácia pre WebRTCManager – reaguje na mute v CallKit UI
extension Notification.Name {
    static let systemMuteChanged = Notification.Name("systemMuteChanged")
}

final class CallManager: NSObject, ObservableObject {
    static let shared = CallManager()
    
    private let callController = CXCallController()
    private let provider: CXProvider
    private let signaling = SignalingClient.shared
    
    // ✅ Track desired speaker state (odraz reality, nie intent)
    private var desiredSpeakerState: Bool = false

    /// Hovory, o ktorých vie CallKit. Bez evidencie tu ostávali „duchovia":
    /// systém ukazoval prebiehajúci hovor, appka o ňom nevedela a ďalšie
    /// zvonenia sa prekrývali.
    private var knownCallUUIDs: Set<UUID> = []

    var isSpeakerEnabled: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    // Callbacks pre SwiftUI views
    var onSendHangup: (() -> Void)?
    var onAnswer: (() -> Void)?
    var onEnd: (() -> Void)?
    var onAudioActivated: (() -> Void)?
    var onAudioRouteChanged: ((Bool) -> Void)?

    private override init() {
        let cfg = CXProviderConfiguration(localizedName: "TokenyPiatok")
        cfg.supportsVideo = false
        cfg.maximumCallsPerCallGroup = 1
        cfg.supportedHandleTypes = [.generic]
        // Prichádzajúci hovor = default iPhone vyzváňanie (neurčujeme ringtoneSound).
        // Náš importovaný zvuk (ringtone.wav) sa hrá len ako ringback pri
        // odchádzajúcom hovore cez AudioManager.playRingback().

        provider = CXProvider(configuration: cfg)
        super.init()
        provider.setDelegate(self, queue: nil)
        
        // Sleduj zmeny audio routy (pasívne — len pozorujeme, nezasahujeme)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )

        print("📞 [CallManager] Initialized")
    }
    
    // MARK: - Audio Route Observer (pasívny)
    @objc private func handleAudioRouteChange(_ notification: Notification) {
        let session = AVAudioSession.sharedInstance()
        let currentRoute = session.currentRoute
        
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            print("🔊 [CallManager] Route change - no reason info")
            return
        }
        
        let isSpeakerActive = currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        
        print("🔊 [CallManager] ========== ROUTE CHANGE ==========")
        print("🔊   Reason: \(reason.rawValue) (\(reasonDescription(reason)))")
        print("🔊   Output: \(currentRoute.outputs.first?.portType.rawValue ?? "?") - \(currentRoute.outputs.first?.portName ?? "?")")
        print("🔊   Speaker: \(isSpeakerActive ? "ON" : "OFF")")
        print("🔊 ===============================================")
        
        // ✅ desiredSpeakerState = odraz reality, nie intent ktorý presadzujeme
        desiredSpeakerState = isSpeakerActive
        
        DispatchQueue.main.async { [weak self] in
            self?.onAudioRouteChanged?(isSpeakerActive)
        }
    }
    
    // Helper pre debug
    private func reasonDescription(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .unknown: return "Unknown"
        case .newDeviceAvailable: return "New Device"
        case .oldDeviceUnavailable: return "Device Removed"
        case .categoryChange: return "Category Change"
        case .override: return "Override"
        case .wakeFromSleep: return "Wake"
        case .noSuitableRouteForCategory: return "No Route"
        case .routeConfigurationChange: return "Config Change"
        @unknown default: return "Other (\(reason.rawValue))"
        }
    }

    // MARK: - Speaker Control (volané z custom CallScreen UI)
    func setSpeakerEnabled(_ enabled: Bool) {
        let session = AVAudioSession.sharedInstance()
        
        print("🔊 [CallManager] ========== SET SPEAKER ==========")
        print("🔊   Requested: \(enabled ? "ON" : "OFF")")
        
        do {
            if enabled {
                try session.overrideOutputAudioPort(.speaker)
                print("🔊 [CallManager] ✅ Speaker ENABLED")
            } else {
                try session.overrideOutputAudioPort(.none)
                print("🔊 [CallManager] ✅ Speaker DISABLED (earpiece)")
            }
            
            desiredSpeakerState = enabled
            
            let newRoute = session.currentRoute.outputs.first?.portType.rawValue ?? "Unknown"
            print("🔊   Result: \(newRoute)")
            print("🔊 =========================================")
            
        } catch {
            print("❌ [CallManager] Failed to set speaker: \(error)")
        }
    }

    // MARK: - Incoming
    /// Násilne ukončí všetky hovory, o ktorých CallKit ešte vie. Volá sa pred
    /// začatím nového hovoru — čokoľvek tu ostalo je pozostatok po zlyhaní.
    func endAllStaleCalls() {
        guard !knownCallUUIDs.isEmpty else { return }
        print("🧹 [CallManager] Clearing \(knownCallUUIDs.count) stale CallKit call(s)")
        for uuid in knownCallUUIDs {
            provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
        }
        knownCallUUIDs.removeAll()
    }

    func reportIncomingCall(uuid: UUID, handle: String, completion: ((Error?) -> Void)?) {
        let cxHandle = CXHandle(type: .generic, value: handle)
        let update = CXCallUpdate()
        update.remoteHandle = cxHandle
        update.localizedCallerName = handle

        print("📲 [CallManager] Reporting incoming call (uuid=\(uuid), handle=\(handle))")

        knownCallUUIDs.insert(uuid)
        configureAudioSessionBeforeCall()
        logAudioSessionState(prefix: "Before reportNewIncomingCall")

        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error = error {
                print("❌ [CallManager] reportNewIncomingCall failed: \(error.localizedDescription)")
                completion?(error)
            } else {
                print("✅ [CallManager] Incoming call reported successfully (uuid=\(uuid))")
                completion?(nil)
            }
        }
    }

    // MARK: - Outgoing
    func startCall(uuid: UUID, handle: String) {
        let h = CXHandle(type: .generic, value: handle.isEmpty ? "Callee" : handle)
        let start = CXStartCallAction(call: uuid, handle: h)
        print("📞 [CallManager] Starting outgoing call (uuid=\(uuid), handle=\(handle))")
        knownCallUUIDs.insert(uuid)
        configureAudioSessionBeforeCall()
        request(CXTransaction(action: start))
    }

    func reportOutgoingCallConnecting(uuid: UUID) {
        provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
        print("📡 [CallManager] Outgoing call CONNECTING (uuid=\(uuid))")
    }

    func reportOutgoingCallConnected(uuid: UUID) {
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
        print("✅ [CallManager] Outgoing call CONNECTED (uuid=\(uuid))")
    }

    // MARK: - End Call
    func endCall(uuid: UUID) {
        print("📞 [CallManager] Ending call (uuid=\(uuid))")
        request(CXTransaction(action: CXEndCallAction(call: uuid)))
    }
    
    // MARK: - Remote end (to force close CallKit UI)
    func reportCallEnded(uuid: UUID, reason: CXCallEndedReason = .remoteEnded) {
        print("📴 [CallManager] reportCallEnded (uuid=\(uuid))")
        knownCallUUIDs.remove(uuid)
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }

    // MARK: - Helpers
    private func request(_ tx: CXTransaction) {
        callController.request(tx) { [weak self] err in
            guard let err else {
                print("✅ [CallManager] CXTransaction OK: \(tx.actions.map { $0.debugDescription })")
                return
            }
            print("❌ [CallManager] CXTransaction error: \(err.localizedDescription)")

            // Ukončenie hovoru cez CallKit zlyhalo (typicky preto, že štart hovoru
            // ešte nebol spracovaný). Bez tohto by systém držal „duchа" hovoru:
            // iOS ukazuje prebiehajúci hovor, appka o ňom nevie a ďalšie hovory
            // sa správajú divne. Vynútime ukončenie priamo cez providera.
            for action in tx.actions {
                if let end = action as? CXEndCallAction {
                    print("🧹 [CallManager] Forcing call \(end.callUUID) to end")
                    self?.provider.reportCall(with: end.callUUID, endedAt: Date(), reason: .failed)
                    // Ak štart hovoru ešte nebol spracovaný, CallKit o ňom v tejto
                    // chvíli nevie a ukončenie je bez účinku — skúsime ešte raz.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        self?.provider.reportCall(with: end.callUUID, endedAt: Date(), reason: .failed)
                        self?.knownCallUUIDs.remove(end.callUUID)
                    }
                }
            }
        }
    }

    // MARK: - Audio Session
    private func configureAudioSessionBeforeCall() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord,
                                    mode: .voiceChat,
                                    options: [.allowBluetooth, .allowBluetoothA2DP])
            print("🎧 [CallManager] AudioSession pre-configured for CallKit")
        } catch {
            print("❌ [CallManager] configureAudioSessionBeforeCall error: \(error.localizedDescription)")
        }
    }



    private func logAudioSessionState(prefix: String) {
        let s = AVAudioSession.sharedInstance()
        let route = s.currentRoute
        let inputs = route.inputs.map { $0.portType.rawValue }.joined(separator: ", ")
        let outputs = route.outputs.map { $0.portType.rawValue }.joined(separator: ", ")
        print("🎛️ [AudioSession] \(prefix) — Active=\(s.isOtherAudioPlaying ? "❌" : "✅"), Category=\(s.category), Mode=\(s.mode), Inputs=[\(inputs)], Outputs=[\(outputs)]")
    }
}

// MARK: - CXProviderDelegate
extension CallManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        print("🔄 [CallManager] Provider reset")
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        print("📞 [CallManager] perform StartCallAction — fulfilling")
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        print("✅ [CallManager] perform AnswerCallAction — fulfilling")
        onAnswer?()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        print("🛑 [CallManager] ===== perform EndCallAction =====")
        knownCallUUIDs.remove(action.callUUID)

        // 🔥 CRITICAL FIX: Odošleme hangup na signaling server PRED volaním callbacks
        print("📤 [CallManager] Sending hangup via notifyLocalHangup...")
        signaling.notifyLocalHangup()
        print("✅ [CallManager] Hangup signal sent")

        // 🔥 CRITICAL FIX: Malé oneskorenie pred volaním onEnd, aby sa stihla odoslať správa
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            print("🔄 [CallManager] Calling onEnd callback after delay")
            self?.onEnd?()
            self?.onSendHangup?()
            print("✅ [CallManager] ===== EndCallAction complete =====")
        }

        action.fulfill()
    }

    // 🔇 CallKit MUTE handler
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        let isMuted = action.isMuted
        print("🎙️ [CallManager] CallKit mute toggled → \(isMuted ? "MUTED" : "UNMUTED")")

        // Delegate beží na main queue (setDelegate queue: nil) → post synchronne pred fulfill
        NotificationCenter.default.post(
            name: .systemMuteChanged,
            object: nil,
            userInfo: ["muted": isMuted]
        )

        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        print("🔊 [CallManager] Audio session ACTIVATED by CallKit")

        // Nastaviť WebRTC config (kategória, mode, sample rate), ALE bez aktivácie
        // audio enginu — to spravíme až pri ICE connected, aby ringback mohol hrať
        RTCDispatcher.dispatchAsync(on: .typeAudioSession) {
            let rtcSession = RTCAudioSession.sharedInstance()
            rtcSession.lockForConfiguration()

            let config = RTCAudioSessionConfiguration.webRTC()
            config.categoryOptions = [
                .allowBluetoothA2DP,
                .duckOthers,
                .allowBluetooth
            ]

            try? rtcSession.setConfiguration(config)
            rtcSession.audioSessionDidActivate(audioSession)
            // 🔥 ZMENA: NEZAPÍNAME isAudioEnabled tu!
            // Zapne sa v WebRTCManager keď ICE = connected
            rtcSession.unlockForConfiguration()
        }

        logAudioSessionState(prefix: "After activation")
        onAudioActivated?()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        print("🔇 [CallManager] Audio session DEACTIVATED by CallKit")
        
        RTCDispatcher.dispatchAsync(on: .typeAudioSession) {
            let rtcSession = RTCAudioSession.sharedInstance()
            rtcSession.lockForConfiguration()
            rtcSession.isAudioEnabled = false
            rtcSession.audioSessionDidDeactivate(audioSession)
            rtcSession.unlockForConfiguration()
        }
        
        desiredSpeakerState = false
    }
}
