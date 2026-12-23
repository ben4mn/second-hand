import Foundation
import SecondHandProtocol

/// A model provider failure in plain words: what happened and what to do. The view
/// shows `text`; the technical message stays for Copy.
///
/// A run's outcome carries the provider's message only (`SessionOutcome.failed`,
/// `PauseInfo.error`), so `init?(message:)` reads it: the HTTP status the providers put
/// first ("HTTP 401: ..."), the error types they name, and the loop's own time-out
/// lines. Where a typed `ModelError` exists (the readiness check), `init?(_:)` uses its
/// kind as well.
public enum ProviderProblem: String, Hashable, Sendable, CaseIterable {
    /// 401 or 403: the key was refused.
    case keyRefused
    /// 401 or 403 for a key a command printed (`CommandKeyResolver`).
    case commandKeyRefused
    /// 429.
    case rateLimited
    /// 5xx, 529, "overloaded".
    case providerTrouble
    /// No reply, or the reply stopped, within the time limit.
    case timedOut
    /// The server could not be reached.
    case noConnection

    public var text: String {
        switch self {
        case .keyRefused: "The server refused the key. Check the key in Settings."
        case .commandKeyRefused: "The server refused the key from your command. Sign in with your tool again, then try again."
        case .rateLimited: "The model provider is limiting requests. Try again in a moment."
        case .providerTrouble: "The model provider is having trouble. Try again."
        case .timedOut: "The model did not answer in time."
        case .noConnection: "No connection to the model server."
        }
    }

    /// The same problem for a key that came from a command (only a refused key differs).
    public func forCommandKey(_ fromCommand: Bool) -> ProviderProblem {
        fromCommand && self == .keyRefused ? .commandKeyRefused : self
    }

    /// `text`, naming the tool a refused key came from: "The server refused the key from
    /// my-gateway-cli. Sign in with it again, then try again."
    public func text(commandTool: String?) -> String {
        guard self == .commandKeyRefused, let tool = commandTool, !tool.isEmpty else { return text }
        return "The server refused the key from \(tool). Sign in with it again, then try again."
    }

    /// The problem in plain words with the cause `message` names, and whether to wait
    /// before trying again: "The model provider is overloaded (HTTP 529). Wait a minute,
    /// then try again." A refused key reads as `text(commandTool:)`. Only a message that
    /// names no cause (a server failure with no status and no words for it) keeps the
    /// general `text`.
    public func text(message: String, commandTool: String? = nil) -> String {
        let m = message.lowercased()
        let status = Self.httpStatus(m)
        let code = status.map { " (HTTP \($0))" } ?? ""
        switch self {
        case .keyRefused, .commandKeyRefused:
            return text(commandTool: commandTool)
        case .rateLimited:
            return "Too many requests to the model provider\(code). Wait a minute, then try again."
        case .providerTrouble:
            if status == 529 || m.contains("overloaded") {
                return "The model provider is overloaded\(code). Wait a minute, then try again."
            }
            if status == 503 || m.contains("service unavailable") {
                return "The model provider's server is unavailable\(code). Wait a minute, then try again."
            }
            if status != nil || ["api_error", "server_error", "internal server error", "bad gateway"].contains(where: m.contains) {
                return "The model provider's server had an error\(code). Wait a moment, then try again."
            }
            return text
        case .timedOut:
            return "The model did not answer in time\(code). You can try again right away."
        case .noConnection:
            return "No connection to the model server. Check the network and the server address, then try again."
        }
    }

    /// From a typed error: the message first (it holds the HTTP status), then the kind.
    public init?(_ error: ModelError) {
        if let p = ProviderProblem(message: error.message) {
            self = p
            return
        }
        let m = error.message.lowercased()
        switch error.kind {
        case .auth:
            // A key that is not there was never refused: the caller says "add a key".
            if m.contains("no api key") || m.contains("could not read the api key") { return nil }
            self = .keyRefused
        case .rateLimited:
            self = m.contains("overloaded") ? .providerTrouble : .rateLimited
        case .network:
            self = Self.mentionsTimeOut(m) ? .timedOut : .noConnection
        case .provider:
            guard error.retryable else { return nil }
            self = .providerTrouble
        case .invalidRequest, .cancelled:
            return nil
        }
    }

    /// From a message as a run's outcome carries it. Nil when it is not a provider failure
    /// these words fit (the message is then shown as it is).
    public init?(message: String) {
        let m = message.lowercased()
        if let status = Self.httpStatus(m) {
            switch status {
            case 401, 403: self = .keyRefused
            case 408: self = .timedOut
            case 429: self = m.contains("overloaded") ? .providerTrouble : .rateLimited
            case 500...599: self = .providerTrouble
            default: return nil
            }
            return
        }
        if ["authentication_error", "permission_error", "invalid x-api-key", "invalid api key", "invalid_api_key", "incorrect api key"]
            .contains(where: m.contains) {
            self = .keyRefused
        } else if m.contains("overloaded") || m.contains("api_error") || m.contains("server_error") || m.contains("internal server error")
                    || m.contains("bad gateway") || m.contains("service unavailable") {
            self = .providerTrouble
        } else if m.contains("rate_limit") || m.contains("rate limit") || m.contains("too many requests") {
            self = .rateLimited
        } else if m.contains("no reply from the model within") || m.contains("the model stopped sending for") || Self.mentionsTimeOut(m) {
            self = .timedOut
        } else if m.contains("network error") || m.contains("offline") || m.contains("not connected to the internet")
                    || m.contains("could not connect to the server") || m.contains("cannot connect") || m.contains("connection refused")
                    || m.contains("hostname could not be found") || m.contains("cannot find host") || m.contains("network connection was lost") {
            self = .noConnection
        } else {
            return nil
        }
    }

    static func mentionsTimeOut(_ lowercased: String) -> Bool {
        lowercased.contains("timed out") || lowercased.contains("timeout")
    }

    /// The status of "HTTP 429" (or "http 429:") in a message.
    static func httpStatus(_ lowercased: String) -> Int? {
        guard let r = lowercased.range(of: "http ") else { return nil }
        let digits = lowercased[r.upperBound...].prefix(3)
        guard digits.count == 3, digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }
}

/// Which provider refused a key, from the failure message and the setup: a model that
/// failed to start names its role ("Could not start the watcher model (...)"); an error
/// in the middle of a run is the actor's (only the actor's errors pause or fail a run).
public enum KeyRefusal {
    public static func provider(message: String, setup: ModelSetup) -> ProviderKind? {
        guard ProviderProblem(message: message) == .keyRefused else { return nil }
        for role in ModelRole.allCases where message.hasPrefix("Could not start the \(role.rawValue) model") {
            return setup.choice(for: role).provider
        }
        return setup.actor.provider
    }
}

/// What the app does when a run's events say a key was refused.
public enum KeyRefusalSignal {
    public struct Action: Hashable, Sendable {
        /// Drop the command's cached key. On any refused key, from any role, in a failure,
        /// a pause or a warning, whatever provider the text blames: it costs at most one
        /// command run.
        public var clearCommandKey: Bool
        /// The refused key was the OpenAI-compatible one from this command: the result
        /// names its tool.
        public var keyCommand: String?
        /// The run is paused on a refused key, from a command or saved: it ends instead.
        /// Its sessions still hold the refused key, so Resume would fail again; Try again
        /// starts a new task, which reads the key (or runs the command) again.
        public var endRun: Bool
    }

    /// The action for `event`, nil when it says nothing about a refused key.
    /// `keyCommand`: the command in force for the setup's OpenAI-compatible server.
    public static func action(for event: SessionEvent, keyCommand: String?, setup: ModelSetup) -> Action? {
        let message: String
        let paused: Bool
        switch event {
        case .paused(.error(let m)): (message, paused) = (m, true)
        case .finished(.failed(let m)): (message, paused) = (m, false)
        case .warning(let w):
            guard let f = LoopWording.roleCheckFailure(w) else { return nil }
            (message, paused) = (f.message, false)
        default: return nil
        }
        guard ProviderProblem(message: message) == .keyRefused else { return nil }
        let fromCommand = keyCommand != nil && KeyRefusal.provider(message: message, setup: setup) == .openAICompatible
        if case .warning = event { return Action(clearCommandKey: true, keyCommand: nil, endRun: false) } // the run goes on
        return Action(clearCommandKey: true, keyCommand: fromCommand ? keyCommand : nil, endRun: paused)
    }
}

/// The tool a key command runs: its first word, without the folder.
public enum KeyCommandTool {
    public static func name(_ command: String) -> String {
        let first = command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return first.split(separator: "/").last.map(String.init) ?? first
    }
}
