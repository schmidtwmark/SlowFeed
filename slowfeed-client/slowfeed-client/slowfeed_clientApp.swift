import SwiftUI

@main
struct SlowfeedApp: App {
    @State private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase


    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appState)
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    guard newPhase == .active else { return }
                    #if os(iOS)
                    // Clear iOS's stale "ghost keyboard" inset (tab bar stuck
                    // hoisted after app switching) whenever we return to the
                    // foreground. Slight delay lets the scene finish settling
                    // before we poke UIKit. See GhostKeyboardFix.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        GhostKeyboardFix.run()
                    }
                    #endif
                    if appState.selectedTab == .saved && appState.currentScreen == .main {
                        Task { await appState.loadSavedPosts() }
                    }
                }
        }
        #if os(macOS)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Refresh") {
                    Task {
                        await appState.refreshDigests()
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
            }

            CommandGroup(replacing: .newItem) {
                // Remove new window command
            }
        }
        #endif

        #if os(macOS)
        Settings {
            SettingsView()
                .environment(appState)
        }
        #endif
    }

    /// Support `slowfeed://save?url=<encoded>&title=<encoded>` deep links
    /// (e.g. from Shortcuts, Raycast, or browser bookmarklets).
    private func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "slowfeed",
              url.host?.lowercased() == "save",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawLink = components.queryItems?.first(where: { $0.name == "url" })?.value,
              !rawLink.isEmpty else {
            return
        }
        let title = components.queryItems?.first(where: { $0.name == "title" })?.value
        appState.selectedTab = .saved
        Task {
            do {
                _ = try await appState.saveLink(url: rawLink, title: title)
            } catch {
                await MainActor.run {
                    appState.error = error.localizedDescription
                }
            }
        }
    }
}
