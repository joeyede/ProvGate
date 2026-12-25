import SwiftUI

@main
struct ProvGateWatchApp: App {
    @State private var model = WatchGateModel(phone: PhoneLoginReceiver())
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
            // A new stack on login and logout, so Settings doesn't stay open on top.
            .id(model.isLoggedIn)
            .environment(model)
            .task { model.start() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                guard phase == .active else { return }
                Task { await model.becameActive() }
            }
        }
    }
}
