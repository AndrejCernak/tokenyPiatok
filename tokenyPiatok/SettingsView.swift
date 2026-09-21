import SwiftUI

/// Nastavenia appky: PIN zámok + odhlásenie.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var auth = AuthManager.shared
    @ObservedObject private var pinManager = PinManager.shared

    @State private var showPinSetup = false
    @State private var showDisablePinConfirm = false
    @State private var showLogoutConfirm = false

    private var versionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(version) (\(build))"
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    if pinManager.isPinSet {
                        Picker(selection: $pinManager.lockDelay) {
                            ForEach(PinLockDelay.allCases) { delay in
                                Text(delay.label).tag(delay)
                            }
                        } label: {
                            Label("Pýtať PIN", systemImage: "clock")
                        }

                        Button {
                            showPinSetup = true
                        } label: {
                            Label("Zmeniť PIN", systemImage: "lock.rotation")
                        }
                        Button(role: .destructive) {
                            showDisablePinConfirm = true
                        } label: {
                            Label("Vypnúť PIN", systemImage: "lock.slash")
                                .foregroundColor(.red)
                        }
                    } else {
                        Button {
                            showPinSetup = true
                        } label: {
                            Label("Nastaviť PIN", systemImage: "lock")
                        }
                    }
                } header: {
                    Text("Zabezpečenie")
                } footer: {
                    Text(pinManager.isPinSet
                         ? "PIN sa vyžiada podľa nastaveného intervalu. Krátke prepnutie do inej appky ho pri dlhšom intervale nevyžiada."
                         : "Voliteľné: pri návrate do appky sa bude pýtať PIN kód. Interval si nastavíte po jeho zapnutí.")
                }

                Section {
                    NavigationLink {
                        AppLogView()
                    } label: {
                        Label("Denník hovorov", systemImage: "doc.text.magnifyingglass")
                    }
                } header: {
                    Text("Diagnostika")
                } footer: {
                    Text("Záznam toho, čo appka robila: hovory, načítanie údajov, prihlásenie, chat. Keď niečo zlyhá, pošlite ho vývojárovi. Obsahuje e-maily a časy, nie obsah správ ani hovorov.")
                }

                Section {
                    Button(role: .destructive) {
                        showLogoutConfirm = true
                    } label: {
                        Label("Odhlásiť sa", systemImage: "rectangle.portrait.and.arrow.right")
                            .foregroundColor(.red)
                    }
                } footer: {
                    HStack {
                        Spacer()
                        Text("BFG Client \(versionString)")
                            .font(.caption2)
                        Spacer()
                    }
                    .padding(.top, 8)
                }
            }
            .navigationTitle("Nastavenia")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Hotovo") { dismiss() }
                }
            }
            .sheet(isPresented: $showPinSetup) {
                PinSetupView()
            }
            .alert("Vypnúť PIN?", isPresented: $showDisablePinConfirm) {
                Button("Zrušiť", role: .cancel) {}
                Button("Vypnúť", role: .destructive) {
                    pinManager.disablePin()
                }
            } message: {
                Text("Appka sa už nebude zamykať.")
            }
            .alert("Odhlásiť sa?", isPresented: $showLogoutConfirm) {
                Button("Zrušiť", role: .cancel) {}
                Button("Odhlásiť", role: .destructive) {
                    dismiss()
                    auth.signOut()
                }
            }
        }
    }
}

// MARK: - Nastavenie / zmena PIN kódu (dva kroky: zadaj + zopakuj)

struct PinSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var pinManager = PinManager.shared

    @State private var firstEntry = ""
    @State private var entered = ""
    @State private var isConfirmStep = false
    @State private var mismatch = false

    var body: some View {
        NavigationView {
            ZStack {
                PinBackground()

                VStack(spacing: 0) {
                    Spacer(minLength: 16)

                    PinHeader(
                        title: isConfirmStep ? "Zopakujte PIN" : "Zvoľte nový PIN",
                        subtitle: mismatch
                            ? "PIN kódy sa nezhodujú, skúste znova."
                            : "\(PinManager.pinLength) číslice",
                        subtitleIsError: mismatch
                    )

                    PinDotsView(filled: entered.count, error: mismatch)
                        .padding(.top, 28)

                    Spacer(minLength: 28)

                    PinKeypad(
                        onDigit: { digit in
                            guard entered.count < PinManager.pinLength else { return }
                            mismatch = false
                            entered.append(digit)
                            if entered.count == PinManager.pinLength {
                                stepDone()
                            }
                        },
                        onDelete: {
                            mismatch = false
                            if !entered.isEmpty { entered.removeLast() }
                        }
                    )
                    .padding(.bottom, 28)

                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 24)
            }
            .navigationTitle(pinManager.isPinSet ? "Zmena PIN" : "Nový PIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Zrušiť") { dismiss() }
                }
            }
        }
    }

    private func stepDone() {
        if !isConfirmStep {
            firstEntry = entered
            entered = ""
            isConfirmStep = true
        } else if entered == firstEntry {
            pinManager.setPin(entered)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            dismiss()
        } else {
            mismatch = true
            entered = ""
            firstEntry = ""
            isConfirmStep = false
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}
