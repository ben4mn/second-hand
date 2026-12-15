import AppKit
import SecondHandCore
import SecondHandRuntime

/// `--ui-snapshot <dir>`: opens the command bar, the settings window and a sample HUD,
/// writes PNGs of them to `<dir>`, and quits. For docs and review. Never starts a
/// task and never sends input.
@MainActor
struct UISnapshot {
    let model: AppModel
    let delegate: AppDelegate
    let directory: URL

    static var requestedDirectory: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--ui-snapshot"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath)
    }

    func run() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        delegate.commandBar.show(prefill: "Open TextEdit and type hello")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            var lines: [String] = []
            if let bar = NSApp.windows.first(where: { $0 is FloatingPanel && $0.isVisible }) {
                lines.append("command-bar \(bar.windowNumber)")
                write(bar, "command-bar.png")
                flush(lines)
                try? await Task.sleep(for: .seconds(3))
            }
            delegate.commandBar.hide()

            delegate.showSettings()
            try? await Task.sleep(for: .seconds(1.5))
            if let settings = WindowManager.shared.window("settings") {
                lines.append("settings \(settings.windowNumber)")
                write(settings, "settings.png")
            }
            flush(lines)
            Log.app.info("UI snapshot written to \(directory.path, privacy: .public)")
            // Stay up briefly so an external `screencapture -l` can grab the windows too.
            try? await Task.sleep(for: .seconds(6))
            NSApp.terminate(nil)
        }
    }

    private func flush(_ lines: [String]) {
        try? lines.joined(separator: "\n").appending("\n").write(to: directory.appending(path: "windows.txt"), atomically: true, encoding: .utf8)
    }

    private func write(_ window: NSWindow, _ name: String) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: directory.appending(path: name))
        }
    }
}
