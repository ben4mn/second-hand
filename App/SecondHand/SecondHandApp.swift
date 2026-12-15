import SwiftUI
import SecondHandCore

@main
struct SecondHandApp: App {
    @State private var permissions = PermissionsModel()

    var body: some Scene {
        MenuBarExtra("Second Hand", systemImage: "hand.point.up.left") {
            MenuContent(permissions: permissions)
        }

        Window("Permissions", id: WindowID.permissions) {
            PermissionsView(model: permissions)
                .onAppear { NSApp.activate() }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)

        Settings {
            SettingsView()
        }
    }
}

enum WindowID {
    static let permissions = "permissions"
}

struct MenuContent: View {
    let permissions: PermissionsModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(permissions.allGranted ? "Ready (pre-alpha)" : "Permissions needed")
        Divider()
        Button("Permissions...") {
            openWindow(id: WindowID.permissions)
            NSApp.activate()
        }
        SettingsLink {
            Text("Settings...")
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit Second Hand") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
