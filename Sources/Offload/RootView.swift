import SwiftUI

/// Switches between the welcome screen and the shell depending on whether a
/// library is open, and surfaces `AppModel` errors as alerts rather than
/// letting them crash the app.
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.bundle != nil {
                ShellView()
            } else {
                WelcomeView()
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .background(Theme.bgBase)
        .task { model.launchIfNeeded() }
        .alert("Error", isPresented: errorPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.presentedError?.message ?? "")
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { model.presentedError != nil },
            set: { isPresented in if !isPresented { model.presentedError = nil } }
        )
    }
}
