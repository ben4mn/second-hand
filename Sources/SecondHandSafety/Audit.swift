import Foundation
import SecondHandCore
import SecondHandProtocol

/// One line of the audit trail: a command, what the policy said, and what happened.
public struct AuditRecord: Codable, Hashable, Sendable {
    public var time: Date
    public var session: String
    public var seq: Int
    public var frame: UInt64?
    /// The command in wire form, with credential-looking text replaced.
    public var command: String
    public var category: String
    /// `allow`, `confirm`, `block`, or nil when the policy was not asked. A command the user's
    /// request approved is `allow` with the reason "The request asked for this."
    public var verdict: String?
    public var reason: String?
    public var bundleID: String?
    public var targetTitle: String?
    public var targetRole: String?
    /// Receipt outcome (`ok`, `stale`, `blocked: ...`), nil if it never ran.
    public var outcome: String?
    public var durationMs: Double?

    public init(time: Date = Date(), session: String, seq: Int, frame: UInt64?, command: String, category: String,
                verdict: String? = nil, reason: String? = nil, bundleID: String? = nil, targetTitle: String? = nil,
                targetRole: String? = nil, outcome: String? = nil, durationMs: Double? = nil) {
        self.time = time
        self.session = session
        self.seq = seq
        self.frame = frame
        self.command = command
        self.category = category
        self.verdict = verdict
        self.reason = reason
        self.bundleID = bundleID
        self.targetTitle = targetTitle
        self.targetRole = targetRole
        self.outcome = outcome
        self.durationMs = durationMs
    }

    /// Builds a record from the loop's view of one command.
    public init(session: String, command: ParsedCommand, verdict: SafetyVerdict?, context: ActionContext?, receipt: Receipt?, time: Date = Date()) {
        var v: String?, r: String?
        switch verdict {
        case .allow: v = "allow"
        case .allowedByRequest: v = "allow"; r = SafetyVerdict.requestApprovedReason // never the request's text
        case .confirm(let reason): v = "confirm"; r = reason
        case .block(let reason): v = "block"; r = reason
        case nil: break
        }
        self.init(time: time, session: session, seq: command.seq, frame: command.frame?.rawValue,
                  command: Self.redactedLine(command.command), category: command.command.category.rawValue,
                  verdict: v, reason: r, bundleID: Self.owner(of: command.command, context), targetTitle: context?.targetAXTitle,
                  targetRole: context?.targetAXRole, outcome: receipt?.outcomeText,
                  durationMs: receipt.map { Double($0.finishedAt.nanoseconds &- $0.startedAt.nanoseconds) / 1_000_000 })
    }

    /// Who owns what the input reached: for a pointer command the app of the element at the
    /// point (or the topmost window holding it), for keys and typing the app of the focused
    /// element; when that is not known, the app in front.
    static func owner(of command: Command, _ context: ActionContext?) -> String? {
        guard let context else { return nil }
        switch command.category {
        case .pointer: return context.pointerTargetBundleIDs.first ?? context.frontmostBundleID
        case .keyboard: return context.keyboardTargetBundleID ?? context.frontmostBundleID
        default: return context.frontmostBundleID
        }
    }

    /// Wire-ish form of a command; typed text that looks like a credential is replaced.
    public static func redactedLine(_ c: Command) -> String {
        switch c {
        case .type(let t), .typeDelta(let t):
            return Command.type(CredentialDetector.looksLikeCredential(t) ? "[redacted]" : t).line
        default:
            return c.line
        }
    }
}

/// Receives audit records.
public protocol AuditSink: Sendable {
    func record(_ record: AuditRecord) async
}

/// Appends audit records as JSON lines to
/// `~/Library/Application Support/SecondHand/Audit/audit-YYYY-MM-DD.jsonl`.
public actor AuditLog: AuditSink {
    public let directory: URL
    private var handle: FileHandle?
    private var handleDay: String?
    private let encoder: JSONEncoder
    /// Write failures so far (the log never throws into the agent loop).
    public private(set) var failures = 0

    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "SecondHand/Audit")
    }

    public init(directory: URL = AuditLog.defaultDirectory) {
        self.directory = directory
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    public func record(_ record: AuditRecord) {
        do {
            var line = try encoder.encode(record)
            line.append(0x0A)
            try fileHandle(for: record.time).write(contentsOf: line)
        } catch {
            failures += 1
            Log.safety.error("audit write failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// The file records for `date` go to.
    public func fileURL(for date: Date) -> URL {
        directory.appending(path: "audit-\(Self.day(date)).jsonl")
    }

    private func fileHandle(for date: Date) throws -> FileHandle {
        let day = Self.day(date)
        if let h = handle, handleDay == day { return h }
        try? handle?.close()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: date)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        handle = h
        handleDay = day
        return h
    }

    public func close() {
        try? handle?.close()
        handle = nil
        handleDay = nil
    }

    static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
