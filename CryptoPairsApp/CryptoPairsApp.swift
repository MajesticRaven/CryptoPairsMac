import SwiftUI
import AppKit
import Combine

@main
@MainActor
struct CryptoPairsApp: App {
    @StateObject private var prices = PriceStore()
    @Environment(\.scenePhase) private var scenePhase

    private func updateActivity() {
        let hasVisibleWindow = NSApplication.shared.windows.contains {
            $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized
        }
        prices.setActive(NSApplication.shared.isActive && !NSApplication.shared.isHidden && hasVisibleWindow)
    }

    var body: some Scene {
        let translations = Translations(prices.settings.language)
        Window("Crypto Pairs", id: "quotes") {
            ContentView()
                .environmentObject(prices)
                .environment(\.translations, translations)
                .environment(\.locale, translations.locale)
                .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in
                    prices.updatePowerMode()
                }
                .onDisappear { prices.setActive(false) }
                .onChange(of: scenePhase, initial: true) { _, _ in
                    updateActivity()
                }
                .onReceive(Publishers.MergeMany([
                    NSApplication.didBecomeActiveNotification,
                    NSApplication.didResignActiveNotification,
                    NSApplication.didHideNotification,
                    NSApplication.didUnhideNotification,
                    NSWindow.didBecomeKeyNotification,
                    NSWindow.didMiniaturizeNotification,
                    NSWindow.didDeminiaturizeNotification
                ].map { NotificationCenter.default.publisher(for: $0) })) { _ in
                    updateActivity()
                }
        }
        .defaultSize(width: 1040, height: 760)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button(translations.text("action.refresh")) { prices.requestRefresh() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!prices.isReady || prices.isRefreshing || prices.settings.pairs.isEmpty)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(prices)
                .environment(\.translations, translations)
                .environment(\.locale, translations.locale)
        }
    }
}
