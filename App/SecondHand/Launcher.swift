import AppKit

/// The process entry point. `--render-screens <folder>` renders every screen to PNGs
/// and exits before the app proper starts: no menu bar item, no shortcut, no Keychain,
/// no permission calls, no capture, no network. Anything else runs the app.
@main
@MainActor
enum Launcher {
    static func main() {
        let args = CommandLine.arguments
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
