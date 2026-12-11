import SwiftUI

@main
struct WakeUpApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Log.write("🚀 App 程序啟動")
        // 早晨階段按停止時，Intent 會問 App 現在是不是確定在家
        MorningHooks.canRingNow = {
            await MainActor.run { MorningController.shared.isHomeNow() }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.onActive() } else { model.onInactive() }
        }
    }
}
