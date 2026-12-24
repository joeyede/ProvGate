import SwiftUI

@main
struct ProvGateWatchApp: App {
    @State private var model = WatchGateModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if model.isLoggedIn {
                    WatchGateView()
                } else {
                    WatchLoginView()
                }
            }
            .environment(model)
            .task { model.start() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                guard phase == .active else { return }
                Task { await model.becameActive() }
            }
        }
    }
}
