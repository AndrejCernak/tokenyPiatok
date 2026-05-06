import Foundation
import SwiftUI
import Clerk
import AVFoundation

final class CallCoordinator: ObservableObject {
    static let shared = CallCoordinator()

    @Published var showCallScreen = false
    @Published var callActive = false
    @Published var isMuted = false
    @Published var isSpeakerOn = false
    @Published var otherPartyName = ""
    @Published var rtc: WebRTCManager?

    private(set) var callUUID: UUID?
    private let callManager = CallManager.shared

    private init() {}

    // Call this from AppDelegate.didFinishLaunchingWithOptions, before any UI loads.
    func setup() {
        callManager.onAnswer = { [weak self] in
            DispatchQueue.main.async { self?.handleIncomingAnswered() }
        }
        callManager.onEnd = { [weak self] in
            DispatchQueue.main.async { self?.hangup() }
        }
        callManager.onSendHangup = {
            guard let id = UserDefaults.standard.string(forKey: "activeCallId") else { return }
            SignalingClient.shared.sendHangup(callId: id)
        }
        callManager.onAudioActivated = { [weak self] in
            self?.rtc?.reactivateAfterCallKit()
        }
    }

    // MARK: - Incoming call answered via CallKit UI

    private func handleIncomingAnswered() {
        let sig = SignalingClient.shared
        let newRTC = WebRTCManager(signaling: sig)
        rtc = newRTC

        otherPartyName = UserDefaults.standard.string(forKey: "otherPartyName") ?? "Poradca"

        newRTC.onSpeakerChanged = { [weak self] v in DispatchQueue.main.async { self?.isSpeakerOn = v } }
        newRTC.onMuteChanged   = { [weak self] v in DispatchQueue.main.async { self?.isMuted = v } }

        if let uuidStr = UserDefaults.standard.string(forKey: "activeCallUUID"),
           let uuid = UUID(uuidString: uuidStr) {
            callUUID = uuid
        }

        if let id = UserDefaults.standard.string(forKey: "activeCallId") {
            let uid = Clerk.shared.user?.id ?? "unknown"
            sig.connect(roomId: id, username: uid)
            sig.sendAccept(callId: id)
        }

        sig.onCallEnded = { [weak self] _ in
            DispatchQueue.main.async {
                if let u = self?.callUUID {
                    CallManager.shared.reportCallEnded(uuid: u, reason: .remoteEnded)
                }
                self?.hangup()
            }
        }

        callActive = true
        showCallScreen = true
        AudioManager.shared.stopRingtone()
    }

    // MARK: - Outgoing call support (called from ClientView)

    // Called immediately when the user taps "Call", before the API responds.
    func prepareOutgoingCall(uuid: UUID, placeholderName: String) {
        callUUID = uuid
        otherPartyName = placeholderName
        callActive = false
        showCallScreen = true
    }

    // Called after the backend returns a callId and advisor name.
    func beginOutgoingCall(uuid: UUID, callId: String, advisorName: String, userId: String) {
        callUUID = uuid
        otherPartyName = advisorName

        let sig = SignalingClient.shared
        let newRTC = WebRTCManager(signaling: sig)
        rtc = newRTC

        newRTC.onSpeakerChanged = { [weak self] v in DispatchQueue.main.async { self?.isSpeakerOn = v } }
        newRTC.onMuteChanged   = { [weak self] v in DispatchQueue.main.async { self?.isMuted = v } }

        sig.connect(roomId: callId, username: userId)

        sig.onCallAccepted = { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async {
                AudioManager.shared.stopRingtone()
                if let u = self.callUUID {
                    self.callManager.reportOutgoingCallConnected(uuid: u)
                }
                self.rtc?.startCall()
                self.callActive = true
            }
        }

        sig.onCallEnded = { [weak self] _ in
            DispatchQueue.main.async {
                if let u = self?.callUUID {
                    CallManager.shared.reportCallEnded(uuid: u, reason: .remoteEnded)
                }
                self?.hangup()
            }
        }
    }

    // MARK: - Hangup

    func hangup() {
        let id = UserDefaults.standard.string(forKey: "activeCallId") ?? ""
        if !id.isEmpty {
            Task { await self.sendEndToServer(callId: id) }
        }

        rtc?.leave()
        rtc = nil
        SignalingClient.shared.close()

        // Clear callUUID before calling endCall to prevent re-entry loop
        let uuid = callUUID
        callUUID = nil
        if let uuid {
            callManager.endCall(uuid: uuid)
        }

        AudioManager.shared.stopRingtone()
        AudioManager.shared.resetAudioSession()

        showCallScreen = false
        callActive = false
        isMuted = false
        isSpeakerOn = false
        otherPartyName = ""

        UserDefaults.standard.removeObject(forKey: "activeCallUUID")
        UserDefaults.standard.removeObject(forKey: "activeCallId")
        UserDefaults.standard.removeObject(forKey: "otherPartyName")

        NotificationCenter.default.post(name: .init("RefreshBalance"), object: nil)
    }

    @MainActor
    private func sendEndToServer(callId: String) async {
        guard let session = Clerk.shared.session,
              let tokenResource = try? await session.getToken(),
              let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.call.end") else { return }

        let jwt = tokenResource.jwt

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["callId": callId])
        try? await URLSession.shared.data(for: req)
    }
}
