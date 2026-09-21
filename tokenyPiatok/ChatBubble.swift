import SwiftUI
import Photos
import AVKit
import AVFoundation

// 🔥 NEW: Simple image cache for better performance
class ImageCache {
    static let shared = ImageCache()
    private var cache = NSCache<NSString, UIImage>()
    
    private init() {
        cache.countLimit = 100 // Store up to 100 images
        cache.totalCostLimit = 50 * 1024 * 1024 // 50 MB
    }
    
    func get(_ key: String) -> UIImage? {
        return cache.object(forKey: key as NSString)
    }
    
    func set(_ key: String, image: UIImage) {
        cache.setObject(image, forKey: key as NSString)
    }
    
    func remove(_ key: String) {
        cache.removeObject(forKey: key as NSString)
    }
    
    func clear() {
        cache.removeAllObjects()
    }
}

struct ChatBubble: View {

    let message: ChatMessage
    var onEdit: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onReact: ((String) -> Void)? = nil // ✅ NEW: Reaction callback
    var onLongPress: (() -> Void)? = nil // ✅ NEW: Long press callback for reaction overlay
    var isReactionOverlayActive: Bool = false // ✅ NEW: Is this message selected for reactions?
    /// Meno odosielateľa — zobrazí sa nad bublinou v skupinovom chate,
    /// aby bolo vidno, kto píše (pri 1:1 chate je nil).
    var senderName: String? = nil
    
    @State private var resolvedImageURL: URL? = nil
    @State private var isSavingImage = false
    private enum SaveResult {
        case success
        case failure
    }
    @State private var saveResult: SaveResult? = nil

    @State private var showImagePreview = false
    @State private var showActionSheet = false // ✅ NEW: Action sheet for edit/delete
    
    // ✅ NEW: Animation states
    @State private var isPressed = false
    @State private var scale: CGFloat = 1.0
    
    // ✅ Common emoji reactions like WhatsApp (len 5)
    private let quickReactions = ["❤️", "😂", "😮", "😢", "🙏"]

    private var myBubbleColor: Color { Color.green.opacity(0.18) }
    private var otherBubbleColor: Color { Color(.secondarySystemBackground) }

    private var bubbleCorners: UIRectCorner {
        message.isMine ? [.topLeft, .topRight, .bottomLeft] : [.topRight, .bottomLeft, .bottomRight]
    }

    private var bubbleColor: Color {
        message.isMine ? myBubbleColor : otherBubbleColor
    }

    var body: some View {
        VStack(alignment: message.isMine ? .trailing : .leading, spacing: 2) {
            if let senderName, !message.isMine, !senderName.isEmpty {
                Text(senderName)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
                    .padding(.leading, 14)
            }
            bubbleRow
        }
        .frame(maxWidth: .infinity, alignment: message.isMine ? .trailing : .leading)
    }

    private var bubbleRow: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if message.isMine { Spacer(minLength: 40) }
            
            // ✅ WhatsApp style: Bubble with reactions BELOW it
            ZStack(alignment: .bottomTrailing) {
                bubbleContent
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(message.isDeleted ? Color.gray.opacity(0.2) : bubbleColor)
                    )
                    .shadow(color: Color.black.opacity(isPressed ? 0.12 : 0.04), radius: isPressed ? 6 : 2, x: 0, y: isPressed ? 2 : 1)
                    .scaleEffect(isReactionOverlayActive ? 1.02 : scale)
                    .opacity(message.isDeleted ? 0.6 : 1.0)
                    // 🔥 IMPROVED: Better gesture handling that doesn't interfere with scrolling
                    .onLongPressGesture(minimumDuration: 0.5) {
                        // Long press completed - show reactions
                        if !message.isDeleted {
                            onLongPress?()
                            let notificationFeedback = UINotificationFeedbackGenerator()
                            notificationFeedback.notificationOccurred(.success)
                        }
                    } onPressingChanged: { isPressing in
                        // Visual feedback during press
                        if !message.isDeleted {
                            if isPressing {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    isPressed = true
                                    scale = 0.97
                                }
                                let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                                impactFeedback.impactOccurred()
                            } else {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) {
                                    isPressed = false
                                    scale = 1.0
                                }
                            }
                        }
                    }
                
                // ✅ WhatsApp style: Reactions BELOW bubble, slightly overlapping
                if !message.reactions.isEmpty && !isReactionOverlayActive {
                    reactionBadge
                        .offset(x: -6, y: 10)
                }
            }
            // 🔥 FIX: Only add padding when reactions are visible (not during overlay)
            .padding(.bottom, (!message.reactions.isEmpty && !isReactionOverlayActive) ? 10 : 0)

            if !message.isMine { Spacer(minLength: 40) }
        }
        .padding(.horizontal, 12)
        // ✅ Action sheet for edit/delete
        .confirmationDialog("", isPresented: $showActionSheet, titleVisibility: .hidden) {
            // Edit button (only for own text messages)
            if message.isMine && message.kind == .text && !message.isDeleted {
                Button("Upraviť") {
                    onEdit?()
                }
            }
            
            if message.isMine && !message.isDeleted {
                Button("Vymazať", role: .destructive) {
                    onDelete?()
                }
            }
            
            Button("Zrušiť", role: .cancel) {}
        }
    }
    
    // ✅ WhatsApp style reaction badge - overlapping bottom of bubble
    private var reactionBadge: some View {
        HStack(spacing: 2) {
            ForEach(Array(message.reactions.values).uniqued(), id: \.self) { emoji in
                let count = message.reactions.values.filter { $0 == emoji }.count
                HStack(spacing: 2) {
                    Text(emoji)
                        .font(.system(size: 14))
                    if count > 1 {
                        Text("\(count)")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.15), radius: 3, x: 0, y: 1)
                        .overlay(
                            Capsule()
                                .stroke(Color.gray.opacity(0.2), lineWidth: 0.5)
                        )
                )
            }
        }
        .onTapGesture {
            if let firstEmoji = Array(message.reactions.values).first {
                onReact?(firstEmoji)
            }
        }
    }

    // MARK: - Bubble content
    @ViewBuilder
    private var bubbleContent: some View {
        switch message.kind {

        case .text:
            VStack(alignment: .leading, spacing: 4) {
                // ✅ Text - bublina presne okolo textu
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

                // ✅ Timestamp inline s textom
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

        case .file:
            fileOrImageBubble
        }
    }

    private var formattedTimestamp: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy HH:mm"
        return formatter.string(from: message.timestamp)
    }

    // MARK: - File bubble
    private var fileBubble: some View {
        VStack(alignment: .leading, spacing: 8) {

            HStack(spacing: 6) {
                Image(systemName: "doc.fill")
                    .foregroundColor(.blue)

                Text(message.filename ?? "Súbor")
                    .fontWeight(.medium)
                    .lineLimit(1)
            }

            Button {
                openFile()
            } label: {
                Text("Otvoriť súbor")
                    .font(.caption)
                    .foregroundColor(.blue)
            }

            HStack {
                Spacer()
                Text(formattedTimestamp)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(Color.black.opacity(0.05))
                    )
            }
        }
    }

    private var fileOrImageBubble: some View {
        Group {
            if message.isDeleted {
                // ✅ NEW: Show "Správa bola vymazaná" for deleted media
                deletedMediaBubble
            } else if isVideoFile {
                // ✅ NEW: Video preview bubble
                videoBubble
            } else if isImageFile {
                imageBubble
            } else {
                fileBubble
            }
        }
    }

    private var isImageFile: Bool {
        guard let name = message.filename?.lowercased() else { return false }
        let exts = ["png","jpg","jpeg","gif","heic","tiff","bmp","webp"]
        return exts.contains { name.hasSuffix("." + $0) }
    }
    
    // ✅ NEW: Check if file is a video
    private var isVideoFile: Bool {
        guard let name = message.filename?.lowercased() else { return false }
        let exts = ["mov","mp4","m4v","avi","mkv","wmv","flv","webm","3gp"]
        return exts.contains { name.hasSuffix("." + $0) }
    }

    // ✅ NEW: Deleted media bubble (for images and videos)
    private var deletedMediaBubble: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "trash.slash.fill")
                    .font(.title3)
                    .foregroundColor(.secondary)
                
                VStack(alignment: .leading, spacing: 4) {
                    Text("Správa bola vymazaná")
                        .font(.body)
                        .italic()
                        .foregroundColor(.secondary)
                    
                    if let filename = message.filename {
                        Text(filename)
                            .font(.caption2)
                            .foregroundColor(.secondary.opacity(0.7))
                            .lineLimit(1)
                    }
                }
                
                Spacer()
            }
            .padding(.vertical, 8)
            
            HStack {
                Spacer()
                Text(formattedTimestamp)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(Color.black.opacity(0.05))
                    )
            }
        }
        .frame(minWidth: 200)
    }
    
    // ✅ NEW: Video bubble with video player preview
    private var videoBubble: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                // Video preview with play button overlay
                if let url = resolvedImageURL {
                    CachedVideoThumbnail(url: url, contentKey: message.content)
                        .frame(minWidth: 200, maxWidth: 280)
                        .frame(minHeight: 200, maxHeight: 280)
                        .clipped()
                        .cornerRadius(12)
                        .overlay(
                            // Play button overlay (hide when saving)
                            Group {
                                if !isSavingImage {
                                    ZStack {
                                        Circle()
                                            .fill(Color.black.opacity(0.6))
                                            .frame(width: 60, height: 60)
                                        
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 28, weight: .bold))
                                            .foregroundColor(.white)
                                            .offset(x: 2)
                                    }
                                }
                            }
                        )
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(.secondarySystemBackground))
                        .frame(width: 220, height: 220)
                        .overlay(
                            VStack(spacing: 12) {
                                ProgressView()
                                Text("Načítavam video...")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        )
                }
                
                // 🔥 NEW: HUD overlay for saving feedback (same as images)
                if isSavingImage {
                    VStack(spacing: 8) {
                        if saveResult == nil {
                            ProgressView()
                                .tint(.white)
                            Text("Ukladám video…")
                                .font(.caption)
                                .foregroundColor(.white)
                        } else if saveResult == .success {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.white)
                                .font(.system(size: 22, weight: .semibold))
                            Text("Uložené do Fotiek")
                                .font(.caption)
                                .foregroundColor(.white)
                        } else {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.white)
                                .font(.system(size: 22, weight: .semibold))
                            Text("Uloženie zlyhalo")
                                .font(.caption)
                                .foregroundColor(.white)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().stroke(.white.opacity(0.15), lineWidth: 1)
                    )
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .onTapGesture { showImagePreview = true }
            
            Button(action: { openFile() }) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                    Text("Stiahnuť video")
                }
                .font(.caption)
                .foregroundColor(.blue)
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(
                    Capsule().fill(Color.blue.opacity(0.12))
                )
            }

            HStack {
                Spacer()
                Text(formattedTimestamp)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(Color.black.opacity(0.05))
                    )
            }
        }
        .onAppear {
            if resolvedImageURL == nil {
                Task {
                    do {
                        let url = try await requestDownloadURL(key: message.content)
                        await MainActor.run { self.resolvedImageURL = url }
                    } catch {
                        print("❌ Failed to get video URL:", error)
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showImagePreview) {
            // Show video player in fullscreen
            VideoPreviewFullScreen(resolvedURL: resolvedImageURL, onDownload: {
                openFile()
            })
        }
    }

    private var imageBubble: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                // ✅ OPTIMIZED: Use cached image loading for better performance
                if let url = resolvedImageURL {
                    CachedAsyncImage(url: url, contentKey: message.content) { phase in
                        Group {
                            switch phase {
                            case .empty:
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color(.secondarySystemBackground))
                                    .frame(width: 220, height: 220)
                                    .overlay(ProgressView())
                            case .success(let image):
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(minWidth: 150, maxWidth: 280)
                                    .frame(minHeight: 150, maxHeight: 280)
                                    .clipped()
                                    .cornerRadius(12)
                            case .failure:
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color(.secondarySystemBackground))
                                    .frame(width: 220, height: 220)
                                    .overlay(
                                        Image(systemName: "photo")
                                            .resizable()
                                            .scaledToFit()
                                            .foregroundColor(.secondary)
                                            .padding(30)
                                    )
                            @unknown default:
                                EmptyView()
                            }
                        }
                    }
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(.secondarySystemBackground))
                        .frame(width: 220, height: 220)
                        .overlay(ProgressView())
                }
                
                // HUD overlay for saving feedback
                if isSavingImage {
                    VStack(spacing: 8) {
                        if saveResult == nil {
                            ProgressView()
                                .tint(.white)
                            Text("Ukladám…")
                                .font(.caption)
                                .foregroundColor(.white)
                        } else if saveResult == .success {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.white)
                                .font(.system(size: 22, weight: .semibold))
                            Text("Uložené do Fotiek")
                                .font(.caption)
                                .foregroundColor(.white)
                        } else {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.white)
                                .font(.system(size: 22, weight: .semibold))
                            Text("Uloženie zlyhalo")
                                .font(.caption)
                                .foregroundColor(.white)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().stroke(.white.opacity(0.15), lineWidth: 1)
                    )
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .onTapGesture { showImagePreview = true }

            Button(action: { openFile() }) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                    Text("Stiahnuť")
                }
                .font(.caption)
                .foregroundColor(.blue)
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(
                    Capsule().fill(Color.blue.opacity(0.12))
                )
            }

            HStack {
                Spacer()
                Text(formattedTimestamp)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(Color.black.opacity(0.05))
                    )
            }
        }
        .onAppear {
            if resolvedImageURL == nil {
                Task {
                    do {
                        let url = try await requestDownloadURL(key: message.content)
                        await MainActor.run { self.resolvedImageURL = url }
                    } catch {
                        // silently ignore; fileBubble open still works
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $showImagePreview) {
            ImagePreviewFullScreen(resolvedURL: resolvedImageURL, onDownload: {
                // Trigger the same download/save flow as the button
                openFile()
            })
        }
    }

    private func requestDownloadURL(key: String) async throws -> URL {
        let url = URL(string: "https://signalingserver-f98f.onrender.com/download-url")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "key": key
        ])

        let (data, _) = try await URLSession.shared.data(for: req)

        struct Response: Decodable {
            let downloadUrl: String
        }

        let res = try JSONDecoder().decode(Response.self, from: data)
        return URL(string: res.downloadUrl)!
    }



    // MARK: - Open file
    private func openFile() {
        Task {
            do {
                let downloadUrl = try await requestDownloadURL(key: message.content)

                // ✅ UPDATED: Handle images
                if isImageFile {
                    await MainActor.run {
                        isSavingImage = true
                        saveResult = nil
                    }

                    do {
                        let (data, _) = try await URLSession.shared.data(from: downloadUrl)
                        guard let uiImage = UIImage(data: data) else {
                            print("❌ Failed to decode image data")
                            await MainActor.run {
                                saveResult = .failure
                            }
                            await MainActor.run {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                    withAnimation { isSavingImage = false }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { saveResult = nil }
                                }
                            }
                            return
                        }

                        // Request authorization if needed
                        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                        if status == .notDetermined {
                            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                        }
                        guard status == .authorized || status == .limited else {
                            print("⚠️ Photos add-only not authorized")
                            await MainActor.run {
                                saveResult = .failure
                            }
                            await MainActor.run {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                    withAnimation { isSavingImage = false }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { saveResult = nil }
                                }
                            }
                            return
                        }

                        PHPhotoLibrary.shared().performChanges({
                            PHAssetChangeRequest.creationRequestForAsset(from: uiImage)
                        }) { success, error in
                            DispatchQueue.main.async {
                                if success {
                                    self.saveResult = .success
                                } else {
                                    print("❌ Photos save error: \(error?.localizedDescription ?? "unknown")")
                                    self.saveResult = .failure
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                    withAnimation { self.isSavingImage = false }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.saveResult = nil }
                                }
                            }
                        }
                    } catch {
                        print("❌ Download failed:", error)
                        await MainActor.run {
                            saveResult = .failure
                        }
                        await MainActor.run {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                withAnimation { isSavingImage = false }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { saveResult = nil }
                            }
                        }
                    }
                } 
                // ✅ NEW: Handle videos
                else if isVideoFile {
                    await MainActor.run {
                        isSavingImage = true
                        saveResult = nil
                    }

                    do {
                        // Download video to temp location
                        let (tempURL, _) = try await URLSession.shared.download(from: downloadUrl)
                        
                        // 🔥 FIX: Copy to a permanent temp location to prevent file deletion
                        let fileManager = FileManager.default
                        let tempDirectory = fileManager.temporaryDirectory
                        let permanentURL = tempDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
                        try fileManager.copyItem(at: tempURL, to: permanentURL)
                        
                        // Request authorization if needed
                        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                        if status == .notDetermined {
                            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                        }
                        guard status == .authorized || status == .limited else {
                            print("⚠️ Photos add-only not authorized for video")
                            // Clean up the temp file
                            try? fileManager.removeItem(at: permanentURL)
                            await MainActor.run {
                                saveResult = .failure
                            }
                            await MainActor.run {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                    withAnimation { isSavingImage = false }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { saveResult = nil }
                                }
                            }
                            return
                        }

                        // Save video to Photos library
                        PHPhotoLibrary.shared().performChanges({
                            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: permanentURL)
                        }) { success, error in
                            // Clean up the temp file after saving
                            try? fileManager.removeItem(at: permanentURL)
                            
                            DispatchQueue.main.async {
                                if success {
                                    self.saveResult = .success
                                } else {
                                    print("❌ Video save error: \(error?.localizedDescription ?? "unknown")")
                                    self.saveResult = .failure
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                    withAnimation { self.isSavingImage = false }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.saveResult = nil }
                                }
                            }
                        }
                    } catch {
                        print("❌ Video download failed:", error)
                        await MainActor.run {
                            saveResult = .failure
                        }
                        await MainActor.run {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                withAnimation { isSavingImage = false }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { saveResult = nil }
                            }
                        }
                    }
                }
                // ✅ Other files: open in browser
                else {
                    await MainActor.run { UIApplication.shared.open(downloadUrl) }
                }

            } catch {
                print("❌ Download failed:", error)
            }
        }
    }




}
struct RoundedCorner: Shape {
    var radius: CGFloat = .infinity
    var corners: UIRectCorner = .allCorners

    func path(in rect: CGRect) -> Path {
        let path = UIBezierPath(
            roundedRect: rect,
            byRoundingCorners: corners,
            cornerRadii: CGSize(width: radius, height: radius)
        )
        return Path(path.cgPath)
    }
}

struct ImagePreviewFullScreen: View {
    let resolvedURL: URL?
    let onDownload: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var uiImage: UIImage? = nil
    @State private var isLoading = true
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isLoading {
                ProgressView()
                    .tint(.white)
            }
            if let img = uiImage {
                ZoomableImage(image: img)
                    .ignoresSafeArea()
            }
        }
        .task {
            await loadImage()
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 12) {
                Button {
                    onDownload()
                } label: {
                    Label("Stiahnuť", systemImage: "arrow.down.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.top, 20)
            .padding(.trailing, 16)
        }
    }

    private func loadImage() async {
        guard let url = resolvedURL else { isLoading = false; return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            await MainActor.run {
                self.uiImage = UIImage(data: data)
                self.isLoading = false
            }
        } catch {
            await MainActor.run { self.isLoading = false }
        }
    }
}

// Simple zoomable image using UIScrollView wrapper for pinch-to-zoom
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.backgroundColor = .black
        scrollView.delegate = context.coordinator

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false

        scrollView.addSubview(imageView)
        context.coordinator.imageView = imageView

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            imageView.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor)
        ])

        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        // no-op
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            return imageView
        }
    }
}

// ✅ All Emojis Picker View (bez rýchleho výberu)
struct AllEmojisPickerView: View {
    let onSelect: (String) -> Void
    
    private let allEmojis = [
        // Smajlíky a emócie
        "😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "🙃", "😉", "😊",
        "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😙", "🥲", "😋", "😛", "😜",
        "🤪", "😝", "🤑", "🤗", "🤭", "🤫", "🤔", "🤐", "🤨", "😐", "😑", "😶",
        "😏", "😒", "🙄", "😬", "🤥", "😌", "😔", "😪", "🤤", "😴", "😷", "🤒",
        "🤕", "🤢", "🤮", "🤧", "🥵", "🥶", "😶‍🌫️", "🥴", "😵", "🤯", "🤠", "🥳",
        "🥸", "😎", "🤓", "🧐", "😕", "😟", "🙁", "☹️", "😮", "😯", "😲", "😳",
        "🥺", "😦", "😧", "😨", "😰", "😥", "😢", "😭", "😱", "😖", "😣", "😞",
        "😓", "😩", "😫", "🥱", "😤", "😡", "😠", "🤬", "😈", "👿", "💀", "☠️",
        
        // Gestá a ruky
        "👋", "🤚", "🖐", "✋", "🖖", "👌", "🤌", "🤏", "✌️", "🤞", "🤟", "🤘",
        "🤙", "👈", "👉", "👆", "🖕", "👇", "☝️", "👍", "👎", "✊", "👊", "🤛",
        "🤜", "👏", "🙌", "👐", "🤲", "🤝", "🙏", "✍️", "💅", "🤳", "💪",
        
        // Srdcia a symboly lásky
        "❤️", "🧡", "💛", "💚", "💙", "💜", "🤎", "🖤", "🤍", "💔", "❤️‍🔥", "❤️‍🩹",
        "💕", "💞", "💓", "💗", "💖", "💘", "💝", "💟",
        
        // Ostatné symboly
        "🔥", "⭐️", "✨", "💫", "💥", "💯", "✅", "❌", "⚠️", "🎉", "🎊", "🎈",
        "🎁", "🏆", "🥇", "🥈", "🥉", "⚽️", "🏀", "🎮", "🎵", "🎶", "🎤", "🎧"
    ]
    
    var body: some View {
        VStack(spacing: 0) {
            // Handle bar
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.secondary.opacity(0.3))
                .frame(width: 40, height: 5)
                .padding(.top, 12)
                .padding(.bottom, 16)
            
            Text("Vyber emoji")
                .font(.headline)
                .padding(.bottom, 16)
            
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 6), spacing: 16) {
                    ForEach(allEmojis, id: \.self) { emoji in
                        Button {
                            let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                            impactFeedback.impactOccurred()
                            onSelect(emoji)
                        } label: {
                            Text(emoji)
                                .font(.system(size: 40))
                                .frame(width: 50, height: 50)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .background(Color(.systemBackground))
    }
}

// ✅ OLD: Reaction Picker View (už sa nepoužíva, ale nechám pre kompatibilitu)
struct ReactionPickerView: View {
    let onSelect: (String) -> Void
    
    @State private var showAllEmojis = false
    
    private let quickEmojis = ["❤️", "😂", "😮", "😢", "🔥"]
    
    private let allEmojis = [
        // Smajlíky a emócie
        "😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "🙃", "😉", "😊",
        "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😙", "🥲", "😋", "😛", "😜",
        "🤪", "😝", "🤑", "🤗", "🤭", "🤫", "🤔", "🤐", "🤨", "😐", "😑", "😶",
        "😏", "😒", "🙄", "😬", "🤥", "😌", "😔", "😪", "🤤", "😴", "😷", "🤒",
        "🤕", "🤢", "🤮", "🤧", "🥵", "🥶", "😶‍🌫️", "🥴", "😵", "🤯", "🤠", "🥳",
        "🥸", "😎", "🤓", "🧐", "😕", "😟", "🙁", "☹️", "😮", "😯", "😲", "😳",
        "🥺", "😦", "😧", "😨", "😰", "😥", "😢", "😭", "😱", "😖", "😣", "😞",
        "😓", "😩", "😫", "🥱", "😤", "😡", "😠", "🤬", "😈", "👿", "💀", "☠️",
        
        // Gestá a ruky
        "👋", "🤚", "🖐", "✋", "🖖", "👌", "🤌", "🤏", "✌️", "🤞", "🤟", "🤘",
        "🤙", "👈", "👉", "👆", "🖕", "👇", "☝️", "👍", "👎", "✊", "👊", "🤛",
        "🤜", "👏", "🙌", "👐", "🤲", "🤝", "🙏", "✍️", "💅", "🤳", "💪",
        
        // Srdcia a symboly lásky
        "❤️", "🧡", "💛", "💚", "💙", "💜", "🤎", "🖤", "🤍", "💔", "❤️‍🔥", "❤️‍🩹",
        "💕", "💞", "💓", "💗", "💖", "💘", "💝", "💟",
        
        // Ostatné symboly
        "🔥", "⭐️", "✨", "💫", "💥", "💯", "✅", "❌", "⚠️", "🎉", "🎊", "🎈",
        "🎁", "🏆", "🥇", "🥈", "🥉", "⚽️", "🏀", "🎮", "🎵", "🎶", "🎤", "🎧"
    ]
    
    var body: some View {
        VStack(spacing: 0) {
            // Handle bar
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.secondary.opacity(0.3))
                .frame(width: 40, height: 5)
                .padding(.top, 12)
                .padding(.bottom, 16)
            
            if !showAllEmojis {
                // Rýchly výber - len 5 emoji
                VStack(spacing: 16) {
                    Text("Rýchly výber")
                        .font(.headline)
                    
                    HStack(spacing: 20) {
                        ForEach(quickEmojis, id: \.self) { emoji in
                            Button {
                                let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                                impactFeedback.impactOccurred()
                                onSelect(emoji)
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 50))
                                    .frame(width: 60, height: 60)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, 16)
                    
                    Button {
                        withAnimation(.spring(response: 0.3)) {
                            showAllEmojis = true
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "face.smiling")
                            Text("Vybrať iné emoji")
                        }
                        .font(.subheadline)
                        .foregroundColor(.blue)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 20)
                        .background(
                            Capsule()
                                .fill(Color.blue.opacity(0.1))
                        )
                    }
                    .padding(.bottom, 20)
                }
            } else {
                // Všetky emoji
                VStack(spacing: 0) {
                    HStack {
                        Button {
                            withAnimation(.spring(response: 0.3)) {
                                showAllEmojis = false
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.left")
                                    .font(.caption)
                                Text("Späť")
                            }
                            .foregroundColor(.blue)
                        }
                        
                        Spacer()
                        
                        Text("Všetky emoji")
                            .font(.headline)
                        
                        Spacer()
                        
                        // Invisible spacer for balance
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left")
                                .font(.caption)
                            Text("Späť")
                        }
                        .opacity(0)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 12) {
                            ForEach(allEmojis, id: \.self) { emoji in
                                Button {
                                    let impactFeedback = UIImpactFeedbackGenerator(style: .light)
                                    impactFeedback.impactOccurred()
                                    onSelect(emoji)
                                } label: {
                                    Text(emoji)
                                        .font(.system(size: 36))
                                        .frame(width: 50, height: 50)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .background(Color(.systemBackground))
    }
}

// ✅ Helper extension to get unique values while preserving order
extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

// 🔥 NEW: CachedAsyncImage for better performance
struct CachedAsyncImage<Content: View>: View {
    let url: URL
    let contentKey: String
    let content: (AsyncImagePhase) -> Content
    
    @State private var phase: AsyncImagePhase = .empty
    @State private var loadTask: Task<Void, Never>?
    
    var body: some View {
        content(phase)
            .onAppear {
                loadImage()
            }
            .onDisappear {
                loadTask?.cancel()
            }
    }
    
    private func loadImage() {
        // Check cache first
        if let cachedImage = ImageCache.shared.get(contentKey) {
            phase = .success(Image(uiImage: cachedImage))
            return
        }
        
        // Load from network
        loadTask = Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                
                guard !Task.isCancelled else { return }
                
                if let uiImage = UIImage(data: data) {
                    // Cache the image
                    ImageCache.shared.set(contentKey, image: uiImage)
                    
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        phase = .success(Image(uiImage: uiImage))
                    }
                } else {
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        phase = .failure(NSError(domain: "ImageLoad", code: -1))
                    }
                }
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    phase = .failure(error)
                }
            }
        }
    }
}

// ✅ NEW: Cached video thumbnail generator
struct CachedVideoThumbnail: View {
    let url: URL
    let contentKey: String
    
    @State private var thumbnail: UIImage?
    @State private var isLoading = true
    
    var body: some View {
        Group {
            if isLoading {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.secondarySystemBackground))
                    .overlay(
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("Načítavam video...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    )
            } else if let image = thumbnail {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.secondarySystemBackground))
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "video.slash")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text("Nepodarilo sa načítať")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    )
            }
        }
        .onAppear {
            if thumbnail == nil {
                Task {
                    await generateThumbnail()
                }
            }
        }
    }
    
    private func generateThumbnail() async {
        // Check cache first
        if let cached = ImageCache.shared.get("video_thumb_\(contentKey)") {
            await MainActor.run {
                self.thumbnail = cached
                self.isLoading = false
            }
            return
        }
        
        // Generate thumbnail from video
        let asset = AVAsset(url: url)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.maximumSize = CGSize(width: 400, height: 400)
        
        do {
            let cgImage = try imageGenerator.copyCGImage(at: .zero, actualTime: nil)
            let uiImage = UIImage(cgImage: cgImage)
            
            // Cache the thumbnail
            ImageCache.shared.set("video_thumb_\(contentKey)", image: uiImage)
            
            await MainActor.run {
                self.thumbnail = uiImage
                self.isLoading = false
            }
        } catch {
            print("❌ Failed to generate video thumbnail:", error)
            await MainActor.run {
                self.thumbnail = nil
                self.isLoading = false
            }
        }
    }
}

// ✅ NEW: Video preview fullscreen with AVPlayer
struct VideoPreviewFullScreen: View {
    let resolvedURL: URL?
    let onDownload: () -> Void
    
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var showControls = true
    
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            if isLoading {
                VStack(spacing: 16) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.5)
                    Text("Načítavam video...")
                        .foregroundColor(.white)
                }
            }
            
            if let player = player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                    .onAppear {
                        player.play()
                    }
                    .onDisappear {
                        player.pause()
                    }
                    .onTapGesture {
                        withAnimation {
                            showControls.toggle()
                        }
                    }
            }
        }
        .task {
            await loadVideo()
        }
        .overlay(alignment: .topTrailing) {
            if showControls {
                HStack(spacing: 12) {
                    Button {
                        onDownload()
                    } label: {
                        Label("Stiahnuť", systemImage: "arrow.down.circle.fill")
                            .labelStyle(.titleAndIcon)
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(.top, 20)
                .padding(.trailing, 16)
                .transition(.opacity)
            }
        }
    }
    
    private func loadVideo() async {
        guard let url = resolvedURL else {
            await MainActor.run { isLoading = false }
            return
        }
        
        await MainActor.run {
            let newPlayer = AVPlayer(url: url)
            self.player = newPlayer
            self.isLoading = false
        }
    }
}


