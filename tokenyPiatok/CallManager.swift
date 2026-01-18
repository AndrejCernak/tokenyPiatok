import Foundation
import CallKit
import AVFoundation

// 🔔 Notifikácia pre WebRTCManager – reaguje na mute v CallKit UI
extension Notification.Name {
    static let systemMuteChanged = Notification.Name("systemMuteChanged")
}

final class CallManager: NSObject, ObservableObject {
    static let shared = CallManager()
    
    private let callController = CXCallController()
    private let provider: CXProvider
    private let signaling = SignalingClient.shared


    // Callbacks pre SwiftUI views
    var onSendHangup: (() -> Void)?
    var onAnswer: (() -> Void)?
    var onEnd: (() -> Void)?
    var onAudioActivated: (() -> Void)?

    private override init() {
        let cfg = CXProviderConfiguration(localizedName: "TokenyPiatok")
        cfg.supportsVideo = false
        cfg.maximumCallsPerCallGroup = 1
        cfg.supportedHandleTypes = [.generic]
        cfg.ringtoneSound = "ring.caf"

        provider = CXProvider(configuration: cfg)
        super.init()
        provider.setDelegate(self, queue: nil)

        print("📞 [CallManager] Initialized")
    }

    // MARK: - Incoming
    func reportIncomingCall(uuid: UUID, handle: String, completion: ((Error?) -> Void)?) {
        let cxHandle = CXHandle(type: .generic, value: handle)
        let update = CXCallUpdate()
        update.remoteHandle = cxHandle
        update.localizedCallerName = handle

        print("📲 [CallManager] Reporting incoming call (uuid=\(uuid), handle=\(handle))")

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
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }



    // MARK: - Helpers
    private func request(_ tx: CXTransaction) {
        callController.request(tx) { err in
            if let err = err {
                print("❌ [CallManager] CXTransaction error: \(err.localizedDescription)")
            } else {
                print("✅ [CallManager] CXTransaction OK: \(tx.actions.map { $0.debugDescription })")
            }
        }
    }

    // MARK: - Audio Session
    private func configureAudioSessionBeforeCall() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord,
                                    mode: .default,
                                    options: [.allowBluetooth, .allowBluetoothA2DP, .duckOthers])
            try session.setActive(false)
            print("🎧 [CallManager] AudioSession ready for CallKit (inactive, waiting for activation)")
        } catch {
            print("❌ [CallManager] configureAudioSessionBeforeCall error: \(error.localizedDescription)")
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord,
                                    mode: .voiceChat,
                                    options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker])
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.01)
            print("🎚️ [CallManager] AudioSession configured for CallKit")
        } catch {
            print("❌ [CallManager] configureAudioSession error: \(error.localizedDescription)")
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
        print("🛑 [CallManager] perform EndCallAction → hangup")

        // 🔥 Odošleme hangup na signaling server
        signaling.notifyLocalHangup()

        onEnd?()
        onSendHangup?()

        action.fulfill()
    }


    // 🔇 CallKit MUTE handler — úplne fixnutý
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        let isMuted = action.isMuted
        print("🎙️ [CallManager] CallKit mute toggled → \(isMuted ? "MUTED" : "UNMUTED")")

        // 🔁 Odošli event do WebRTCManageru — reaguje len raz
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .systemMuteChanged,
                object: nil,
                userInfo: ["muted": isMuted]
            )
        }

        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        print("🔊 [CallManager] Audio session ACTIVATED by CallKit")
        configureAudioSession()
        logAudioSessionState(prefix: "After activation")
        onAudioActivated?()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        print("🔇 [CallManager] Audio session DEACTIVATED by CallKit")
        logAudioSessionState(prefix: "After deactivation")

        // 🔥 Kritické → ak používateľ odmietne hovor swipom alebo systém ukončí hovor
        print("🛑 [CallManager] didDeactivate → sending hangup to signaling server")
    }

}

