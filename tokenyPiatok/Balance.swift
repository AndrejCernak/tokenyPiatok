import SwiftUI

struct BalanceView: View {
    @StateObject private var viewModel = BalanceViewModel()

    private let accent = Color.green

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {

            header

            if viewModel.isLoading {
                loading
            } else if let error = viewModel.errorMessage {
                errorView(error)
            } else {
                tokensSection
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.black.opacity(0.05), lineWidth: 1)
        )
        .onAppear {
            Task {
                if let user = AuthManager.shared.currentUser {
                    await viewModel.fetchBalance(userId: user.email)
                    UserDefaults.standard.set(viewModel.totalMinutes, forKey: "totalMinutes") // ✅ pre ClientView
                }
            }
        }
        .onChange(of: viewModel.totalMinutes) { newValue in
            UserDefaults.standard.set(newValue, forKey: "totalMinutes") // ✅ keď sa zmení po refresh
        }
    }

    // MARK: - Header
    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.15))
                    .frame(width: 44, height: 44)

                Image(systemName: "clock.fill")
                    .foregroundColor(accent)
                    .font(.system(size: 18, weight: .semibold))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Zostávajúce minúty")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Text("\(viewModel.totalMinutes)")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
            }

            Spacer()

            statusPill
        }
    }

    private var statusPill: some View {
        let hasMinutes = viewModel.totalMinutes > 0
        return Text(hasMinutes ? "AKTÍVNE" : "0 min")
            .font(.caption.weight(.semibold))
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(
                Capsule().fill((hasMinutes ? Color.green : Color.gray).opacity(0.15))
            )
            .foregroundColor(hasMinutes ? .green : .gray)
    }

    // MARK: - Loading
    private var loading: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Načítavam…")
                .foregroundStyle(.secondary)
                .font(.subheadline)
        }
        .padding(.top, 6)
    }

    // MARK: - Error
    private func errorView(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red)
            Text(text)
                .foregroundColor(.red)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 6)
    }

    // MARK: - Tokens
    private var tokensSection: some View {
        VStack(alignment: .leading, spacing: 10) {

            Divider().opacity(0.4)

            if viewModel.tokens.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "minus.circle.fill")
                        .foregroundColor(.secondary)
                    Text("Nemáš žiadne aktívne tokeny.")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                .padding(.top, 4)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(viewModel.tokens) { token in
                        tokenRow(token)
                        if token.id != viewModel.tokens.last?.id {
                            Divider().opacity(0.25)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func tokenRow(_ token: Token) -> some View {
        HStack(spacing: 12) {
            // Left icon
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.05))
                    .frame(width: 36, height: 36)

                Image(systemName: tokenIcon(for: token.status))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tokenColor(for: token.status))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Token \(token.id.prefix(6))…")
                    .font(.subheadline.weight(.semibold))

                if let year = token.issuedYear, year > 0 {
                    let yearString = String(year).replacingOccurrences(of: " ", with: "")
                    Text("Vydaný: \(yearString)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                Text("\(token.minutesRemaining) min")
                    .font(.subheadline.weight(.semibold))

                Text(localizedStatus(for: token.status).uppercased())
                    .font(.caption2.weight(.semibold))
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .background(Capsule().fill(tokenColor(for: token.status).opacity(0.15)))
                    .foregroundColor(tokenColor(for: token.status))
            }
        }
    }

    private func tokenColor(for status: String) -> Color {
        switch status.lowercased() {
        case "active": return .green
        case "listed": return .orange
        case "spent": return .gray
        default: return .blue
        }
    }

    private func tokenIcon(for status: String) -> String {
        switch status.lowercased() {
        case "active": return "checkmark.seal.fill"
        case "listed": return "tag.fill"
        case "spent": return "minus.circle.fill"
        default: return "questionmark.circle.fill"
        }
    }
    
    private func localizedStatus(for status: String) -> String {
        switch status.lowercased() {
        case "active":
            return "aktívny"
        case "listed":
            return "uvedený"
        case "spent":
            return "minutý"
        default:
            return status
        }
    }
}
