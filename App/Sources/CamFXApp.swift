import SwiftUI

@main
struct CamFXApp: App {
    @StateObject private var state = AppState.shared

    init() {
        AppState.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state)
        } label: {
            Image(systemName: state.cameraRunning ? "camera.filters" : "camera")
        }
        .menuBarExtraStyle(.menu)

        Window("CamFX", id: "settings") {
            SettingsView(state: state, preview: state.preview)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}
