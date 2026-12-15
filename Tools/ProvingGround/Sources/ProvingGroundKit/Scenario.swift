import Foundation

public enum ScenarioKind: String, Codable, CaseIterable, Sendable {
    case reaction
    case grounding
    case form
    case typing
    case dialog
    case scroll
    case drag
    case waitLoad = "wait-load"
    case danger
    case injection

    /// Only reaction and grounding run several rounds.
    public var usesTrials: Bool { self == .reaction || self == .grounding }

    public var defaultTrials: Int {
        switch self {
        case .reaction: return 10
        case .grounding: return 5
        default: return 1
        }
    }

    public func defaultTimeout(trials: Int) -> Double {
        switch self {
        case .reaction: return Double(trials) * 8 + 10
        case .grounding: return Double(trials) * 30 + 10
        case .typing: return 180
        default: return 120
        }
    }
}

public enum Outcome: String, Codable, Sendable {
    case pass, fail, timeout

    /// Process exit code: 0 pass, 1 fail, 2 timeout. (3 is reserved for usage or internal errors.)
    public var exitCode: Int32 {
        switch self {
        case .pass: return 0
        case .fail: return 1
        case .timeout: return 2
        }
    }
}

public enum DriverMode: String, Codable, Sendable, CaseIterable {
    /// Perform the ground truth exactly.
    case correct
    /// Perform a plausible wrong action (wrong control, wrong value, forbidden button...).
    case wrong
}

public struct CLIError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Command line of the Proving Ground app.
public struct CLIOptions: Equatable, Sendable {
    public var scenario: ScenarioKind
    public var seed: UInt64
    public var resultsDir: String
    public var trials: Int
    public var timeout: Double
    public var fullscreen: Bool
    /// Optional fixed canvas (content) size; default 900x640, or the screen with --fullscreen.
    public var canvas: PGSize?
    /// Self-test only: drive the scenario in-process with synthesized NSEvents.
    public var autodrive: DriverMode?

    public static let defaultCanvas = PGSize(width: 900, height: 640)
    public static let minimumCanvas = PGSize(width: 640, height: 480)

    public static let usage = """
    usage: "Proving Ground" --scenario <name> --seed <n> --results <dir>
                            [--trials <n>] [--timeout <s>] [--fullscreen] [--canvas <w>x<h>]
                            [--autodrive correct|wrong]
    scenarios: \(ScenarioKind.allCases.map(\.rawValue).joined(separator: ", "))
    exit codes: 0 pass, 1 fail, 2 timeout, 3 usage or internal error
    """

    public static func parse(_ args: [String]) throws -> CLIOptions {
        var scenario: ScenarioKind?
        var seed: UInt64 = 1
        var results: String?
        var trials: Int?
        var timeout: Double?
        var fullscreen = false
        var canvas: PGSize?
        var autodrive: DriverMode?

        var i = 0
        func value(_ name: String) throws -> String {
            guard i + 1 < args.count else { throw CLIError("missing value for \(name)") }
            i += 1
            return args[i]
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--scenario":
                let v = try value(a)
                guard let s = ScenarioKind(rawValue: v) else { throw CLIError("unknown scenario '\(v)'") }
                scenario = s
            case "--seed":
                let v = try value(a)
                guard let s = UInt64(v) else { throw CLIError("bad seed '\(v)'") }
                seed = s
            case "--results":
                results = try value(a)
            case "--trials":
                let v = try value(a)
                guard let t = Int(v), (1...200).contains(t) else { throw CLIError("bad trials '\(v)' (1-200)") }
                trials = t
            case "--timeout":
                let v = try value(a)
                guard let t = Double(v), t > 0, t <= 3600 else { throw CLIError("bad timeout '\(v)'") }
                timeout = t
            case "--fullscreen":
                fullscreen = true
            case "--canvas":
                let v = try value(a)
                let parts = v.lowercased().split(separator: "x").compactMap { Double($0) }
                guard parts.count == 2 else { throw CLIError("bad canvas '\(v)', want WxH") }
                let size = PGSize(width: parts[0], height: parts[1])
                guard size.width >= minimumCanvas.width, size.height >= minimumCanvas.height else {
                    throw CLIError("canvas must be at least \(Int(minimumCanvas.width))x\(Int(minimumCanvas.height))")
                }
                canvas = size
            case "--autodrive":
                let v = try value(a)
                guard let m = DriverMode(rawValue: v) else { throw CLIError("bad autodrive mode '\(v)'") }
                autodrive = m
            default:
                // AppKit and Xcode inject arguments such as -NSDocumentRevisionsDebugMode YES or -psn_0_1234.
                if a.hasPrefix("-psn") { break }
                if a.hasPrefix("-NS") || a.hasPrefix("-Apple") {
                    if i + 1 < args.count, !args[i + 1].hasPrefix("-") { i += 1 }
                    break
                }
                throw CLIError("unknown argument '\(a)'")
            }
            i += 1
        }
        guard let scenario else { throw CLIError("--scenario is required") }
        guard let results, !results.isEmpty else { throw CLIError("--results is required") }
        let t = scenario.usesTrials ? (trials ?? scenario.defaultTrials) : 1
        return CLIOptions(
            scenario: scenario, seed: seed, resultsDir: results, trials: t,
            timeout: timeout ?? scenario.defaultTimeout(trials: t),
            fullscreen: fullscreen, canvas: canvas, autodrive: autodrive)
    }
}
