import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// An installed app, as `AppOpener` finds it.
public struct InstalledApp: Hashable, Sendable {
    /// Why an app may not be started.
    public enum Refusal: String, Hashable, Sendable {
        /// Not running, and not in an Applications folder (a download, a disk image).
        case notInApplicationsFolder
        /// Not running, and downloaded but never opened (approved) by the person.
        case quarantined
    }

    /// The name people see (the display name, without ".app").
    public var name: String
    public var bundleID: String?
    public var url: URL
    public var isRunning: Bool
    /// Second Hand itself, or a helper inside its bundle.
    public var isOwn: Bool
    /// Nil: it may be opened.
    public var refusal: Refusal?
    /// The bundle ids of the app bundles it lies inside (it is a helper of those apps).
    public var enclosingBundleIDs: [String]

    public init(name: String, bundleID: String?, url: URL, isRunning: Bool, isOwn: Bool, refusal: Refusal? = nil,
                enclosingBundleIDs: [String] = []) {
        self.name = name
        self.bundleID = bundleID
        self.url = url
        self.isRunning = isRunning
        self.isOwn = isOwn
        self.refusal = refusal
        self.enclosingBundleIDs = enclosingBundleIDs
    }
}

/// Starts apps, or brings them to the front, through the workspace (`open-app`).
///
/// An app that runs may be brought to the front wherever it lives (the person started it).
/// One that does not run may be started only from an Applications folder
/// (`isInApplicationsFolder`), and not when it was downloaded and never opened by the person
/// (a quarantine attribute without the user-approved flag).
public struct AppOpener: Sendable {
    /// The Applications folders: apps below these may be started. The system's own apps,
    /// `/Applications`, `~/Applications`, the system's core services, and the system's app
    /// cryptex (Safari lives there; `/Applications/Safari.app` is a symbolic link into it), by
    /// both of its paths.
    public static func applicationRoots(home: String = NSHomeDirectory()) -> [String] {
        ["/System/Applications", "/Applications", home + "/Applications", "/System/Library/CoreServices",
         "/System/Cryptexes/App/System/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]
    }

    /// True if `path` (symbolic links resolved, `..` removed) lies inside an Applications folder.
    public static func isInApplicationsFolder(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return applicationRoots(home: home).contains { root in
            let r = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
            return resolved.hasPrefix(r + "/")
        }
    }

    /// True for a quarantine attribute value (`flags;time;agent;id`) without the user-approved
    /// flag (0x40): downloaded, never opened by the person.
    public static func isUnapprovedQuarantine(_ value: String) -> Bool {
        guard let flags = value.split(separator: ";").first.flatMap({ UInt32($0, radix: 16) }) else { return true }
        return flags & 0x40 == 0
    }

    /// One app found on disk, among the running apps or through LaunchServices.
    public struct Candidate: Hashable, Sendable {
        public var url: URL
        /// Its display name, display-name key and bundle name.
        public var names: [String]
        public var bundleID: String?
        public var isRunning: Bool
        /// The quarantine attribute's value, if it has one.
        public var quarantine: String?
        public var enclosingBundleIDs: [String]
        /// Search order (lower first).
        public var rank: Int

        public init(url: URL, names: [String], bundleID: String?, isRunning: Bool, quarantine: String? = nil,
                    enclosingBundleIDs: [String] = [], rank: Int = 0) {
            self.url = url
            self.names = names
            self.bundleID = bundleID
            self.isRunning = isRunning
            self.quarantine = quarantine
            self.enclosingBundleIDs = enclosingBundleIDs
            self.rank = rank
        }
    }

    public init() {}

    /// The candidates whose name or bundle id is `name` (ignoring case), each with whether it
    /// may be opened: those that may first (running ones, then by `rank`), then the refused.
    public static func choose(_ name: String, from candidates: [Candidate], ownPath: String?, ownID: String?,
                              home: String = NSHomeDirectory()) -> [InstalledApp] {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !q.contains("/"), !q.contains(":") else { return [] }
        var seen = Set<String>()
        var out: [(app: InstalledApp, rank: Int)] = []
        for c in candidates {
            let path = c.url.standardizedFileURL.path
            guard !seen.contains(path),
                  c.names.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) || c.bundleID?.caseInsensitiveCompare(q) == .orderedSame
            else { continue }
            seen.insert(path)
            let refusal: InstalledApp.Refusal? = if c.isRunning { nil }
                else if !isInApplicationsFolder(path, home: home) { .notInApplicationsFolder }
                else if let qv = c.quarantine, isUnapprovedQuarantine(qv) { .quarantined }
                else { nil }
            let isOwn = ownPath.map { path == $0 || path.hasPrefix($0 + "/") } == true || (c.bundleID != nil && c.bundleID == ownID)
            let display = c.names.first ?? q
            out.append((InstalledApp(name: display, bundleID: c.bundleID, url: c.url, isRunning: c.isRunning, isOwn: isOwn, refusal: refusal,
                                     enclosingBundleIDs: c.enclosingBundleIDs), c.rank))
        }
        return out.sorted { a, b in
            if (a.app.refusal == nil) != (b.app.refusal == nil) { return a.app.refusal == nil }
            if a.app.isRunning != b.app.isRunning { return a.app.isRunning }
            return a.rank < b.rank
        }.map(\.app)
    }

    /// The apps whose display name or bundle name is `name` (ignoring case), or whose bundle
    /// id is `name`, best first (`choose`). Searched: the Applications folders and their
    /// subfolders, the running apps, and LaunchServices' apps with that bundle id. No near
    /// matches, no paths, no URLs.
    public func apps(named name: String) -> [InstalledApp] {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !q.contains("/"), !q.contains(":") else { return [] }
        let running = NSWorkspace.shared.runningApplications
        let runningPaths = Set(running.compactMap { $0.bundleURL?.standardizedFileURL.path })
        var candidates: [Candidate] = []
        func add(_ url: URL, rank: Int) {
            let path = url.standardizedFileURL.path
            guard let bundle = Bundle(url: url) else { return }
            let display = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
            let names = [display, bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                         bundle.object(forInfoDictionaryKey: "CFBundleName") as? String].compactMap { $0 }
            candidates.append(Candidate(url: url, names: names, bundleID: bundle.bundleIdentifier, isRunning: runningPaths.contains(path),
                                        quarantine: Self.quarantine(path), enclosingBundleIDs: Self.enclosingBundleIDs(path), rank: rank))
        }
        let fm = FileManager.default
        for (i, root) in Self.applicationRoots().enumerated() {
            for e in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                let url = URL(fileURLWithPath: root).appendingPathComponent(e)
                if e.hasSuffix(".app") { add(url, rank: i * 2); continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
                for sub in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] where sub.hasSuffix(".app") {
                    add(url.appendingPathComponent(sub), rank: i * 2 + 1) // one level of subfolders (Utilities and the like)
                }
            }
        }
        for app in running { if let url = app.bundleURL { add(url, rank: 100) } }
        for url in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: q) { add(url, rank: 101) }
        return Self.choose(q, from: candidates, ownPath: Bundle.main.bundleURL.standardizedFileURL.path, ownID: Bundle.main.bundleIdentifier)
    }

    /// The quarantine attribute's value, if the bundle has one.
    static func quarantine(_ path: String) -> String? {
        let name = "com.apple.quarantine"
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard getxattr(path, name, &buffer, size, 0, 0) == size else { return "" }
        return String(decoding: buffer, as: UTF8.self)
    }

    /// The bundle ids of the `.app` bundles that `path` lies inside.
    static func enclosingBundleIDs(_ path: String) -> [String] {
        var ids: [String] = []
        var url = URL(fileURLWithPath: path).deletingLastPathComponent()
        while url.path != "/" && !url.path.isEmpty {
            if url.pathExtension == "app", let id = Bundle(url: url)?.bundleIdentifier { ids.append(id) }
            url = url.deletingLastPathComponent()
        }
        return ids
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

    /// True while the app is the frontmost one and has a window on screen. Read live: the
    /// frontmost app from Accessibility (`frontmostPID`), the windows from the window list.
    public func isInFront(_ app: InstalledApp) -> Bool {
        guard let pid = Self.frontmostPID(), let front = NSRunningApplication(processIdentifier: pid),
              Self.isSame(app, url: front.bundleURL, bundleID: front.bundleIdentifier) else { return false }
        return Self.windowOwners().contains(pid)
    }

    /// Brings a running copy of the app to the front through Accessibility (its frontmost
    /// attribute; Second Hand holds that permission), for when the workspace's request was not
    /// honoured. False if no copy runs or Accessibility refused.
    public func activate(_ app: InstalledApp) -> Bool {
        for pid in Self.runningPIDs(of: app) {
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.5)
            if AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success { return true }
        }
        return false
    }

    /// True if a running app with this bundle location or bundle id is `app`. Fixed facts only.
    public static func isSame(_ app: InstalledApp, url: URL?, bundleID: String?) -> Bool {
        if let url, url.standardizedFileURL.path == app.url.standardizedFileURL.path { return true }
        return app.bundleID != nil && bundleID == app.bundleID
    }

    /// The frontmost app's pid, read live: the Accessibility focused application (where
    /// keyboard input goes: the same source as the focus rules). Only if that cannot be read,
    /// the workspace's frontmost app, which refreshes only when the main run loop turns.
    public static func frontmostPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success, let value,
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            var pid: pid_t = 0
            if AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 { return pid } // swiftlint:disable:this force_cast
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// The owners of on-screen, normal-layer windows (the live window list).
    static func windowOwners() -> Set<pid_t> {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(windows.compactMap { ($0[kCGWindowLayer as String] as? Int) == 0 ? $0[kCGWindowOwnerPID as String] as? Int32 : nil })
    }

    /// The pids of running copies of `app`: by bundle id from LaunchServices, and the owners of
    /// windows in the live window list (a copy started after this process).
    static func runningPIDs(of app: InstalledApp) -> [pid_t] {
        var pids: [pid_t] = []
        for running in app.bundleID.map(NSRunningApplication.runningApplications(withBundleIdentifier:)) ?? []
        where isSame(app, url: running.bundleURL, bundleID: running.bundleIdentifier) {
            pids.append(running.processIdentifier)
        }
        let all = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { $0[kCGWindowOwnerPID as String] as? Int32 }
        for pid in Set(all) where !pids.contains(pid) {
            if let running = NSRunningApplication(processIdentifier: pid), isSame(app, url: running.bundleURL, bundleID: running.bundleIdentifier) {
                pids.append(pid)
            }
        }
        return pids
    }
}
