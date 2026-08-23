import AppKit
import SwiftUI

@main
struct OffloadApp: App {
    init() {
        // `swift run` launches a bare executable with no app bundle, so
        // without this the window never becomes key/visible.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup {
            Text("Offload")
        }
    }
}
