import Foundation
import Synchronization
import Testing
@testable import SecondHandInput

// The installed apps a session's lookups keep (`InstalledAppCache`): `open-app` and a quick
// request's check each look an app up, and reading every bundle takes about 50 ms.

/// A clock the test moves by hand, in seconds.
private final class Seconds: Sendable {
    private let value = Mutex(1000.0)
    var now: Double { value.withLock { $0 } }
    func advance(_ s: Double) { value.withLock { $0 += s } }
}

/// Counts the reads a cache asks for.
private final class Reads: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var seen: Int { count.withLock { $0 } }
}

private func app(_ path: String, _ name: String) -> AppOpener.Candidate {
    AppOpener.Candidate(url: URL(fileURLWithPath: path), names: [name], bundleID: "com.example.\(name.lowercased())", isRunning: false)
}

@Suite struct InstalledAppCacheTests {
    @Test func theFoldersAreReadOnceAMinuteAtMost() {
        let clock = Seconds()
        let cache = InstalledAppCache(now: { clock.now })
        let reads = Reads()
        var installed = [app("/Applications/Notes.app", "Notes")]
        let read = { reads.add(); return installed }
        let first: [[String]] = cache.folders(read: read).map(\.names)
        let second: [[String]] = cache.folders(read: read).map(\.names)
        #expect(first == [["Notes"]])
        #expect(second == [["Notes"]])
        #expect(reads.seen == 1, "the second lookup reads the first one's copy")
        installed.append(app("/Applications/Maps.app", "Maps"))
        clock.advance(59)
        let beforeTheMinute: Int = cache.folders(read: read).count
        #expect(beforeTheMinute == 1, "an app installed meanwhile is not seen before the minute is up")
        #expect(reads.seen == 1)
        clock.advance(1)
        let afterTheMinute: Int = cache.folders(read: read).count
        #expect(afterTheMinute == 2, "after it, the folders are read again")
        #expect(reads.seen == 2)
    }

    @Test func anotherBundleIsReadOnceUntilTheCopyIsRenewed() {
        let clock = Seconds()
        let cache = InstalledAppCache(now: { clock.now })
        let reads = Reads()
        let path = "/Users/person/Downloads/Tool.app"
        let read = { () -> AppOpener.Candidate? in reads.add(); return app(path, "Tool") }
        _ = cache.folders(read: { [] })
        let first: [String]? = cache.bundle(at: path, read: read)?.names
        let second: [String]? = cache.bundle(at: path, read: read)?.names
        #expect(first == ["Tool"])
        #expect(second == ["Tool"])
        #expect(reads.seen == 1)
        // Not a bundle: that is kept too.
        let gone = Reads()
        let notABundle = { () -> AppOpener.Candidate? in gone.add(); return nil }
        let once: AppOpener.Candidate? = cache.bundle(at: "/nowhere.app", read: notABundle)
        let twice: AppOpener.Candidate? = cache.bundle(at: "/nowhere.app", read: notABundle)
        #expect(once == nil)
        #expect(twice == nil)
        #expect(gone.seen == 1)
        clock.advance(InstalledAppCache.maxAgeSeconds)
        _ = cache.folders(read: { [] })
        _ = cache.bundle(at: path, read: read)
        #expect(reads.seen == 2, "a new copy reads every bundle again")
    }

    @Test func anOpenerWithoutACacheKeepsNothing() {
        #expect(AppOpener(cache: nil).cache == nil)
        #expect(AppOpener().cache != nil, "the live app's opener keeps a copy")
        #expect(InstalledAppCache.maxAgeSeconds == 60)
    }
}

// MARK: - Installed names

/// The names each fresh read gave the cache's listener.
private final class Heard: Sendable {
    private let lists = Mutex<[[String]]>([])
    func add(_ names: [String]) { lists.withLock { $0.append(names) } }
    var all: [[String]] { lists.withLock { $0 } }
}

@Suite struct InstalledAppNamesTests {
    @Test func eachAppGivesItsNamesOnceIgnoringCase() {
        let apps = [
            AppOpener.Candidate(url: URL(fileURLWithPath: "/Applications/Safari.app"), names: ["Safari", "safari", "Safari"], bundleID: "com.apple.Safari",
                                isRunning: false),
            AppOpener.Candidate(url: URL(fileURLWithPath: "/Applications/Safari Technology Preview.app"),
                                names: ["Safari Technology Preview", "STP"], bundleID: "com.apple.SafariTechnologyPreview", isRunning: false),
            AppOpener.Candidate(url: URL(fileURLWithPath: "/Applications/Old/Safari.app"), names: ["Safari"], bundleID: "com.apple.Safari",
                                isRunning: false),
        ]
        #expect(AppOpener.names(of: apps) == ["Safari", "Safari Technology Preview", "STP", "Safari"],
                "one entry per app and name: two apps named Safari are two entries")
    }

    @Test func aFreshReadTellsTheListenerAndACopyDoesNot() {
        let clock = Seconds()
        let heard = Heard()
        let cache = InstalledAppCache(now: { clock.now }, onRefresh: { heard.add(AppOpener.names(of: $0)) })
        let read = { [app("/Applications/Notes.app", "Notes")] }
        _ = cache.folders(read: read)
        _ = cache.folders(read: read)
        #expect(heard.all == [["Notes"]], "once per read of the folders")
        clock.advance(61)
        _ = cache.folders(read: read)
        #expect(heard.all.count == 2, "and again when the copy is renewed")
    }
}
