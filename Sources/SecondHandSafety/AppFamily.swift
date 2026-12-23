import Foundation

/// Matches an app's bundle id against a listed id as a family: the listed app's other
/// builds and the web apps a browser makes count as the listed app.
public enum AppFamily {
    /// Build suffixes written straight after a listed id (`com.hnc.DiscordPTB`,
    /// `org.mozilla.firefoxdeveloperedition`, `com.apple.SafariTechnologyPreview`), compared
    /// without case.
    public static let buildSuffixes = ["ptb", "canary", "beta", "dev", "nightly", "developeredition", "technologypreview", "preview"]

    /// True if `bundleID` is the listed app `listed` or one of its family: the same id; an id
    /// that starts with it and a dot (`com.google.Chrome.canary`, a browser's web app
    /// `com.google.Chrome.app.<id>`); or the id with a build suffix (`buildSuffixes`). Case
    /// is ignored.
    public static func covers(_ listed: String, _ bundleID: String) -> Bool {
        let l = listed.lowercased(), b = bundleID.lowercased()
        if b == l { return true }
        guard b.hasPrefix(l) else { return false }
        let rest = b.dropFirst(l.count)
        if rest.hasPrefix(".") { return true }
        return buildSuffixes.contains(String(rest))
    }

    /// The value for the listed app whose family `bundleID` belongs to (the longest listed
    /// id wins, so a more exact entry beats a shorter one).
    public static func lookup<V>(_ bundleID: String, in table: [String: V]) -> V? {
        table.keys.filter { covers($0, bundleID) }.max { $0.count < $1.count }.flatMap { table[$0] }
    }
}

/// Characters in typed text that the agent treats as Return.
public enum TypedText {
    /// Line terminators (`\n`, `\r`, `\r\n`, U+000B, U+000C, U+0085, U+2028, U+2029) and
    /// U+0003, which keypad Enter produces.
    public static func isReturn(_ c: Character) -> Bool {
        c.unicodeScalars.contains { returnScalars.contains($0.value) }
    }

    static let returnScalars: Set<UInt32> = [0x0A, 0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029, 0x03]

    /// Control characters that are neither Return nor Tab (below U+0020, and U+007F): never typed.
    public static func isForbiddenControl(_ c: Character) -> Bool {
        guard !isReturn(c), c != "\t" else { return false }
        return c.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}
