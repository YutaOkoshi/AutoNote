import AutoNoteCore
import SwiftUI

/// The entry point: the app, or the layout loop check (`LayoutCheck`) when `AUTONOTE_LAYOUT_CHECK` is set.
@main
enum AutoNoteMain {
    @MainActor static func main() {
        if let scenario = ProcessInfo.processInfo.environment[LayoutCheck.environmentKey], !scenario.isEmpty {
            LayoutCheck.run(scenario)
        }
        AutoNoteApp.main()
    }
}

struct AutoNoteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(shell: appDelegate.shell)
        } label: {
            MenuBarLabel(shell: appDelegate.shell)
        }

        // The main window. Opened through `AppShell.open`, which activates the app first (ruling X37).
        Window("AutoNote", id: AppShell.mainWindowID) {
            MainWindow(shell: appDelegate.shell)
        }
        .defaultLaunchBehavior(.suppressed)

        // The settings window. Opened by 設定… (activate first, then `openSettings`) and by the main window's band.
        SwiftUI.Settings {
            SettingsView(shell: appDelegate.shell)
        }
    }
}
