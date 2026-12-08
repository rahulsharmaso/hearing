import SwiftUI

@main
struct HearingAidMacApp: App {
    var body: some Scene {
        WindowGroup("Hearing Aid") {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}
