import AppKit
import SwiftUI

@main
struct OffloadApp: App {
    @State private var model = AppModel()

    init() {
        // `swift run` launches a bare executable with no app bundle, so
        // without this the window never becomes key/visible.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        // V2-M9: the app is dark-only (a pro film-tool look, not something
        // that should follow System/Light) — forcing the app's own
        // `NSAppearance` here covers window chrome and any AppKit-bridged
        // control that `.preferredColorScheme(.dark)` below doesn't reach.
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Library…") { model.presentCreatePanel() }
                    .keyboardShortcut("n", modifiers: [.command])
                Button("Open Library…") { model.presentOpenPanel() }
                    .keyboardShortcut("o", modifiers: [.command])
                Menu("Open Recent") {
                    if model.recentLibraries.isEmpty {
                        Text("No Recent Libraries")
                    } else {
                        ForEach(model.recentLibraries, id: \.self) { path in
                            Button(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent) {
                                model.open(path: path)
                            }
                        }
                    }
                }
                Divider()
                Button("Close Library") { model.closeLibrary() }
                    .keyboardShortcut("w", modifiers: [.command])
                    .disabled(model.bundle == nil)
            }
            #if DEBUG
            CommandMenu("Debug") {
                Button("Seed Demo Data") { model.seedDemoData() }
                    .disabled(model.queries == nil)
            }
            #endif
        }

        // V2-M5: standard macOS Settings window (Cmd-,), editing the
        // process-wide `AppSettings` singleton directly.
        Settings {
            SettingsView()
                .preferredColorScheme(.dark)
        }
    }
}
