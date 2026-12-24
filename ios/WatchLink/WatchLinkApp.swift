import SwiftUI

@main
struct WatchLinkApp: App {
    @StateObject private var ble = BLEManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .onChange(of: scenePhase) { phase in
                    // при каждом открытии приложения заново запускаем рекламу для часов
                    if phase == .active { ble.restartAdvertising() }
                }
        }
    }
}
