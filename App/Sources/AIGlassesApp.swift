import SwiftUI
import MWDATCore

@main
struct AIGlassesApp: App {
    @StateObject private var assistant = Assistant()

    init() {
        do { try Wearables.configure() } catch { print("[App] Meta SDK configure failed: \(error)") }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(assistant)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    // Callback from the Meta AI app after registration or a permission prompt.
                    guard URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
                    Task { _ = try? await Wearables.shared.handleUrl(url) }
                }
        }
    }
}
