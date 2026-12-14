import BinderyKit
import SwiftUI

/// One app for iPhone, iPad and Mac. The screens are the same SwiftUI on all three; what
/// differs is what each platform does natively — a tab bar or a sidebar, a full-screen
/// reader or a reader window, a settings sheet or a Settings window.
@main
struct BinderyApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.open($0) }
        }
        .onChange(of: scenePhase) { _, phase in model.scenePhaseChanged(phase) }
        #if os(iOS)
        .backgroundTask(.appRefresh(AppModel.refreshTask)) { await model.backgroundRefresh() }
        #endif
        .commands {
            CommandGroup(after: .newItem) {
                Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { Task { await model.refresh() } }
                    .keyboardShortcut("r")
                    .disabled(model.shelf.pairing == nil)
            }
        }

        #if os(macOS)
        Settings {
            SettingsView()
                .environment(model)
                .frame(width: 480)
                .frame(minHeight: 420)
        }
        #endif
    }
}
