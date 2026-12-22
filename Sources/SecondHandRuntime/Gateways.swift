import Darwin
import Foundation
import SecondHandProtocol
import SecondHandProviders
import Synchronization

// Gateways: a server address per setup, and keys that come from a command the user
// chose (gateways that issue keys for a few hours and a tool that prints a fresh one).
// See docs/model-setups.md, "Gateways with short-lived keys".

// MARK: - Server address

/// Where the OpenAI-compatible server address came from, highest first.
public enum ServerAddressSource: String, Hashable, Sendable {
    /// `secondhand run --base-url`.
    case flag
    /// `SH_OPENAI_COMPAT_BASE_URL` (the CLI).
    case environment
    /// The setup's own `baseURL` (a preset in the catalog or the user's override file).
    case setup
    /// The address the person saved for this setup in the app.
    case settings
    /// Nothing set: the local default (Ollama on this Mac).
    case localDefault
}

/// The server address the OpenAI-compatible models of a setup talk to.
public struct ServerAddress: Hashable, Sendable {
    public var url: URL
    public var source: ServerAddressSource

    public init(url: URL, source: ServerAddressSource) {
        self.url = url
        self.source = source
    }

    /// The host as the address names it: lowercased, with the port when the address names
    /// one. A key belongs to a `binding` (scheme, host and port), not to this.
    public var hostKey: String { Self.hostKey(url) ?? "" }

    /// `gateway.example.com`, `gateway.example.com:8443`, `[::1]:11434`.
    public static func hostKey(_ url: URL) -> String? {
        guard var h = url.host(percentEncoded: false)?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.contains(":") { h = "[\(h)]" }
        return url.port.map { "\(h):\($0)" } ?? h
    }

    /// An address the user or a setup gave: `http` or `https`, with a host, and no user
    /// name or password in it (a key goes in the key field or the key command, never in the
    /// address, which is stored and shown in the clear). The one parser of addresses: the
    /// app's field, the CLI flag and the environment variable all come through here.
    public static func parse(_ text: String, source: ServerAddressSource) -> Result<ServerAddress, ServerAddressError> {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              hostKey(url) != nil else {
            return .failure(ServerAddressError(source: source, text: t))
        }
        if url.user(percentEncoded: false) != nil || url.password(percentEncoded: false) != nil {
            // The text itself is not kept: it holds the secret.
            return .failure(ServerAddressError(source: source, text: "", reason: .credentials))
        }
        return .success(ServerAddress(url: url, source: source))
    }

    /// The address to use, highest first: the CLI flag, the environment variable, the
    /// address the person saved for this setup (the app), the setup's own catalog address,
    /// the local default. Empty values are skipped; a value that is there but not valid is
    /// an error, never a reason to fall through to another server.
    public static func resolve(flag: String? = nil, environment: String? = nil, settings: String? = nil,
                               setup: String? = nil) -> Result<ServerAddress, ServerAddressError> {
        let levels: [(String?, ServerAddressSource)] = [(flag, .flag), (environment, .environment), (settings, .settings), (setup, .setup)]
        for (value, source) in levels {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { continue }
            return parse(v, source: source)
        }
        return .success(ServerAddress(url: RuntimeCatalog.localBaseURL, source: .localDefault))
    }
}

extension Result where Success == ServerAddress, Failure == ServerAddressError {
    /// The text parsed as an address.
    public var isValid: Bool { if case .success = self { true } else { false } }
}

/// A server address that is not `http(s)://host...`, or that carries a user name or password.
public struct ServerAddressError: Error, Hashable, Sendable, CustomStringConvertible {
    public enum Reason: Hashable, Sendable {
        /// Not `http(s)://` with a host.
        case notAnAddress
        /// A user name or password in the address.
        case credentials
    }

    public var source: ServerAddressSource
    /// The text given (empty for `credentials`: it holds a secret).
    public var text: String
    public var reason: Reason

    public init(source: ServerAddressSource, text: String, reason: Reason = .notAnAddress) {
        self.source = source
        self.text = text
        self.reason = reason
    }

    /// What a valid address looks like.
    public static let validForm = "Use an address that starts with http:// or https:// and names a host, for example https://gateway.example.com/v1."

    public var message: String {
        let whose = switch source {
        case .flag: "--base-url"
        case .environment: "SH_OPENAI_COMPAT_BASE_URL"
        case .setup: "This setup's server address"
        case .settings: "The server address saved for this setup"
        case .localDefault: "The default server address"
        }
        switch reason {
        case .notAnAddress: return "\(whose) is not valid. \(Self.validForm)"
        case .credentials: return "\(whose) has a user name or password in it. \(Self.credentialsAdvice)"
        }
    }

    /// Under the address field when what it holds was not saved: says so, and what a
    /// valid address is.
    public var notSavedMessage: String {
        switch reason {
        case .notAnAddress: "Not saved: this is not a server address. \(Self.validForm)"
        case .credentials: "Not saved: the address has a user name or password in it. \(Self.credentialsAdvice)"
        }
    }

    /// Where a key goes instead of the address.
    public static let credentialsAdvice = "Leave them out: the key goes in the key field or the key command, never in the address."

    public var description: String { message }
}

// MARK: - Running the command

/// What a command did.
public struct CommandOutput: Hashable, Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    /// It ran past the time limit and was stopped.
    public var timedOut: Bool
    /// Stdout went past the size cap; the rest was dropped.
    public var stdoutTruncated: Bool

    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false, stdoutTruncated: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.stdoutTruncated = stdoutTruncated
    }
}

/// Runs a key command. The real one uses the user's login shell; tests use a fake.
public protocol CommandRunner: Sendable {
    /// Runs `command` with no input and waits for it, at most `timeout` seconds, keeping
    /// at most `outputLimit` bytes of stdout. Blocks the calling thread.
    func run(_ command: String, timeout: TimeInterval, outputLimit: Int) throws(CommandKeyError) -> CommandOutput
}

/// The user's login shell (`$SHELL`, else `/bin/zsh`) with `-l -c <command>`, stdin from
/// the null device, stdout and stderr captured with a cap.
///
/// The shell starts in its own process group, so at the time limit the whole group is
/// stopped (terminated, then killed): a command that ignores SIGTERM or leaves a child
/// running does not outlive the limit. A login profile may print to stdout before the
/// command runs, so the shell first prints a marker line that is new for each run, and
/// only what follows it counts as the command's output. A child that keeps the pipes
/// open after the shell exits holds nothing up: reading stops half a second later and
/// both pipes are closed.
public struct ShellCommandRunner: CommandRunner {
    public var shell: String
    /// `-l`: a login shell reads the user's profile, so a tool on their PATH is found.
    public var login: Bool
    /// The command's environment; nil: this process's (tests give their own).
    public var environment: [String: String]?

    public init(shell: String = ShellCommandRunner.userShell(), login: Bool = true, environment: [String: String]? = nil) {
        self.shell = shell
        self.login = login
        self.environment = environment
    }

    /// The person's `$SHELL` when it is an executable absolute path, as `loginShell` allows.
    public static func userShell(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let s = environment["SHELL"]?.trimmingCharacters(in: .whitespaces) ?? ""
        return s.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: s) ? loginShell(forPath: s) : "/bin/zsh"
    }

    /// Shells that read `-l -c <command>` and the marker line as sh does: the sh family
    /// and fish. Any other (tcsh, csh, unknown) runs as `/bin/zsh -l -c` instead.
    static let shCompatible: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "mksh", "oksh", "yash", "fish"]

    public static func loginShell(forPath path: String) -> String {
        shCompatible.contains((path as NSString).lastPathComponent) ? path : "/bin/zsh"
    }

    /// How long reading goes on after the shell exited, for output still in the pipes.
    static let drainAfterExit: TimeInterval = 0.5

    public func run(_ command: String, timeout: TimeInterval, outputLimit: Int) throws(CommandKeyError) -> CommandOutput {
        let marker = "SECONDHAND-KEY-\(UUID().uuidString)"
        // The marker comes first inside the same shell, after the profile has run, on a
        // line of its own even when the profile's output has no final newline.
        let script = "printf '\\n%s\\n' '\(marker)'\n\(command)"
        var outFDs: [Int32] = [-1, -1], errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else { throw .couldNotStart(shell: shell, reason: String(cString: strerror(errno))) }
        guard pipe(&errFDs) == 0 else {
            let reason = String(cString: strerror(errno))
            outFDs.forEach { close($0) }
            throw .couldNotStart(shell: shell, reason: reason)
        }
        let pid: pid_t
        do {
            pid = try Self.spawn(shell, arguments: (login ? ["-l"] : []) + ["-c", script], environment: environment,
                                 stdout: outFDs[1], stderr: errFDs[1])
        } catch {
            (outFDs + errFDs).forEach { close($0) }
            throw .couldNotStart(shell: shell, reason: error.reason)
        }
        close(outFDs[1])
        close(errFDs[1])
        defer {
            close(outFDs[0])
            close(errFDs[0])
        }
        var out = MarkerFilter(marker: marker, limit: outputLimit)
        let err = CappedBuffer(limit: 4096)
        let ended = Self.collect(pid: pid, out: outFDs[0], err: errFDs[0], timeout: timeout,
                                 onOut: { out.append($0) }, onErr: { err.append(Data($0)) })
        return CommandOutput(status: ended.timedOut ? -1 : ended.status, stdout: out.data, stderr: err.data,
                             timedOut: ended.timedOut, stdoutTruncated: out.overflowed)
    }

    private struct SpawnError: Error {
        let reason: String
    }

    /// `posix_spawn` with stdin from /dev/null, the given stdout and stderr, every other
    /// descriptor closed, default signal handling, and a process group of its own.
    private static func spawn(_ path: String, arguments: [String], environment: [String: String]?,
                              stdout: Int32, stderr: Int32) throws(SpawnError) -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?]? = environment.map { e in e.map { strdup("\($0.key)=\($0.value)") } + [nil] }
        defer { envp?.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = envp.map { e in posix_spawn(&pid, path, &actions, &attributes, argv, e) }
            ?? posix_spawn(&pid, path, &actions, &attributes, argv, environ)
        guard rc == 0 else { throw SpawnError(reason: String(cString: strerror(rc))) }
        return pid
    }

    private struct Ended {
        var status: Int32
        var timedOut: Bool
    }

    /// Reads both pipes until the shell has exited and they are drained (or
    /// `drainAfterExit` has passed), stopping the process group at the time limit.
    private static func collect(pid: pid_t, out: Int32, err: Int32, timeout: TimeInterval,
                                onOut: (ArraySlice<UInt8>) -> Void, onErr: (ArraySlice<UInt8>) -> Void) -> Ended {
        for fd in [out, err] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        let start = Date()
        var open: [Int32: Bool] = [out: true, err: true]
        var exitedAt: Date?
        var status: Int32 = 0
        var timedOut = false
        var killAt: Date?
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let now = Date()
            if exitedAt == nil {
                var raw: Int32 = 0
                if waitpid(pid, &raw, WNOHANG) == pid {
                    exitedAt = now
                    status = exitCode(raw)
                }
            }
            if let exited = exitedAt {
                if !open.values.contains(true) || now.timeIntervalSince(exited) > drainAfterExit { break }
            } else if !timedOut, now.timeIntervalSince(start) >= timeout {
                timedOut = true
                kill(-pid, SIGTERM)
                killAt = now.addingTimeInterval(1)
            } else if let k = killAt, now >= k {
                kill(-pid, SIGKILL)
                killAt = nil
            }
            var fds = open.filter(\.value).map { pollfd(fd: $0.key, events: Int16(POLLIN), revents: 0) }
            if fds.isEmpty {
                usleep(10_000)
                continue
            }
            guard poll(&fds, nfds_t(fds.count), 20) > 0 else { continue }
            for p in fds where p.revents != 0 {
                let n = buffer.withUnsafeMutableBytes { read(p.fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    (p.fd == out ? onOut : onErr)(buffer[0..<n])
                } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                    open[p.fd] = false
                }
            }
        }
        if timedOut {
            // Always, last: the shell may be gone already while a child that ignored
            // SIGTERM is still in its group.
            kill(-pid, SIGKILL)
            if exitedAt == nil {
                var raw: Int32 = 0
                _ = waitpid(pid, &raw, 0) // SIGKILL cannot be ignored: the shell is gone
            }
        }
        return Ended(status: status, timedOut: timedOut)
    }

    /// The shell's exit code, or 128 plus the signal that ended it.
    static func exitCode(_ raw: Int32) -> Int32 {
        let signal = raw & 0x7F
        return signal == 0 ? (raw >> 8) & 0xFF : 128 + signal
    }
}

/// The command's stdout: what follows the run's marker line. Anything before it (a
/// login profile's own output) is dropped; what follows is kept up to `limit` bytes.
struct MarkerFilter {
    private let line: [UInt8]
    private let limit: Int
    /// Before the marker, ending with the bytes that may still start it.
    private var pending: [UInt8] = [0x0A] // a line starts at the very beginning too
    private(set) var found = false
    private(set) var data = Data()
    private(set) var overflowed = false

    init(marker: String, limit: Int) {
        line = [0x0A] + Array(marker.utf8) + [0x0A]
        self.limit = limit
    }

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        guard !found else {
            keep(bytes)
            return
        }
        pending.append(contentsOf: bytes)
        if let r = pending.firstRange(of: line) {
            found = true
            let rest = pending[r.upperBound...]
            pending = []
            keep(rest)
        } else if pending.count > 64 * 1024 {
            pending = Array(pending.suffix(line.count - 1))
        }
    }

    private mutating func keep(_ bytes: ArraySlice<UInt8>) {
        let room = max(0, limit - data.count)
        if bytes.count > room { overflowed = true }
        if room > 0 { data.append(contentsOf: bytes.prefix(room)) }
    }
}

/// Bytes up to a limit; the rest is counted, not kept.
final class CappedBuffer: Sendable {
    private struct State {
        var data = Data()
        var overflowed = false
    }

    private let limit: Int
    private let state = Mutex(State())

    init(limit: Int) { self.limit = limit }

    func append(_ d: Data) {
        state.withLock { s in
            let room = max(0, limit - s.data.count)
            if d.count > room { s.overflowed = true }
            if room > 0 { s.data.append(d.prefix(room)) }
        }
    }

    var data: Data { state.withLock { $0.data } }
    var overflowed: Bool { state.withLock { $0.overflowed } }
}

// MARK: - The key

/// Why a key command gave no key. The message never holds what the command printed on
/// stdout (that may be the key); it may hold the first 200 characters of stderr, where
/// tools say things like "not signed in".
public enum CommandKeyError: Error, Hashable, Sendable, CustomStringConvertible {
    case couldNotStart(shell: String, reason: String)
    case timedOut(seconds: Int)
    /// The shell could not find the command (a GUI app has a short PATH).
    case notFound
    case failed(status: Int32, stderr: String)
    case empty
    /// A space, a line break, a control character or a character outside ASCII: not a key.
    case notAKey
    case tooLong

    public var message: String {
        switch self {
        case .couldNotStart(let shell, let reason): ReadinessBanner.sentence("Could not start \(shell) to run the key command: \(reason)")
        case .timedOut(let s): "The key command did not finish within \(s) s, so it was stopped."
        case .notFound: "The shell could not find the key command. Use the full path to the command."
        case .failed(_, let stderr):
            Self.failedLead + (stderr.isEmpty ? "" : " It said: \(ReadinessBanner.sentence(stderr))")
        case .empty: "The key command printed nothing."
        case .notAKey: "What the key command printed does not look like a key: it has a space, a line break or a character a key cannot have."
        case .tooLong: "What the key command printed is too long to be a key."
        }
    }

    public var description: String { message }

    /// The first words of `failed`'s message: the command ran and failed.
    public static let failedLead = "The command failed."
    /// What to try after that, on its own line under the result of Test command.
    public static let failedNextStep = "Try the command in Terminal to see what it prints, then change it here and press Test command."

    /// The next step for a Test command result's `message`, nil when the message says it.
    public static func nextStep(for message: String) -> String? {
        message.hasPrefix(failedLead) ? failedNextStep : nil
    }

    /// The message and the technical detail (the exit status), for Copy details.
    public var details: String {
        if case .failed(let status, _) = self { return "\(message)\nExit status \(status)." }
        return message
    }
}

/// Hides what looks like a secret in a tool's error output before it is shown or copied.
/// A tool may print its token on stderr. %XX sequences are decoded first. Hidden, each as
/// "[hidden]": any exact copy of what the command printed on stdout (always); the
/// userinfo part of a URL; the value after `Bearer` or `Basic`; the value after `token=`,
/// `key=`, `secret=`, `password=` (or `:`) and the password in `user:password`, when that
/// value has 8 or more characters and mixes lower case, upper case and digits (so
/// "token: expired" and "fatal:unauthorized_client" stay readable); and any run of 12 or
/// more characters from the base64, base64url and path alphabets that does not read as
/// words: a segment with `+` or `=`, 16 or more characters of 0-9 and a-f, a hex string of
/// 32 or more, three digits and three letters or more mixed (or 12 characters or more with
/// a digit), 12 digits or more, or letters in no word's case pattern (a JWT,
/// `sk-1234567890abcdef`, `AbCdEfGhIjKl`). Words, names, paths, timestamps,
/// `ExpiredTokenException` and `my-gateway-cli-token-helper` stay readable.
public enum SecretRedaction {
    public static let placeholder = "[hidden]"

    private static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let percent = regex("%([0-9A-Fa-f]{2})")
    private static let userinfo = regex("([A-Za-z][A-Za-z0-9+.-]*://)([^\\s/@]+)@")
    private static let keyValue = regex("(?i)\\b([A-Za-z0-9_-]*(?:token|key|secret|password|passwd|pwd))(\\s*[=:]\\s*)([\"']?)([^\\s\"'&;,)\\]]+)")
    private static let scheme = regex("(?i)\\b(Bearer|Basic)(\\s+)([^\\s,;'\"]+)")
    private static let userPassword = regex("\\b([A-Za-z0-9._-]{1,64}):([^\\s@/:,;'\"()\\[\\]]{6,})")
    private static let run = regex("[A-Za-z0-9+/=_.~-]{12,}")
    private static let wordShapes = [regex("^[a-z]+$"), regex("^[A-Z]{1,8}$"), regex("^[A-Z]*[a-z]{2,}([A-Z][a-z]{2,})*$")]

    public static func hide(_ text: String, printed: String? = nil) -> String {
        var out = decodePercent(text)
        if let printed {
            let whole = printed.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = whole.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.count >= 6 }
            for copy in ([whole] + parts).filter({ $0.count >= 4 }).sorted(by: { $0.count > $1.count }) {
                out = out.replacingOccurrences(of: copy, with: placeholder)
            }
        }
        out = replace(userinfo, in: out, with: "$1\(placeholder)@")
        out = replace(keyValue, in: out, group: 4, when: mixesClasses)
        out = replace(scheme, in: out, with: "$1$2\(placeholder)")
        out = replace(userPassword, in: out, group: 2, when: mixesClasses)
        return hideRandomRuns(out)
    }

    /// A value after a label is hidden only when it could be a secret: 8 or more
    /// characters mixing at least two of lower case, upper case and digits.
    static func mixesClasses(_ v: String) -> Bool {
        guard v.count >= 8 else { return false }
        let classes = [v.contains(where: \.isLowercase), v.contains(where: \.isUppercase), v.contains(where: \.isNumber)]
        return classes.filter { $0 }.count >= 2
    }

    /// Replaces capture `group` of each match with the placeholder when `when` says so.
    private static func replace(_ r: NSRegularExpression, in s: String, group: Int, when: (String) -> Bool) -> String {
        var out = s
        for m in r.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let range = Range(m.range(at: group), in: out) else { continue }
            if when(String(out[range])) { out.replaceSubrange(range, with: placeholder) }
        }
        return out
    }

    private static func replace(_ r: NSRegularExpression, in s: String, with template: String) -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    /// `%2F` reads as `/` before anything is matched (printable ASCII only).
    static func decodePercent(_ s: String) -> String {
        var out = s
        for m in percent.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: out), let hexRange = Range(m.range(at: 1), in: s),
                  let byte = UInt8(s[hexRange], radix: 16), (0x20...0x7E).contains(byte) else { continue }
            out.replaceSubrange(r, with: String(UnicodeScalar(byte)))
        }
        return out
    }

    private static func hideRandomRuns(_ s: String) -> String {
        var out = s
        for m in run.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: out) else { continue }
            if looksSecret(String(out[r])) { out.replaceSubrange(r, with: placeholder) }
        }
        return out
    }

    private static let padded = regex("[A-Za-z0-9+/_-]{8,}={1,2}$")

    /// One run: hidden when it ends in base64 padding, or when any of its segments (split
    /// at `/ . _ ~ - =`, so `token=expired` is two words) does not read as a word.
    static func looksSecret(_ run: String) -> Bool {
        if padded.firstMatch(in: run, range: NSRange(run.startIndex..., in: run)) != nil { return true }
        let segments = run.split(whereSeparator: { "/._~-=".contains($0) }).map(String.init)
        return segments.contains { seg in
            if seg.contains("+") { return true }
            if seg.count >= 16, seg.allSatisfy({ "0123456789abcdef".contains($0) }) { return true }
            if seg.count >= 32, seg.allSatisfy(\.isHexDigit) { return true }
            let digits = seg.filter(\.isNumber).count
            let letters = seg.filter(\.isLetter).count
            if digits > 0, letters > 0 { return (digits >= 3 && letters >= 3) || seg.count >= 12 }
            if letters == 0 { return digits >= 12 }
            guard seg.count >= 8 else { return false }
            let range = NSRange(seg.startIndex..., in: seg)
            return !wordShapes.contains { $0.firstMatch(in: seg, range: range) != nil }
        }
    }
}

public enum KeyCommandOutput {
    /// The first 200 characters of stderr shown in an error.
    public static let stderrShown = 200

    /// The key in `output`: stdout with the whitespace around it removed. Refused when
    /// the command failed, timed out, printed nothing, printed too much, or printed
    /// something that is not printable ASCII without spaces.
    public static func key(from output: CommandOutput, timeout: TimeInterval) -> Result<String, CommandKeyError> {
        if output.timedOut { return .failure(.timedOut(seconds: Int(timeout.rounded()))) }
        let stderr = String(decoding: output.stderr, as: UTF8.self)
        if output.status != 0 {
            if output.status == 127 || stderr.lowercased().contains("command not found") { return .failure(.notFound) }
            // Secrets hidden before the cut, so half a token is never shown either.
            let oneLine = stderr.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let printed = String(decoding: output.stdout, as: UTF8.self)
            return .failure(.failed(status: output.status, stderr: String(SecretRedaction.hide(oneLine, printed: printed).prefix(stderrShown))))
        }
        if output.stdoutTruncated { return .failure(.tooLong) }
        let key = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return .failure(.empty) }
        // A key goes in a request header: printable ASCII only (no space, no control character).
        if !key.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) { return .failure(.notAKey) }
        return .success(key)
    }
}

/// The key for the OpenAI-compatible provider, from a command the user chose for one
/// server. The key stays in memory only, for `cacheLifetime` (5 minutes), across tasks,
/// so a task start does not wait on the command each time. Reads that arrive while the
/// command runs wait for that run and share its result: the command runs once. Nothing
/// else is ever answered: other providers and other servers get nil.
///
/// Where the command comes from: `AppSettings.keyCommands`, set in the app's own UI,
/// never from a catalog file, a preset, a model, the screen or the environment. Bound to
/// one server (scheme, host and port): the app builds a resolver only for the command
/// saved for the server the setup's sessions talk to (`AppSettings.activeKeyCommand`),
/// and the resolver answers only that server's key reference, so a key a command printed
/// is only ever sent to the server the user set it for.
public final class CommandKeyResolver: APIKeyResolver, @unchecked Sendable {
    public static let cacheLifetime: TimeInterval = 300
    public static let timeout: TimeInterval = 10
    public static let outputLimit = 16 * 1024

    public let command: String
    /// The server the key is for.
    public let server: ServerBinding
    private let runner: any CommandRunner
    private let timeout: TimeInterval
    private let now: @Sendable () -> Date
    /// Guards `state`; waiters for a run in flight sleep on it.
    private let condition = NSCondition()
    private var state = State()

    private struct State {
        var cached: CachedKey?
        var running = false
        /// Counts finished runs, so a waiter knows its run is over.
        var runs = 0
        var lastResult: Result<String, CommandKeyError>?
    }

    private struct CachedKey {
        var key: String
        var at: Date
    }

    public init(command: String, server: ServerBinding, runner: any CommandRunner = ShellCommandRunner(),
                timeout: TimeInterval = CommandKeyResolver.timeout, now: @escaping @Sendable () -> Date = Date.init) {
        self.command = command
        self.server = server
        self.runner = runner
        self.timeout = timeout
        self.now = now
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        guard reference == server.keyReference else { return nil }
        return try key()
    }

    /// The cached key while it is fresh, else the command's. Blocks while the command
    /// runs: use `fetch()` from the main thread.
    public func key() throws(CommandKeyError) -> String {
        condition.lock()
        if let c = state.cached, now().timeIntervalSince(c.at) < Self.cacheLifetime {
            condition.unlock()
            return c.key
        }
        if state.running {
            let run = state.runs
            while state.running, state.runs == run { condition.wait() }
            let shared = state.lastResult
            condition.unlock()
            if let shared { return try shared.get() }
            return try key() // cleared meanwhile: run it now
        }
        state.running = true
        condition.unlock()
        let result = Result { () throws(CommandKeyError) -> String in
            let output = try runner.run(command, timeout: timeout, outputLimit: Self.outputLimit)
            return try KeyCommandOutput.key(from: output, timeout: timeout).get()
        }
        condition.lock()
        if case .success(let k) = result { state.cached = CachedKey(key: k, at: now()) }
        state.lastResult = result
        state.runs += 1
        state.running = false
        condition.broadcast()
        condition.unlock()
        return try result.get()
    }

    /// `key()` on a background queue, never the main thread. `fresh` runs the command
    /// even while a key is cached (the Test button).
    public func fetch(fresh: Bool = false) async throws(CommandKeyError) -> String {
        if fresh { clear() }
        let result: Result<String, CommandKeyError> = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: Result { () throws(CommandKeyError) -> String in try self.key() })
            }
        }
        return try result.get()
    }

    /// Forgets the cached key (the server refused it).
    public func clear() {
        condition.lock()
        state.cached = nil
        state.lastResult = nil
        condition.unlock()
    }

    /// A key is cached and fresh.
    public var hasFreshKey: Bool {
        condition.lock()
        defer { condition.unlock() }
        guard let c = state.cached else { return false }
        return now().timeIntervalSince(c.at) < Self.cacheLifetime
    }
}

/// The app's one key command resolver, kept across tasks for its cache. A different
/// command or server gets a new resolver, so the cached key is dropped with the old one.
public final class KeyCommandSlot: Sendable {
    private let current = Mutex<CommandKeyResolver?>(nil)
    private let make: @Sendable (_ command: String, _ server: ServerBinding) -> CommandKeyResolver

    public init(make: @escaping @Sendable (_ command: String, _ server: ServerBinding) -> CommandKeyResolver = {
        CommandKeyResolver(command: $0, server: $1)
    }) {
        self.make = make
    }

    /// The resolver for `command` on `server`, nil (and none kept) when there is none.
    public func resolver(command: String?, server: ServerBinding?) -> CommandKeyResolver? {
        current.withLock { r in
            guard let command, let server else {
                r = nil
                return nil
            }
            if let existing = r, existing.command == command, existing.server == server { return existing }
            let fresh = make(command, server)
            r = fresh
            return fresh
        }
    }

    /// Forgets the cached key of the resolver kept now, if any (a key was refused).
    public func clearCachedKey() {
        current.withLock { $0 }?.clear()
    }
}

/// Keys for a run in the app: the OpenAI-compatible key from the command when one is
/// active for the server asked about (it wins over a saved key), every other key from
/// `others`. The run's configuration asks for the OpenAI-compatible key under the
/// account of its own server (`ServerBoundKeys`), so a command for another server never
/// answers.
public struct AppKeyResolver: APIKeyResolver {
    public let command: CommandKeyResolver?
    public let others: any APIKeyResolver

    public init(command: CommandKeyResolver?, others: any APIKeyResolver) {
        self.command = command
        self.others = others
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        if let command, reference == command.server.keyReference { return try command.key() }
        return try others.apiKey(for: reference)
    }
}

/// A session environment that gets the key from the command (off the main thread)
/// before it builds anything, so a failed command fails the run with its own words.
/// `onFailure` hears the typed error first: the app shows it as a key command failure,
/// never through the provider wording (`RunResult.Source.keyCommand`).
public struct KeyCommandEnvironment: SessionEnvironment {
    public var inner: any SessionEnvironment
    public var command: CommandKeyResolver
    public var onFailure: @Sendable (CommandKeyError) -> Void

    public init(inner: any SessionEnvironment, command: CommandKeyResolver, onFailure: @escaping @Sendable (CommandKeyError) -> Void = { _ in }) {
        self.inner = inner
        self.command = command
        self.onFailure = onFailure
    }

    public func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        if setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }) {
            do { _ = try await command.fetch() } catch {
                onFailure(error)
                throw RuntimeError(error.message)
            }
        }
        return try await inner.makeComponents(for: setup)
    }
}

/// The failure of a run's key command, kept for the app to read when the run ends.
public final class KeyCommandFailureBox: Sendable {
    private let value = Mutex<CommandKeyError?>(nil)
    public init() {}
    public func record(_ e: CommandKeyError) { value.withLock { $0 = e } }
    public var failure: CommandKeyError? { value.withLock { $0 } }
}
