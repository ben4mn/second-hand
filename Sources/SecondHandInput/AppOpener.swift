import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization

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

    /// What the lookups of this opener keep between calls (`InstalledAppCache`). Nil: every
    /// lookup reads every bundle again.
    public let cache: InstalledAppCache?

    /// `cache`: a new one by default, so one opener (the live app's, one per session) reads the
    /// Applications folders once a minute at most.
    public init(cache: InstalledAppCache? = InstalledAppCache()) {
        self.cache = cache
    }

    /// The candidates whose name or bundle id is `name` (ignoring case), each with whether it
    /// may be opened: those that may first (running ones, then by `rank`), then the refused.
    public static func choose(_ name: String, from candidates: [Candidate], ownPath: String?, ownID: String?,
                              home: String = NSHomeDirectory()) -> [InstalledApp] {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !q.contains("/"), !q.contains(":") else { return [] }
        var seen = Set<String>()
        var out: [(app: InstalledApp, rank: Int)] = []
        for c in candidates {
            // The name first: it is the cheap test, and most candidates fail it.
            guard c.names.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) || c.bundleID?.caseInsensitiveCompare(q) == .orderedSame
            else { continue }
            let path = c.url.standardizedFileURL.path
            guard !seen.contains(path) else { continue }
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
    /// matches, no paths, no URLs. What each bundle says comes from `cache` when it has it;
    /// whether an app runs is read now, on every lookup.
    public func apps(named name: String) -> [InstalledApp] {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !q.contains("/"), !q.contains(":") else { return [] }
        let running = NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.standardizedFileURL }
        let runningPaths = Set(running.map(\.path))
        func live(_ c: Candidate) -> Candidate {
            var c = c
            c.isRunning = runningPaths.contains(c.url.standardizedFileURL.path)
            return c
        }
        var candidates = folderApps().map(live)
        for url in running {
            if let c = bundleApp(url, rank: 100) { candidates.append(live(c)) }
        }
        for url in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: q) {
            if let c = bundleApp(url, rank: 101) { candidates.append(live(c)) }
        }
        return Self.choose(q, from: candidates, ownPath: Bundle.main.bundleURL.standardizedFileURL.path, ownID: Bundle.main.bundleIdentifier)
    }

    /// The names of the apps of the Applications folders (`names(of:)`), from `cache` when it has
    /// a copy: for the rule that a pause after "open Safari" does not end the request while
    /// "Safari Technology Preview" is installed. Running apps elsewhere are not in it.
    public func installedAppNames() -> [String] {
        Self.names(of: folderApps())
    }

    /// Each app's names (display name, display-name key, bundle name), once per app ignoring
    /// case: two apps with one name are two entries, so a count says how many apps have it.
    public static func names(of apps: [Candidate]) -> [String] {
        var out: [String] = []
        for app in apps {
            var seen = Set<String>()
            for n in app.names where !n.isEmpty && seen.insert(n.lowercased()).inserted { out.append(n) }
        }
        return out
    }

    /// The apps of the Applications folders (`readFolders`), from `cache` when it has a copy.
    func folderApps() -> [Candidate] {
        cache?.folders(read: Self.readFolders) ?? Self.readFolders()
    }

    /// One bundle outside the folders' list (a running app, LaunchServices' copy), from `cache`
    /// when it has read that path.
    func bundleApp(_ url: URL, rank: Int) -> Candidate? {
        guard let cache else { return Self.read(url, rank: rank) }
        guard var c = cache.bundle(at: url.standardizedFileURL.path, read: { Self.read(url, rank: rank) }) else { return nil }
        c.rank = rank
        return c
    }

    /// Every app in the Applications folders and one level of their subfolders (Utilities and
    /// the like), each marked not running (`apps(named:)` reads that live).
    static func readFolders() -> [Candidate] {
        let fm = FileManager.default
        var out: [Candidate] = []
        for (i, root) in applicationRoots().enumerated() {
            for e in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                let url = URL(fileURLWithPath: root).appendingPathComponent(e)
                if e.hasSuffix(".app") {
                    if let c = read(url, rank: i * 2) { out.append(c) }
                    continue
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
                for sub in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] where sub.hasSuffix(".app") {
                    if let c = read(url.appendingPathComponent(sub), rank: i * 2 + 1) { out.append(c) }
                }
            }
        }
        return out
    }

    /// What the bundle at `url` says (its names, bundle id, quarantine attribute and the
    /// bundles it lies inside), marked not running. Nil when it is not a bundle.
    static func read(_ url: URL, rank: Int) -> Candidate? {
        let path = url.standardizedFileURL.path
        guard let bundle = Bundle(url: url) else { return nil }
        let display = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
        let names = [display, bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                     bundle.object(forInfoDictionaryKey: "CFBundleName") as? String].compactMap { $0 }
        return Candidate(url: url, names: names, bundleID: bundle.bundleIdentifier, isRunning: false, quarantine: quarantine(path),
                         enclosingBundleIDs: enclosingBundleIDs(path), rank: rank)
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
    public static func frontmostPID() -> pid_t? { FrontAppReader.live.pid() }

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

/// What `AppOpener`'s lookups keep for the life of one opener (in the live app, one session):
/// the apps of the Applications folders, and what each other bundle a lookup read says (a
/// running app, LaunchServices' copy). Reading the folders reads every bundle's Info.plist and
/// quarantine attribute, about 50 ms on a Mac with a few hundred apps; with the copy a lookup
/// takes 2 to 3 ms (docs/hands.md, "Opening apps"). The copy is read again once it is older
/// than `maxAgeSeconds`, so an app installed or removed meanwhile is found or dropped then (a
/// running one at once: the running apps are read on every lookup, and so is whether each app
/// runs).
public final class InstalledAppCache: Sendable {
    /// How long a copy is used.
    public static let maxAgeSeconds: Double = 60

    private struct State {
        var readAt: Double?
        var folders: [AppOpener.Candidate] = []
        var bundles: [String: AppOpener.Candidate?] = [:]
    }

    public let maxAgeSeconds: Double
    private let now: @Sendable () -> Double
    private let state = Mutex(State())
    /// Told the folders' apps each time they are read afresh (not when a copy is used).
    private let onRefresh: (@Sendable ([AppOpener.Candidate]) -> Void)?

    /// `now`: seconds on a clock that only goes forward (by default the time since boot).
    /// `onRefresh`: told the folders' apps after each fresh read, outside the lock.
    public init(maxAgeSeconds: Double = InstalledAppCache.maxAgeSeconds,
                now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
                onRefresh: (@Sendable ([AppOpener.Candidate]) -> Void)? = nil) {
        self.maxAgeSeconds = maxAgeSeconds
        self.now = now
        self.onRefresh = onRefresh
    }

    /// The folders' apps: the copy while it is younger than `maxAgeSeconds`, else `read()`'s
    /// (which starts a new copy: the other bundles are read again too).
    public func folders(read: () -> [AppOpener.Candidate]) -> [AppOpener.Candidate] {
        let t = now()
        if let kept = state.withLock({ s -> [AppOpener.Candidate]? in fresh(s, at: t) ? s.folders : nil }) { return kept }
        let found = read() // outside the lock: a lookup meanwhile reads too, and the last copy stays
        state.withLock { s in
            s = State(readAt: t, folders: found)
        }
        onRefresh?(found)
        return found
    }

    /// What the bundle at `path` says: the copy's, or `read()`'s, kept until the copy is renewed.
    public func bundle(at path: String, read: () -> AppOpener.Candidate?) -> AppOpener.Candidate? {
        let t = now()
        if let kept = state.withLock({ s -> AppOpener.Candidate?? in fresh(s, at: t) ? s.bundles[path] : nil }) { return kept }
        let found = read()
        state.withLock { s in
            if fresh(s, at: t) { s.bundles[path] = found }
        }
        return found
    }

    private func fresh(_ s: State, at t: Double) -> Bool {
        guard let readAt = s.readAt else { return false }
        return t - readAt < maxAgeSeconds
    }
}
