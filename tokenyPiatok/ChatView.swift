    import SwiftUI
    import UniformTypeIdentifiers
    import QuickLook
    import PhotosUI
    import UIKit

    struct ChatView: View {

        @StateObject private var vm: ChatViewModel

        private let myUserId: String
        private let otherUserId: String

        @State private var showFilePicker = false
        @State private var pendingFileURL: URL? = nil
        @State private var showFilePreview = false
        @State private var selectedPhoto: PhotosPickerItem? = nil
        /// Médium čakajúce na odoslanie. Sheet ho dostáva cez `.sheet(item:)`, takže
        /// obsah sa vytvára až s hotovou hodnotou — nemôže sa stať, že sa náhľad
        /// otvorí prázdny („Nie je zvolený žiaden súbor") kým sa stav dopropaguje.
        struct PendingMedia: Identifiable {
            let url: URL
            var id: String { url.absoluteString }
        }
        @State private var pendingMedia: PendingMedia? = nil
        /// Dočasné odloženie fotky z fotoaparátu, kým sa jeho obrazovka zavrie.
        @State private var capturedPhotoURL: URL? = nil
        
        // ✅ Track keyboard focus
        @FocusState private var isInputFieldFocused: Bool
        
        // ✅ PhotosPicker state
        @State private var showPhotoPicker = false

        // 📷 Fotoaparát priamo v chate
        @State private var showCamera = false
        
        // ✅ NEW: Track selected message for reactions
        @State private var selectedMessageForReactions: ChatMessage? = nil
        @State private var showReactionPicker = false
        
        // ✅ Common emoji reactions like WhatsApp
        private let quickReactions = ["❤️", "😂", "😮", "😢", "🙏"]
        
        // ✅ NOVÝ PARAMETER: Pre zobrazenie "Návrat do hovoru"
        var callActive: Bool = false
        var onReturnToCall: (() -> Void)? = nil

        // Robust Transferable to export a picked photo/video to a file URL
        struct PickedImageFile: Transferable {
            let url: URL

            static var transferRepresentation: some TransferRepresentation {
                FileRepresentation(importedContentType: .image) { received in
                    let ext = received.file.pathExtension.isEmpty ? "jpg" : received.file.pathExtension
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(ext)
                    try FileManager.default.copyItem(at: received.file, to: tempURL)
                    return PickedImageFile(url: tempURL)
                }
            }
        }
        
        struct PickedVideoFile: Transferable {
            let url: URL

            static var transferRepresentation: some TransferRepresentation {
                FileRepresentation(importedContentType: .movie) { received in
                    let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(ext)
                    try FileManager.default.copyItem(at: received.file, to: tempURL)
                    return PickedVideoFile(url: tempURL)
                }
            }
        }

        private func exportPickedImageURL(from item: PhotosPickerItem) async throws -> URL {
            // Try video first
            if let picked: PickedVideoFile = try? await item.loadTransferable(type: PickedVideoFile.self) {
                return picked.url
            }
            
            // Try to get a direct file via Transferable for images
            if let picked: PickedImageFile = try await item.loadTransferable(type: PickedImageFile.self) {
                return picked.url
            }
            
            // Fallback: try Data only, then convert to JPEG
            if let data = try await item.loadTransferable(type: Data.self) {
                if let uiImage = UIImage(data: data), let jpeg = uiImage.jpegData(compressionQuality: 0.85) {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
                    try jpeg.write(to: url)
                    return url
                } else {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".dat")
                    try data.write(to: url)
                    return url
                }
            }
            throw NSError(domain: "PhotoPick", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unable to load picked photo/video"])
        }

        /// Skupina, ak ide o skupinovú konverzáciu (1:1 chat má nil).
        private let group: ChatGroup?
        /// Meno človeka v 1:1 chate — zobrazuje sa v hlavičke namiesto „Chat".
        private let peerName: String?

        init(myUserId: String, otherUserId: String, peerName: String? = nil, callActive: Bool = false, onReturnToCall: (() -> Void)? = nil) {
            self.myUserId = myUserId
            self.otherUserId = otherUserId
            self.peerName = peerName
            self.group = nil
            self.callActive = callActive
            self.onReturnToCall = onReturnToCall

            _vm = StateObject(
                wrappedValue: ChatViewModel(
                    myUserId: myUserId,
                    otherUserId: otherUserId
                )
            )
        }

        /// Skupinový chat.
        init(myUserId: String, group: ChatGroup, callActive: Bool = false, onReturnToCall: (() -> Void)? = nil) {
            self.myUserId = myUserId
            self.otherUserId = group.id
            self.peerName = nil
            self.group = group
            self.callActive = callActive
            self.onReturnToCall = onReturnToCall

            _vm = StateObject(
                wrappedValue: ChatViewModel(myUserId: myUserId, group: group)
            )
        }

        private var chatRoomId: String {
            let sorted = [myUserId, otherUserId].sorted()
            return "chat-\(sorted[0])-\(sorted[1])"
        }
        
        /// Hlavička konverzácie: v 1:1 meno človeka, v skupine názov skupiny
        /// a pod ním jej členovia — nech je vidieť, komu sa píše.
        @ViewBuilder
        private func chatHeader() -> some View {
            if let group {
                let others = group.others(excluding: myUserId).map { $0.name }
                VStack(spacing: 1) {
                    Text(group.name)
                        .font(.headline)
                        .lineLimit(1)
                    if !others.isEmpty {
                        Text(others.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: 260)
            } else {
                Text(peerName ?? otherUserId)
                    .font(.headline)
                    .lineLimit(1)
            }
        }

        /// V skupine zobrazíme nad bublinou meno odosielateľa (pri 1:1 netreba).
        private func senderName(for message: ChatMessage) -> String? {
            guard let group, !message.isMine else { return nil }
            if let member = group.members.first(where: {
                $0.email.caseInsensitiveCompare(message.from) == .orderedSame
            }) {
                return member.name
            }
            if let contact = ContactsStore.shared.contacts.first(where: {
                $0.id.caseInsensitiveCompare(message.from) == .orderedSame
            }) {
                return contact.name
            }
            return message.from.components(separatedBy: "@").first
        }

        private func reloadFromLocalAndScroll(_ proxy: ScrollViewProxy?) {
            // ChatViewModel drží históriu sám — stačí ho šťuchnúť a odscrollovať dole.
            NotificationCenter.default.post(name: .chatMessageReceived, object: nil)
            if let proxy { self.scrollToBottom(proxy, animated: false) }
        }

        var body: some View {
            ZStack {
                // Gradient chat background
                LinearGradient(
                    colors: [Color(.systemTeal).opacity(0.15), Color(.systemBackground)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                VStack(spacing: 0) {

                    // MARK: - Messages
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(vm.messages) { msg in
                                    ChatBubble(
                                        message: msg,
                                        onEdit: { vm.startEditing(msg) },
                                        onDelete: { vm.deleteMessage(msg) },
                                        onReact: { emoji in vm.addReaction(emoji, to: msg) },
                                        onLongPress: {
                                            // Ensure keyboard is dismissed before showing overlay
                                            isInputFieldFocused = false
                                            withAnimation(.spring(response: 0.25)) {
                                                selectedMessageForReactions = msg
                                            }
                                        },
                                        isReactionOverlayActive: selectedMessageForReactions?.id == msg.id,
                                        senderName: senderName(for: msg)
                                    )
                                    .id(msg.id)
                                }
                                
                                // ✅ FIX: Add a spacer at the bottom to ensure messages never touch input field
                                Color.clear
                                    .frame(height: 20)
                                    .id("bottomSpacer")
                            }
                            .padding(.horizontal)
                            .padding(.top, 12)
                            .padding(.bottom, 8)
                        }
                        // 🔥 CRITICAL: Set scrollDismissesKeyboard to immediately for better UX
                        .scrollDismissesKeyboard(.immediately)
                        .background(Color.clear)
                        .blur(radius: selectedMessageForReactions != nil ? 10 : 0)
                        .allowsHitTesting(selectedMessageForReactions == nil)
                        // 🔥 OPRAVA 1: Skrolovať dole hneď pri otvorení (onAppear)
                        .onAppear {
                            reloadFromLocalAndScroll(proxy)
                        }
                        // 🔥 OPRAVA 2: Skrolovať dole, keď príde nová správa
                        .onChange(of: vm.messages.count) { _ in
                            scrollToBottom(proxy, animated: true)
                        }
                        // 🔥 OPRAVA 3: Skrolovať dole, keď sa vysunie klávesnica
                        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                            scrollToBottom(proxy, animated: true)
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .signalingJoined)) { _ in
                            vm.reloadFromLocalStore()
                            reloadFromLocalAndScroll(proxy)
                        }
                    }

                    Divider()

                    // MARK: - Input (WhatsApp Style)
                    VStack(spacing: 8) {
                        // ✅ Editing indicator
                        if vm.editingMessageId != nil {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Upravuješ správu")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                    Text(vm.inputText)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("Zrušiť") {
                                    vm.cancelEditing()
                                    isInputFieldFocused = false
                                }
                                .font(.caption)
                                .foregroundColor(.red)
                            }
                            .padding(.horizontal)
                            .padding(.top, 8)
                        }
                        
                        // Odosielanie súboru — pokiaľ beží, používateľ vidí, čo sa deje.
                        if let uploading = vm.uploadingFilename {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.up.doc.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.green)

                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 6) {
                                        Text(uploading)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        Text("\(Int(vm.uploadProgress * 100)) %")
                                            .font(.caption2.weight(.bold))
                                            .foregroundColor(.secondary)
                                            .monospacedDigit()
                                    }
                                    ProgressView(value: vm.uploadProgress)
                                        .progressViewStyle(.linear)
                                        .tint(.green)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.green.opacity(0.10))
                            )
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        HStack(spacing: 10) {
                            // 📎 WhatsApp-style "+" button with menu
                            Menu {
                                Button {
                                    showFilePicker = true
                                } label: {
                                    Label("Dokument", systemImage: "doc.fill")
                                }

                                Button {
                                    showPhotoPicker = true
                                } label: {
                                    Label("Foto & Video", systemImage: "photo.fill")
                                }

                                if CameraPicker.isAvailable {
                                    Button {
                                        capturedPhotoURL = nil
                                        showCamera = true
                                    } label: {
                                        Label("Odfotiť", systemImage: "camera.fill")
                                    }
                                }
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 36, height: 36)
                                    .background(Color.blue)
                                    .clipShape(Circle())
                            }

                            // WhatsApp-style input field with rounded corners
                            HStack(spacing: 10) {
                                TextField("Napíš správu…", text: $vm.inputText, axis: .vertical)
                                    .lineLimit(1...5)
                                    .textInputAutocapitalization(.sentences)
                                    .disableAutocorrection(false)
                                    .focused($isInputFieldFocused)
                                    .padding(.vertical, 10)
                                    .padding(.leading, 4)

                                // ✅ Keyboard dismiss button (shown when keyboard is up)
                                if isInputFieldFocused {
                                    Button {
                                        isInputFieldFocused = false
                                    } label: {
                                        Image(systemName: "keyboard.chevron.compact.down")
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundColor(.secondary)
                                    }
                                    .transition(.scale.combined(with: .opacity))
                                }

                                // 📷 Fotoaparát — v poli pre správu, mizne pri písaní
                                if CameraPicker.isAvailable && vm.inputText.isEmpty {
                                    Button {
                                        isInputFieldFocused = false
                                        capturedPhotoURL = nil
                                        showCamera = true
                                    } label: {
                                        Image(systemName: "camera.fill")
                                            .font(.system(size: 17, weight: .medium))
                                            .foregroundColor(.secondary)
                                    }
                                    .accessibilityLabel("Odfotiť")
                                    .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .padding(.horizontal, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .fill(Color(.systemGray6))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .stroke(Color(.systemGray4).opacity(0.3), lineWidth: 0.5)
                            )

                            // Send button
                            Button {
                                vm.send()
                                isInputFieldFocused = false
                            } label: {
                                Image(systemName: vm.editingMessageId != nil ? "checkmark.circle.fill" : "paperplane.fill")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 36, height: 36)
                                    .background(vm.inputText.isEmpty ? Color.gray : (vm.editingMessageId != nil ? Color.blue : Color.green))
                                    .clipShape(Circle())
                            }
                            .disabled(vm.inputText.isEmpty)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .animation(.easeInOut(duration: 0.2), value: isInputFieldFocused)
                        .animation(.easeInOut(duration: 0.2), value: vm.inputText.isEmpty)
                    }
                    .background(.ultraThinMaterial)
                    .overlay(Divider(), alignment: .top)
                }
                
                // ✅ WhatsApp style reaction overlay - centralized at ChatView level
                if let selectedMsg = selectedMessageForReactions {
                    whatsAppStyleReactionOverlay(for: selectedMsg)
                }
                
                // ✅ FLOATING BUTTON: "Návrat do hovoru" keď prebieha hovor ALEBO vyzváňanie
                // Kontrolujeme activeCallId namiesto len callActive, aby sa zobrazil aj počas vyzváňania
                let activeCallId = UserDefaults.standard.string(forKey: "activeCallId")
                let hasActiveCall = callActive || (activeCallId != nil && !activeCallId!.isEmpty)
                
                if hasActiveCall {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                onReturnToCall?()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "phone.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                    Text("Návrat do hovoru")
                                        .font(.system(.subheadline, design: .rounded))
                                        .fontWeight(.semibold)
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(Color.green.opacity(0.9), in: Capsule())
                                .overlay(
                                    Capsule().stroke(.white.opacity(0.15), lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(0.2), radius: 8, x: 0, y: 4)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.bottom, 100) // Umiestnené nad input fieldom
                        .padding(.horizontal, 16)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .animation(.easeInOut, value: hasActiveCall)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { chatHeader() }
            }
            // ✅ Chybové hlásenia z ChatViewModel (napr. zlyhaný upload súboru)
            .alert("Chyba", isPresented: Binding(
                get: { vm.errorMessage != nil },
                set: { if !$0 { vm.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { vm.errorMessage = nil }
            } message: {
                Text(vm.errorMessage ?? "")
            }
            // ✅ PhotosPicker for gallery/video selection
            .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhoto, matching: .any(of: [.images, .videos]), photoLibrary: .shared())
            // 📷 Fotoaparát — po odfotení sa fotka zobrazí v tom istom náhľade ako z galérie.
            // Náhľad otvárame až v onDismiss, keď je fotoaparát naozaj zavretý (inak sa sheet nezobrazí).
            .fullScreenCover(isPresented: $showCamera, onDismiss: {
                // Náhľad otvárame až po zatvorení fotoaparátu — a rovno s URL,
                // takže sheet nikdy nedostane prázdnu hodnotu.
                if let url = capturedPhotoURL {
                    capturedPhotoURL = nil
                    pendingMedia = PendingMedia(url: url)
                }
            }) {
                CameraPicker { url in
                    capturedPhotoURL = url
                }
                .ignoresSafeArea()
            }
            // ✅ Reaction picker sheet
            .sheet(isPresented: $showReactionPicker) {
                AllEmojisPickerView(onSelect: { emoji in
                    if let msg = selectedMessageForReactions {
                        vm.addReaction(emoji, to: msg)
                    }
                    showReactionPicker = false
                    withAnimation(.spring(response: 0.25)) {
                        selectedMessageForReactions = nil
                    }
                })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
            .onAppear {
                print("📱 [ChatView] ===== onAppear =====")
                print("🔍 [ChatView] callActive: \(callActive)")
                print("🔍 [ChatView] Chat room ID: \(chatRoomId)")
                
                vm.reloadFromLocalStore()
                connectToChat() // Toto teraz skontroluje callActive pred prepnutím

                // Tento chat je otvorený → potlač banner pushu pre neho (server ho posiela vždy)
                // a označ konverzáciu za prečítanú, nech badge na ikone klesne o jej neprečítané.
                AppDelegate.currentOpenChatUserId = otherUserId
                if let group {
                    AppDelegate.currentOpenGroupId = group.id
                    GroupUnreadStore.clear(for: group.id)
                    // Server počíta neprečítané skupiny pod kľúčom „group:<id>" —
                    // otvorením chatu ich zhodíme aj z čísla na ikone appky.
                    AppDelegate.markChatRead(with: "group:\(group.id)")
                } else {
                    AppDelegate.markChatRead(with: otherUserId)
                }

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    // Nudge scroll after initial layout
                    NotificationCenter.default.post(name: .chatMessageReceived, object: nil)
                }

                print("✅ [ChatView] onAppear complete")
            }
            .onDisappear {
                // Signaling sa spravuje sám (idle miestnosť pre chat, callId počas
                // hovoru). ChatView už miestnosti nerieši.
                if AppDelegate.currentOpenChatUserId == otherUserId {
                    AppDelegate.currentOpenChatUserId = nil
                }
                if let group, AppDelegate.currentOpenGroupId == group.id {
                    AppDelegate.currentOpenGroupId = nil
                }
            }
            .onChange(of: selectedPhoto) { newItem in
                guard let item = newItem else { return }
                Task {
                    do {
                        let fileURL = try await exportPickedImageURL(from: item)
                        await MainActor.run {
                            // Store and show media preview sheet instead of sending immediately
                            pendingMedia = PendingMedia(url: fileURL)
                            selectedPhoto = nil
                        }
                    } catch {
                        print("❌ Photo/video pick failed:", error)
                    }
                }
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.item],   // všetky typy (pdf, image, video…)
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let fileURL = urls.first {
                        pendingFileURL = fileURL
                        showFilePreview = true
                    }
                case .failure(let error):
                    print("❌ File picker error:", error)
                }
            }
            .sheet(isPresented: $showFilePreview) {
                NavigationStack {
                    if let url = pendingFileURL {
                        SecurityScopedPreview(url: url)
                        .navigationTitle(url.lastPathComponent)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Zrušiť") {
                                    pendingFileURL = nil
                                    showFilePreview = false
                                }
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button {
                                    if let urlToSend = pendingFileURL {
                                        vm.sendFile(urlToSend, needsSecurityScope: true)
                                    }
                                    // Náhľad zatvoríme hneď — priebeh nahrávania sa
                                    // ďalej ukazuje priamo v chate nad písacím poľom.
                                    pendingFileURL = nil
                                    showFilePreview = false
                                } label: {
                                    Text("Poslať")
                                }
                            }
                        }
                    } else {
                        Text("Nie je vybratý žiaden súbor")
                            .padding()
                    }
                }
            }
            .sheet(item: $pendingMedia) { media in
                NavigationStack {
                    MediaPreviewView(url: media.url)
                        .navigationTitle(media.url.lastPathComponent)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Zrušiť") { pendingMedia = nil }
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Poslať") {
                                    vm.sendFile(media.url)
                                    pendingMedia = nil
                                }
                            }
                        }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                // No-op if already loaded; ensures first open after cold start refreshes
                // Trigger a light refresh by posting chatMessageReceived with nil
                NotificationCenter.default.post(name: .chatMessageReceived, object: nil)
            }
        }

        // MARK: - Helpers
        private func connectToChat() {
            // Stačí zaistiť, že trvalý socket beží pod naším userId.
            // Idle/hovorovú miestnosť rieši SignalingClient + CallController sám.
            SignalingClient.shared.start(username: myUserId)
        }

        // 🔥 UPRAVENÁ FUNKCIA: Pridal som parameter 'animated'
        private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
            // Scroll to the bottom spacer instead of last message to ensure proper spacing
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                if animated {
                    withAnimation {
                        proxy.scrollTo("bottomSpacer", anchor: .bottom)
                    }
                } else {
                    proxy.scrollTo("bottomSpacer", anchor: .bottom)
                }
            }
        }
        
        // ✅ WhatsApp style reaction overlay - rendered at ChatView level
        @ViewBuilder
        private func whatsAppStyleReactionOverlay(for message: ChatMessage) -> some View {
            ZStack {
                // Dark background overlay
                Color.black.opacity(0.75)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.spring(response: 0.25)) {
                            selectedMessageForReactions = nil
                        }
                    }
                
                VStack(spacing: 20) {
                    // Emoji reactions centered ABOVE the message
                    HStack(spacing: 6) {
                        ForEach(quickReactions, id: \.self) { emoji in
                            Button {
                                let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                                impactFeedback.impactOccurred()
                                vm.addReaction(emoji, to: message)
                                withAnimation(.spring(response: 0.25)) {
                                    selectedMessageForReactions = nil
                                }
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 36))
                                    .frame(width: 50, height: 50)
                                    .background(
                                        Circle()
                                            .fill(Color(.systemGray5))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        
                        // Plus button
                        Button {
                            let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                            impactFeedback.impactOccurred()
                            showReactionPicker = true
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 28))
                                .foregroundColor(.white)
                                .frame(width: 50, height: 50)
                                .background(
                                    Circle()
                                        .fill(Color(.systemGray5))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(Color(.systemGray6).opacity(0.95))
                    )
                    .shadow(color: .black.opacity(0.3), radius: 15, x: 0, y: 5)
                    
                    // Highlighted message preview
                    ChatBubblePreview(message: message)
                        .padding(.horizontal, 12)
                    
                    // Action buttons BELOW message (WhatsApp style menu)
                    if message.isMine && !message.isDeleted {
                        VStack(spacing: 0) {
                            if message.kind == .text {
                                Button {
                                    withAnimation(.spring(response: 0.25)) {
                                        selectedMessageForReactions = nil
                                    }
                                    vm.startEditing(message)
                                } label: {
                                    HStack {
                                        Image(systemName: "pencil")
                                            .frame(width: 24)
                                        Text("Upraviť")
                                            .font(.body)
                                        Spacer()
                                        Image(systemName: "pencil")
                                            .font(.system(size: 18))
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 14)
                                    .background(Color(.systemGray5).opacity(0.95))
                                }
                                .buttonStyle(.plain)
                                
                                Divider()
                                    .background(Color.white.opacity(0.2))
                            }
                            
                            Button {
                                withAnimation(.spring(response: 0.25)) {
                                    selectedMessageForReactions = nil
                                }
                                vm.deleteMessage(message)
                            } label: {
                                HStack {
                                    Image(systemName: "trash")
                                        .frame(width: 24)
                                    Text("Vymazať")
                                        .font(.body)
                                    Spacer()
                                    Image(systemName: "trash")
                                        .font(.system(size: 18))
                                }
                                .foregroundColor(.red)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 14)
                                .background(Color(.systemGray5).opacity(0.95))
                            }
                            .buttonStyle(.plain)
                        }
                        .cornerRadius(12)
                        .shadow(color: .black.opacity(0.3), radius: 15, x: 0, y: 5)
                        .padding(.horizontal, 50)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    // ✅ Helper view for message preview in overlay
    fileprivate struct ChatBubblePreview: View {
        let message: ChatMessage
        
        private var myBubbleColor: Color { Color.green.opacity(0.2) }
        private var otherBubbleColor: Color { Color(.secondarySystemBackground).opacity(1.1) }
        
        private var bubbleColor: Color {
            message.isMine ? myBubbleColor : otherBubbleColor
        }
        
        private var formattedTimestamp: String {
            let formatter = DateFormatter()
            formatter.dateFormat = "dd.MM.yyyy HH:mm"
            return formatter.string(from: message.timestamp)
        }
        
        var body: some View {
            HStack(alignment: .bottom, spacing: 0) {
                if message.isMine { Spacer(minLength: 40) }
                
                VStack(alignment: .leading, spacing: 4) {
                    if message.isDeleted {
                        HStack(spacing: 6) {
                            Image(systemName: "trash.slash")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(message.content)
                                .font(.body)
                                .italic()
                                .foregroundColor(.secondary)
                        }
                    } else {
                        Text(message.content)
                            .font(.body)
                            .foregroundColor(.primary)
                            .lineSpacing(2)
                    }
                    
                    HStack(spacing: 4) {
                        if message.isEdited && !message.isDeleted {
                            Text("upravené")
                                .font(.caption2)
                                .italic()
                                .foregroundColor(.secondary.opacity(0.7))
                        }
                        Text(formattedTimestamp)
                            .font(.caption2)
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(message.isDeleted ? Color.gray.opacity(0.3) : bubbleColor)
                )
                .shadow(color: Color.white.opacity(0.15), radius: 8, x: 0, y: 0)
                
                if !message.isMine { Spacer(minLength: 40) }
            }
        }
    }

    // MARK: - MediaPreviewView for images and videos
    fileprivate struct MediaPreviewView: View {
        let url: URL
        
        @State private var isVideo: Bool = false
        
        var body: some View {
            Group {
                if isVideo {
                    VideoPlayerView(url: url)
                } else {
                    AsyncImageFromURLView(url: url)
                        .cornerRadius(12)
                        .padding()
                }
            }
            .onAppear {
                checkIfVideo()
            }
        }
        
        private func checkIfVideo() {
            let ext = url.pathExtension.lowercased()
            let videoExtensions = ["mov", "mp4", "m4v", "avi", "mkv", "wmv", "flv", "webm", "3gp"]
            isVideo = videoExtensions.contains(ext)
        }
    }

    // MARK: - VideoPlayerView using AVKit
    import AVKit

    fileprivate struct VideoPlayerView: View {
        let url: URL
        
        @State private var player: AVPlayer?
        @State private var accessGranted = false
        
        var body: some View {
            Group {
                if let player = player {
                    VideoPlayer(player: player)
                        .onAppear {
                            player.play()
                        }
                        .onDisappear {
                            player.pause()
                        }
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onAppear {
                if url.isFileURL {
                    accessGranted = url.startAccessingSecurityScopedResource()
                }
                player = AVPlayer(url: url)
            }
            .onDisappear {
                player?.pause()
                player = nil
                if accessGranted {
                    url.stopAccessingSecurityScopedResource()
                    accessGranted = false
                }
            }
        }
    }

    // MARK: - AsyncImageFromURLView for asynchronously loading and displaying images from URL with security scope handling
    fileprivate struct AsyncImageFromURLView: View {
        let url: URL
        
        @State private var image: UIImage? = nil
        @State private var isLoading = true
        @State private var accessGranted = false
        
        var body: some View {
            Group {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let img = image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                } else {
                    Text("Nepodarilo sa načítať obrázok")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onAppear {
                if url.isFileURL {
                    accessGranted = url.startAccessingSecurityScopedResource()
                }
                Task {
                    await loadImage()
                }
            }
            .onDisappear {
                if accessGranted {
                    url.stopAccessingSecurityScopedResource()
                    accessGranted = false
                }
            }
        }
        
        private func loadImage() async {
            do {
                let data = try Data(contentsOf: url)
                if let uiImage = UIImage(data: data) {
                    await MainActor.run {
                        self.image = uiImage
                        self.isLoading = false
                    }
                } else {
                    await MainActor.run {
                        self.image = nil
                        self.isLoading = false
                    }
                }
            } catch {
                await MainActor.run {
                    self.image = nil
                    self.isLoading = false
                }
            }
        }
    }

    // MARK: - SecurityScopedPreview wrapper for QuickLookPreview with security scope access management
    fileprivate struct SecurityScopedPreview: UIViewControllerRepresentable {
        let url: URL
        @State private var accessGranted: Bool = false
        
        func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) { }
        
        func makeCoordinator() -> Coordinator {
            Coordinator(url: url)
        }
        
        class Coordinator: NSObject, QLPreviewControllerDataSource {
            let url: URL
            init(url: URL) { self.url = url }
            
            func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
            
            func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
                return url as QLPreviewItem
            }
        }
        
        func makeUIViewController(context: Context) -> QLPreviewController {
            if url.isFileURL {
                _ = url.startAccessingSecurityScopedResource()
            }
            return {
                let controller = QLPreviewController()
                controller.dataSource = context.coordinator
                return controller
            }()
        }
        
        func dismantleUIViewController(_ uiViewController: QLPreviewController, coordinator: Coordinator) {
            if url.isFileURL {
                url.stopAccessingSecurityScopedResource()
            }
        }
    }

    struct QuickLookPreview: UIViewControllerRepresentable {
        let url: URL

        func makeUIViewController(context: Context) -> QLPreviewController {
            let controller = QLPreviewController()
            controller.dataSource = context.coordinator
            return controller
        }

        func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

        func makeCoordinator() -> Coordinator {
            Coordinator(url: url)
        }

        class Coordinator: NSObject, QLPreviewControllerDataSource {
            let url: URL
            init(url: URL) { self.url = url }

            func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

            func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
                return url as QLPreviewItem
            }
        }
    }





