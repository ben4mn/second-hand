import Foundation
import Security

/// A stable string for the running build, so the permission flow can tell "asked by this
/// build" from "asked by an earlier one". macOS keeps a privacy grant with the code
/// requirement of the build that asked; an ad-hoc signed build's requirement is its code
/// directory hash, so a new build is a different app to it.
public protocol BuildIdentity: Sendable {
    var current: String { get }
}

/// A fixed identity (renders and tests).
public struct FixedBuildIdentity: BuildIdentity {
    public let current: String
    public init(_ current: String) { self.current = current }
}

/// The running build: its code directory hash (`kSecCodeInfoUnique`, hex), else the
/// bundle version and the executable's modification date. Read once per process.
public struct RunningBuildIdentity: BuildIdentity {
    private static let cached: String = codeDirectoryHash() ?? fallback(bundle: .main)

    public init() {}

    public var current: String { Self.cached }

    /// The code directory hash of this process's own code, nil when it cannot be read.
    public static func codeDirectoryHash() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty
        else { return nil }
        return hex(unique)
    }

    static func fallback(bundle: Bundle) -> String {
        let info = bundle.infoDictionary ?? [:]
        let modified = bundle.executableURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        return fallback(version: info["CFBundleShortVersionString"] as? String, build: info["CFBundleVersion"] as? String,
                        modified: modified)
    }

    /// "0.3.0-7-1700000000": version, build number, executable modification time.
    public static func fallback(version: String?, build: String?, modified: Date?) -> String {
        "\(version ?? "unknown")-\(build ?? "unknown")-\(Int(modified?.timeIntervalSince1970 ?? 0))"
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
