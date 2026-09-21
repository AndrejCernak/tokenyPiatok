import SwiftUI

/// Celoobrazovkový PIN zámok — zobrazuje sa nad appkou, kým používateľ nezadá správny PIN.
struct PinLockView: View {
    @ObservedObject private var pinManager = PinManager.shared

    @State private var entered = ""
    @State private var wrongAttempt = false
    @State private var showForgotConfirm = false

    var body: some View {
        ZStack {
            PinBackground()

            VStack(spacing: 0) {
                Spacer(minLength: 24)

                PinHeader(
                    title: "Zadajte PIN",
                    subtitle: wrongAttempt ? "Nesprávny PIN, skúste znova." : "Aplikácia je zamknutá",
                    subtitleIsError: wrongAttempt
                )

                PinDotsView(filled: entered.count, error: wrongAttempt)
                    .padding(.top, 28)

                Spacer(minLength: 28)

                PinKeypad(
                    onDigit: { digit in
                        guard entered.count < PinManager.pinLength else { return }
                        wrongAttempt = false
                        entered.append(digit)
                        if entered.count == PinManager.pinLength {
                            submit()
                        }
                    },
                    onDelete: {
                        wrongAttempt = false
                        if !entered.isEmpty { entered.removeLast() }
                    }
                )

                Button("Zabudol som PIN") {
                    showForgotConfirm = true
                }
                .font(.subheadline)
                .foregroundColor(.blue)
                .padding(.top, 26)
                .padding(.bottom, 8)

                Spacer(minLength: 8)
            }
            .padding(.horizontal, 24)
        }
        .alert("Zabudnutý PIN", isPresented: $showForgotConfirm) {
            Button("Zrušiť", role: .cancel) {}
            Button("Odhlásiť sa", role: .destructive) {
                pinManager.forgotPin()
            }
        } message: {
            Text("PIN sa zruší a budete odhlásený. Po novom prihlásení heslom si môžete nastaviť nový PIN.")
        }
    }

    private func submit() {
        if pinManager.verify(entered) {
            entered = ""
            pinManager.unlock()
        } else {
            wrongAttempt = true
            entered = ""
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}

// MARK: - Pozadie (nepriehľadné — nesmie cez neho presvitať appka)

struct PinBackground: View {
    var body: some View {
        ZStack {
            Color(.systemBackground)
            LinearGradient(
                colors: [Color.blue.opacity(0.14), Color.clear],
                startPoint: .top,
                endPoint: .center
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - Hlavička (ikona zámku + nadpis)

struct PinHeader: View {
    let title: String
    let subtitle: String
    var subtitleIsError: Bool = false

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                    .frame(width: 76, height: 76)
                Image(systemName: "lock.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundColor(.blue)
            }

            Text(title)
                .font(.title2.weight(.bold))

            Text(subtitle)
                .font(.subheadline)
                .foregroundColor(subtitleIsError ? .red : .secondary)
                .multilineTextAlignment(.center)
                .animation(.easeInOut(duration: 0.15), value: subtitle)
        }
    }
}

// MARK: - Bodky

struct PinDotsView: View {
    let filled: Int
    var error: Bool = false

    var body: some View {
        HStack(spacing: 22) {
            ForEach(0..<PinManager.pinLength, id: \.self) { i in
                Circle()
                    .strokeBorder(error ? Color.red : Color.blue.opacity(0.55), lineWidth: 1.5)
                    .background(
                        Circle().fill(i < filled ? (error ? Color.red : Color.blue) : Color.clear)
                    )
                    .frame(width: 15, height: 15)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: filled)
    }
}

// MARK: - Číselná klávesnica

struct PinKeypad: View {
    let onDigit: (String) -> Void
    let onDelete: () -> Void

    private let rows: [[String]] = [
        ["1", "2", "3"],
        ["4", "5", "6"],
        ["7", "8", "9"],
        ["", "0", "⌫"]
    ]

    private let buttonSize: CGFloat = 72

    var body: some View {
        VStack(spacing: 16) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 26) {
                    ForEach(row, id: \.self) { key in
                        keypadButton(key)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func keypadButton(_ key: String) -> some View {
        if key.isEmpty {
            Color.clear.frame(width: buttonSize, height: buttonSize)
        } else if key == "⌫" {
            Button {
                onDelete()
            } label: {
                Image(systemName: "delete.left")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundColor(.secondary)
                    .frame(width: buttonSize, height: buttonSize)
            }
            .buttonStyle(PinKeyStyle(filled: false))
        } else {
            Button {
                onDigit(key)
            } label: {
                Text(key)
                    .font(.system(size: 32, weight: .regular, design: .rounded))
                    .foregroundColor(.primary)
                    .frame(width: buttonSize, height: buttonSize)
            }
            .buttonStyle(PinKeyStyle(filled: true))
        }
    }
}

/// Kruhové tlačidlo klávesnice so stlačeným stavom.
private struct PinKeyStyle: ButtonStyle {
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle().fill(
                    filled
                        ? Color(.secondarySystemBackground).opacity(configuration.isPressed ? 0.5 : 1)
                        : Color.clear
                )
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
