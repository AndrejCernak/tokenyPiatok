import SwiftUI

/// Prezeranie diagnostického denníka (Nastavenia → Diagnostika).
/// Keď niečo zlyhá, tento výpis povie, v ktorom kroku to zaseklo, a dá sa
/// odoslať ďalej bez pripájania telefónu k počítaču.
struct AppLogView: View {
    @State private var text: String = ""
    @State private var showClearConfirm = false
    /// Zobraziť len chyby a varovania — na rýchle nájdenie problému.
    @State private var onlyProblems = false

    private var shown: String {
        guard onlyProblems else { return text }
        return text
            .components(separatedBy: "\n")
            .filter { $0.contains("❌") || $0.contains("⚠️") }
            .joined(separator: "\n")
    }

    var body: some View {
        Group {
            if shown.isEmpty {
                ContentUnavailableView(
                    onlyProblems ? "Žiadne chyby" : "Denník je prázdny",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(onlyProblems
                                      ? "Zatiaľ sa nič nepokazilo."
                                      : "Záznam pribudne pri ďalšej činnosti appky.")
                )
            } else {
                ScrollView {
                    Text(shown)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .defaultScrollAnchor(.bottom)
            }
        }
        .navigationTitle("Denník hovorov")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        text = AppLog.shared.text
                    } label: {
                        Label("Obnoviť", systemImage: "arrow.clockwise")
                    }
                    Button {
                        onlyProblems.toggle()
                    } label: {
                        Label(onlyProblems ? "Zobraziť všetko" : "Len chyby",
                              systemImage: onlyProblems ? "list.bullet" : "exclamationmark.triangle")
                    }
                    if !text.isEmpty {
                        ShareLink(item: shown) {
                            Label("Zdieľať", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Label("Vymazať", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear { text = AppLog.shared.text }
        .alert("Vymazať denník?", isPresented: $showClearConfirm) {
            Button("Zrušiť", role: .cancel) {}
            Button("Vymazať", role: .destructive) {
                AppLog.shared.clear()
                text = ""
            }
        }
    }
}
