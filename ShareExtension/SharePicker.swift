import SwiftUI

/// Súbor pripravený na odoslanie (už uložený v spoločnom úložisku).
struct SharedFile: Identifiable, Equatable {
    let url: URL
    let name: String
    var id: String { url.lastPathComponent }
}

/// Výber príjemcu priamo v okne zdieľania — appka sa neotvára.
struct SharePicker: View {
    let files: [SharedFile]
    let config: ShareConfig
    let onFinished: () -> Void
    let onCancel: () -> Void

    @State private var isSending = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                if !config.groups.isEmpty {
                    Section("Skupiny") {
                        ForEach(config.groups) { group in
                            row(name: group.name,
                                detail: "\(group.members.count) členov",
                                icon: "person.3.fill",
                                tint: .purple) {
                                send(to: group.members.first ?? "", group: group)
                            }
                        }
                    }
                }

                let advisors = config.people.filter { $0.isAdvisor }
                if !advisors.isEmpty {
                    Section("Poradcovia") {
                        ForEach(advisors) { person in
                            row(name: person.name, detail: person.id,
                                icon: "person.text.rectangle", tint: .indigo) {
                                send(to: person.id, group: nil)
                            }
                        }
                    }
                }

                let clients = config.people.filter { !$0.isAdvisor }
                if !clients.isEmpty {
                    Section("Klienti") {
                        ForEach(clients) { person in
                            row(name: person.name, detail: person.id,
                                icon: "person.fill", tint: .green) {
                                send(to: person.id, group: nil)
                            }
                        }
                    }
                }
            }
            .navigationTitle(files.count == 1 ? "Poslať súbor" : "Poslať \(files.count) súbory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Zrušiť", action: onCancel).disabled(isSending)
                }
            }
            .safeAreaInset(edge: .top) { attachments }
            .overlay { if isSending { sendingOverlay } }
            .alert("Nepodarilo sa odoslať", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
        }
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(files) { file in
                HStack(spacing: 8) {
                    Image(systemName: icon(for: file.name)).foregroundStyle(.green)
                    Text(file.name)
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func row(name: String, detail: String, icon: String, tint: Color,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.primary)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "paperplane.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(isSending)
    }

    private var sendingOverlay: some View {
        ZStack {
            Color.black.opacity(0.2).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text("Odosielam…").font(.subheadline).fontWeight(.semibold)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func icon(for filename: String) -> String {
        switch (filename as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "gif": return "photo"
        case "mov", "mp4", "m4v": return "video"
        case "pdf": return "doc.richtext"
        default: return "doc.fill"
        }
    }

    private func send(to recipient: String, group: ShareConfig.Group?) {
        guard !isSending else { return }
        isSending = true

        Task {
            do {
                for file in files {
                    try await ShareSender.send(fileURL: file.url,
                                               displayName: file.name,
                                               to: recipient,
                                               group: group,
                                               config: config)
                }
                await MainActor.run { onFinished() }
            } catch {
                await MainActor.run {
                    isSending = false
                    errorText = error.localizedDescription
                }
            }
        }
    }
}
