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
    /// The setup's own `baseURL` (a preset in the user's override file).
    case setup
    /// The address in the app's Settings.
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

    /// The host a key command is bound to: lowercased, with the port when the address
    /// names one.
    public var hostKey: String { Self.hostKey(url) ?? "" }

    /// A server on this Mac (or a `.local` name) needs no key.
    public var needsKey: Bool { !OpenAICompatibleOptions.isLocal(url) }

    /// `gateway.example.com`, `gateway.example.com:8443`, `[::1]:11434`.
    public static func hostKey(_ url: URL) -> String? {
        guard var h = url.host(percentEncoded: false)?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.contains(":") { h = "[\(h)]" }
        return url.port.map { "\(h):\($0)" } ?? h
    }

    /// An address the user or a setup gave: `http` or `https`, with a host.
    public static func parse(_ text: String, source: ServerAddressSource) -> Result<ServerAddress, ServerAddressError> {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              hostKey(url) != nil else {
            return .failure(ServerAddressError(source: source, text: t))
        }
        return .success(ServerAddress(url: url, source: source))
    }

    /// The address to use, highest first: the CLI flag, the environment variable, the
    /// setup's own address, the address in Settings, the local default. Empty values are
    /// skipped; a value that is there but not valid is an error, never a reason to fall
    /// through to another server.
    public static func resolve(flag: String? = nil, environment: String? = nil, setup: String? = nil,
                               settings: String? = nil) -> Result<ServerAddress, ServerAddressError> {
        let levels: [(String?, ServerAddressSource)] = [(flag, .flag), (environment, .environment), (setup, .setup), (settings, .settings)]
        for (value, source) in levels {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { continue }
            return parse(v, source: source)
        }
        return .success(ServerAddress(url: RuntimeCatalog.localBaseURL, source: .localDefault))
    }
}

/// A server address that is not `http(s)://host...`.
public struct ServerAddressError: Error, Hashable, Sendable, CustomStringConvertible {
    public var source: ServerAddressSource
    public var text: String

    public var message: String {
        let whose = switch source {
        case .flag: "--base-url"
        case .environment: "SH_OPENAI_COMPAT_BASE_URL"
        case .setup: "This setup's server address"
        case .settings: "The server address in Settings"
        case .localDefault: "The default server address"
        }
        return "\(whose) is not valid. Use an address that starts with http:// or https:// and names a host."
    }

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
/// the null device, stdout and stderr captured with a cap. Past the time limit the
/// process is terminated (then killed).
public struct ShellCommandRunner: CommandRunner {
    public var shell: String
    /// `-l`: a login shell reads the user's profile, so a tool on their PATH is found.
    public var login: Bool

    public init(shell: String = ShellCommandRunner.userShell(), login: Bool = true) {
        self.shell = shell
        self.login = login
    }

    public static func userShell(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let s = environment["SHELL"]?.trimmingCharacters(in: .whitespaces) ?? ""
        return s.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: s) ? s : "/bin/zsh"
    }

    public func run(_ command: String, timeout: TimeInterval, outputLimit: Int) throws(CommandKeyError) -> CommandOutput {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = (login ? ["-l"] : []) + ["-c", command]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let outBuffer = CappedBuffer(limit: outputLimit), errBuffer = CappedBuffer(limit: 4096)
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do {
            try p.run()
        } catch {
            throw .couldNotStart(shell: shell, reason: error.localizedDescription)
        }
        let readers = DispatchGroup()
        for (handle, buffer) in [(out.fileHandleForReading, outBuffer), (err.fileHandleForReading, errBuffer)] {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                while true {
                    let d = handle.availableData
                    if d.isEmpty { break }
                    buffer.append(d) // past the cap it keeps reading, so the command never blocks on a full pipe
                }
                readers.leave()
            }
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
        }
        // A child that keeps the pipes open does not hold the caller up.
        _ = readers.wait(timeout: .now() + 0.5)
        return CommandOutput(status: timedOut ? -1 : p.terminationStatus, stdout: outBuffer.data, stderr: errBuffer.data,
                             timedOut: timedOut, stdoutTruncated: outBuffer.overflowed)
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
    /// A space or a line break inside: not a key.
    case notAKey
    case tooLong

    public var message: String {
        switch self {
        case .couldNotStart(let shell, let reason): ReadinessBanner.sentence("Could not start \(shell) to run the key command: \(reason)")
        case .timedOut(let s): "The key command did not finish within \(s) s, so it was stopped."
        case .notFound: "The shell could not find the key command. Use the full path to the command."
        case .failed(_, let stderr):
            "The command failed." + (stderr.isEmpty ? "" : " It said: \(ReadinessBanner.sentence(stderr))")
        case .empty: "The key command printed nothing."
        case .notAKey: "What the key command printed does not look like a key: it has a space or a line break inside."
        case .tooLong: "What the key command printed is too long to be a key."
        }
    }

    public var description: String { message }

    /// The message and the technical detail (the exit status), for Copy details.
    public var details: String {
        if case .failed(let status, _) = self { return "\(message)\nExit status \(status)." }
        return message
    }
}

/// Hides what looks like a secret in a tool's error output before it is shown or copied:
/// a dotted token (JWT-like), or a run of 20 or more characters from the base64,
/// base64url or hex alphabets, becomes "[hidden]". A tool may print its token on stderr.
public enum SecretRedaction {
    public static let placeholder = "[hidden]"
    private static let patterns: [NSRegularExpression] = [
        "[A-Za-z0-9_-]{4,}\\.[A-Za-z0-9_-]{4,}\\.[A-Za-z0-9_-]{4,}", // header.payload.signature
        "[A-Za-z0-9+/_=-]{20,}",
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func hide(_ text: String) -> String {
        var out = text
        for p in patterns {
            out = p.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: placeholder)
        }
        return out
    }
}

public enum KeyCommandOutput {
    /// The first 200 characters of stderr shown in an error.
    public static let stderrShown = 200

    /// The key in `output`: stdout with the whitespace around it removed. Refused when
    /// the command failed, timed out, printed nothing, printed too much, or printed
    /// something with whitespace inside.
    public static func key(from output: CommandOutput, timeout: TimeInterval) -> Result<String, CommandKeyError> {
        if output.timedOut { return .failure(.timedOut(seconds: Int(timeout.rounded()))) }
        let stderr = String(decoding: output.stderr, as: UTF8.self)
        if output.status != 0 {
            if output.status == 127 || stderr.lowercased().contains("command not found") { return .failure(.notFound) }
            // Secrets hidden before the cut, so half a token is never shown either.
            let oneLine = stderr.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return .failure(.failed(status: output.status, stderr: String(SecretRedaction.hide(oneLine).prefix(stderrShown))))
        }
        if output.stdoutTruncated { return .failure(.tooLong) }
        let key = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return .failure(.empty) }
        if key.contains(where: { $0.isWhitespace || $0.isNewline }) { return .failure(.notAKey) }
        return .success(key)
    }
}

/// The key for the OpenAI-compatible provider, from a command the user chose for one
/// server host. The key stays in memory only, for `cacheLifetime` (5 minutes), across
/// tasks, so a task start does not wait on the command each time. Nothing else is ever
/// answered: other providers get nil.
///
/// Where the command comes from: `AppSettings.keyCommands`, set in the app's own UI,
/// never from a catalog file, a preset, a model, the screen or the environment. Bound to
/// one host: the app builds a resolver only for the command saved for the host the
/// setup's sessions talk to (`AppSettings.activeKeyCommand`), so a key a command printed
/// is only ever sent to the host the user set it for.
public final class CommandKeyResolver: APIKeyResolver, Sendable {
    public static let cacheLifetime: TimeInterval = 300
    public static let timeout: TimeInterval = 10
    public static let outputLimit = 16 * 1024

    public let command: String
    /// `ServerAddress.hostKey` of the server the key is for.
    public let host: String
    private let runner: any CommandRunner
    private let timeout: TimeInterval
    private let now: @Sendable () -> Date
    private let cached = Mutex<CachedKey?>(nil)

    private struct CachedKey {
        var key: String
        var at: Date
    }

    public init(command: String, host: String, runner: any CommandRunner = ShellCommandRunner(),
                timeout: TimeInterval = CommandKeyResolver.timeout, now: @escaping @Sendable () -> Date = Date.init) {
        self.command = command
        self.host = host
        self.runner = runner
        self.timeout = timeout
        self.now = now
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        guard reference.keychainAccount == ProviderKind.openAICompatible.keychainAccount else { return nil }
        return try key()
    }

    /// The cached key while it is fresh, else the command's. Blocks while the command
    /// runs: use `fetch()` from the main thread.
    public func key() throws(CommandKeyError) -> String {
        if let c = cached.withLock({ $0 }), now().timeIntervalSince(c.at) < Self.cacheLifetime { return c.key }
        let output = try runner.run(command, timeout: timeout, outputLimit: Self.outputLimit)
        let key = try KeyCommandOutput.key(from: output, timeout: timeout).get()
        let at = now()
        cached.withLock { $0 = CachedKey(key: key, at: at) }
        return key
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
    public func clear() { cached.withLock { $0 = nil } }

    /// A key is cached and fresh.
    public var hasFreshKey: Bool {
        guard let c = cached.withLock({ $0 }) else { return false }
        return now().timeIntervalSince(c.at) < Self.cacheLifetime
    }
}

/// The app's one key command resolver, kept across tasks for its cache. A different
/// command or host gets a new resolver, so the cached key is dropped with the old one.
public final class KeyCommandSlot: Sendable {
    private let current = Mutex<CommandKeyResolver?>(nil)
    private let make: @Sendable (_ command: String, _ host: String) -> CommandKeyResolver

    public init(make: @escaping @Sendable (_ command: String, _ host: String) -> CommandKeyResolver = { CommandKeyResolver(command: $0, host: $1) }) {
        self.make = make
    }

    /// The resolver for `command` on `host`, nil (and none kept) when there is none.
    public func resolver(command: String?, host: String?) -> CommandKeyResolver? {
        current.withLock { r in
            guard let command, let host else {
                r = nil
                return nil
            }
            if let existing = r, existing.command == command, existing.host == host { return existing }
            let fresh = make(command, host)
            r = fresh
            return fresh
        }
    }
}

/// Keys for a run in the app: the OpenAI-compatible provider's from the command when one
/// is active (it wins over a saved key or the environment), every other key from
/// `others` (the environment, then the Keychain).
public struct AppKeyResolver: APIKeyResolver {
    public let command: CommandKeyResolver?
    public let others: any APIKeyResolver

    public init(command: CommandKeyResolver?, others: any APIKeyResolver) {
        self.command = command
        self.others = others
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        if let command, reference.keychainAccount == ProviderKind.openAICompatible.keychainAccount { return try command.key() }
        return try others.apiKey(for: reference)
    }
}

/// A session environment that gets the key from the command (off the main thread)
/// before it builds anything, so a failed command fails the run with its own words.
public struct KeyCommandEnvironment: SessionEnvironment {
    public var inner: any SessionEnvironment
    public var command: CommandKeyResolver

    public init(inner: any SessionEnvironment, command: CommandKeyResolver) {
        self.inner = inner
        self.command = command
    }

    public func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        if setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }) {
            do { _ = try await command.fetch() } catch { throw RuntimeError(error.message) }
        }
        return try await inner.makeComponents(for: setup)
    }
}
