import SwiftUI

@main
struct FreeFlowApp: App {
    init() {
        FlowFonts.registerAll()
        FFSound.shared.preload()
        // Local AI cleanup (S1-mini via llama.cpp, app target only).
        FFCleanup.localEngine = FFS1Mini.shared
        #if DEBUG
        FFLlamaSelfTest.runIfRequested()
        #endif
        // Stats: one time history import + iCloud stats sync (daily totals only).
        FFCloudSyncController.shared.start()
        #if DEBUG
        FFDebugHooks.configureAtLaunch()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .background(FlowColor.background.ignoresSafeArea())
        }
    }
}
