import SwiftUI

struct ForceUpdateView: View {
    @Environment(\.openURL) private var openURL
    
    var body: some View {
        ZStack {
            // Pozadie
            Color.black.opacity(0.85)
                .ignoresSafeArea()
            
            VStack(spacing: 24) {
                // Ikona
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 80))
                    .foregroundStyle(.blue)
                    .symbolEffect(.bounce, options: .repeating)
                
                VStack(spacing: 12) {
                    Text("Aktualizácia potrebná")
                        .font(.title.bold())
                        .foregroundColor(.white)
                    
                    Text("Používate zastaranú verziu aplikácie. Pre pokračovanie je potrebné stiahnuť najnovšiu verziu z App Store.")
                        .font(.body)
                        .foregroundColor(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                
                Button {
                    openAppStore()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.app.fill")
                            .font(.title3)
                        Text("Aktualizovať teraz")
                            .font(.headline)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(
                        LinearGradient(
                            colors: [.blue, .blue.opacity(0.8)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .cornerRadius(16)
                    .shadow(color: .blue.opacity(0.5), radius: 10, y: 5)
                }
                .padding(.horizontal, 32)
                .padding(.top, 8)
            }
            .padding()
        }
    }
    
    private func openAppStore() {
        // Získaj Bundle ID z Info.plist
        guard let bundleId = Bundle.main.bundleIdentifier else {
            print("❌ Cannot find bundle identifier")
            return
        }
        
        // Ak máš už App Store ID, použi ho (najlepšie riešenie)
        let appStoreID = "6752803474" // ✅ App Store ID
        
        // Primárna metóda: priamy odkaz na App Store
        if appStoreID != "YOUR_APP_STORE_ID" {
            // Máš nastavené App Store ID
            if let url = URL(string: "itms-apps://itunes.apple.com/app/id\(appStoreID)") {
                openURL(url)
                return
            }
        }
        
        // Fallback: vyhľadávanie v App Store (ak ešte nemáš App Store ID)
        // Otvorí App Store s vyhľadávaním podľa názvu appky
        let appName = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "app"
        let encodedName = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
        
        if let url = URL(string: "itms-apps://itunes.apple.com/sk/search?term=\(encodedName)") {
            openURL(url)
        }
    }
}

#Preview {
    ForceUpdateView()
}
