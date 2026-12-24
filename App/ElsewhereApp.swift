import SwiftUI

@main
struct ElsewhereApp: App {
    @State private var spoofer = Spoofer()
    @State private var refresher = Refresher()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(spoofer)
                .environment(refresher)
                .tint(.primary)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    guard phase == .active else { return }
                    refresher.attach(to: spoofer)
                    Task { await refresher.refreshIfDue() }
                }
        }
    }
}
