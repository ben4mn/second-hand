import AppKit
import SecondHandRuntime

/// The process entry point. `--render-screens <folder>` renders every screen to PNGs
/// and exits before the app proper starts: no menu bar item, no shortcut, no Keychain,
/// no permission calls, no capture, no network. Anything else runs the app.
@main
@MainActor
enum Launcher {
    static func main() {
        let args = CommandLine.arguments
        // The live permission probe: a fresh process answers what the system really
        // allows (the running app's own answer can be stale until it restarts).
        if let i = args.firstIndex(of: "--permission-probe") {
            guard i + 1 < args.count, let p = AppPermission(rawValue: args[i + 1]) else { exit(2) }
            exit(SystemPermissions.check(p) ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--render-screens") {
            guard i + 1 < args.count else {
                FileHandle.standardError.write(Data("usage: Second Hand --render-screens <output folder>\n".utf8))
                exit(2)
            }
            ScreenRenderer.run(directory: URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath))
        }
        SecondHandApp.main()
    }
}
