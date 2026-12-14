import SwiftUI

/// Onboarding until finished, then the tabs (Home, History, Dictionary, Settings).
struct RootView: View {
    @ObservedObject private var settings = AppSettingsModel.shared
    @State private var tab: AppTab = .home

    enum AppTab: Hashable { case home, history, dictionary, settings }

    var body: some View {
        Group {
            if settings.onboardingDone {
                TabView(selection: $tab) {
                    Tab("Home", systemImage: "waveform", value: AppTab.home) {
                        HomeView()
                    }
                    Tab("History", systemImage: "clock.arrow.circlepath", value: AppTab.history) {
                        HistoryView()
                    }
                    Tab("Dictionary", systemImage: "character.book.closed", value: AppTab.dictionary) {
                        DictionaryView()
                    }
                    Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                        SettingsView()
                    }
                }
                .tint(FlowColor.foreground)
                .transition(.opacity)
            } else {
                OnboardingView {
                    withAnimation(FlowMotion.respecting(FlowMotion.standard)) {
                        settings.onboardingDone = true
                    }
                    SessionBridge.shared.ensureSpeechModel()
                }
                .transition(.opacity)
            }
        }
        .overlay { ReturnHint() }
        .onOpenURL { url in
            #if DEBUG
            if FFDebugHooks.handle(url: url) { return }
            #endif
            if url.scheme == FFConstants.urlScheme, url.host?.lowercased() == "settings" {
                tab = .settings  // the keyboard menu's "Settings"
                return
            }
            if url.scheme == FFConstants.urlScheme {
                tab = .home
                SessionBridge.shared.handle(url: url)
            }
        }
    }
}
