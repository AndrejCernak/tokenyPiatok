import SwiftUI

struct DebugOverlay: View {
    @StateObject private var log = DebugLog.shared
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(expanded ? "🐛 Debug" : "🐛")
                    .font(.system(size: 11, weight: .bold))
                Spacer()
                if expanded {
                    Button("Copy") { log.copyToClipboard() }
                        .font(.system(size: 11))
                    Button("Clear") { log.clear() }
                        .font(.system(size: 11))
                }
                Button(expanded ? "▼" : "▲") { expanded.toggle() }
                    .font(.system(size: 11, weight: .bold))
            }
            .padding(6)
            .foregroundColor(.white)
            .background(Color.black.opacity(0.85))

            if expanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(log.lines.enumerated()), id: \.offset) { idx, line in
                                Text(line)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundColor(.green)
                                    .lineLimit(nil)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(idx)
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 250)
                    .background(Color.black.opacity(0.8))
                    .onChange(of: log.lines.count) { _ in
                        if let last = log.lines.indices.last {
                            withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .cornerRadius(8)
        .padding(.horizontal, 8)
    }
}
