import AppKit
import CoreGraphics
import Foundation

/// An installed app, as `AppOpener` finds it.
public struct InstalledApp: Hashable, Sendable {
    /// The name people see (the display name, without ".app").
    public var name: String
    public var bundleID: String?
    public var url: URL
    public var isRunning: Bool
    /// Second Hand itself.
    public var isOwn: Bool

    public init(name: String, bundleID: String?, url: URL, isRunning: Bool, isOwn: Bool) {
        self.name = name
        self.bundleID = bundleID
        self.url = url
        self.isRunning = isRunning
        self.isOwn = isOwn
    }
}

/// Starts apps, or brings them to the front, through the workspace (`open-app`).
public struct AppOpener: Sendable {
    /// Where installed apps are looked for, in this order: the system's own apps, then the
    /// apps for everyone, then the person's own folder.
    public static let folders: [String] = [
        "/System/Applications", "/System/Applications/Utilities", "/Applications", "/Applications/Utilities",
        NSHomeDirectory() + "/Applications", "/System/Library/CoreServices",
    ]

    public init() {}

    /// The apps whose display name or bundle name is `name` (ignoring case), or whose bundle
    /// id is `name`, best first: running ones, then in the folders' order (then others
    /// LaunchServices knows by that bundle id). No near matches, no paths, no URLs.
    public func apps(named name: String) -> [InstalledApp] {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !q.contains("/"), !q.contains(":") else { return [] }
        var seen = Set<String>()
        var out: [(app: InstalledApp, rank: Int)] = []
        let running = NSWorkspace.shared.runningApplications
        let ownURL = Bundle.main.bundleURL.standardizedFileURL
        let ownID = Bundle.main.bundleIdentifier
        func consider(_ url: URL, rank: Int) {
            let path = url.standardizedFileURL.path
            guard !seen.contains(path), let bundle = Bundle(url: url) else { return }
            let display = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
            let names = [display, bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                         bundle.object(forInfoDictionaryKey: "CFBundleName") as? String].compactMap { $0 }
            let id = bundle.bundleIdentifier
            guard names.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) || id?.caseInsensitiveCompare(q) == .orderedSame else { return }
            seen.insert(path)
            let isRunning = running.contains { $0.bundleURL?.standardizedFileURL.path == path }
            let isOwn = url.standardizedFileURL == ownURL || (id != nil && id == ownID)
            out.append((InstalledApp(name: display, bundleID: id, url: url, isRunning: isRunning, isOwn: isOwn), rank))
        }
        for (i, folder) in Self.folders.enumerated() {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for e in entries where e.hasSuffix(".app") { consider(URL(fileURLWithPath: folder).appendingPathComponent(e), rank: i) }
        }
        for app in running { if let url = app.bundleURL { consider(url, rank: Self.folders.count) } }
        for url in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: q) { consider(url, rank: Self.folders.count + 1) }
        return out.sorted { a, b in
            if a.app.isRunning != b.app.isRunning { return a.app.isRunning }
            return a.rank < b.rank
        }.map(\.app)
    }

    /// Starts the app, or brings it to the front if it runs. False if the workspace refused.
    public func open(_ app: InstalledApp) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { cont in
            NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { running, error in
                cont.resume(returning: running != nil && error == nil)
            }
        }
    }

    /// True while the app is the frontmost one and has a window on screen.
    public func isInFront(_ app: InstalledApp) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleURL?.standardizedFileURL == app.url.standardizedFileURL || (app.bundleID != nil && front.bundleIdentifier == app.bundleID)
        else { return false }
        let pid = front.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    }
}
