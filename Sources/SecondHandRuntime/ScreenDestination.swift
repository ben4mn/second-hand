import Foundation
import SecondHandProtocol

/// Where pictures of the screen go, in one line for the menu bar menu and the setup
/// chip.
///
/// Every role counts, not only the actor: the watcher and planner see frames, and the
/// safety model gets the task and the labels of what the agent is about to touch. With
/// "Plan while I talk" on and a planner set, a frame goes to the planner while the user
/// is still speaking, before a task runs.
public enum ScreenDestination {
    /// "Screen is sent to Anthropic while a task runs", "... and while you talk" when a
    /// plan starts while the user speaks, or "Screen stays on this Mac".
    public static func line(for setup: ModelSetup, compatibleBaseURL: String, planWhileTalking: Bool = false) -> String {
        let places = destinations(for: setup, compatibleBaseURL: compatibleBaseURL)
        guard !places.isEmpty else { return "Screen stays on this Mac" }
        let when = planWhileTalking && setup.planner != nil ? "while a task runs and while you talk" : "while a task runs"
        return "Screen is sent to \(Phrase.list(places)) \(when)"
    }

    /// The places outside this Mac, actor first: a provider's name, "a server on your
    /// network" for an OpenAI-compatible server on the local network, or the host of
    /// one elsewhere (`ServerKind`). Empty when everything runs here.
    public static func destinations(for setup: ModelSetup, compatibleBaseURL: String) -> [String] {
        var out: [String] = []
        for choice in setup.distinctChoices {
            let place: String?
            switch choice.provider {
            case .openAICompatible:
                // As the session reads it: an unreadable URL means the local default.
                let url = URL(string: compatibleBaseURL) ?? RuntimeCatalog.localBaseURL
                switch ServerKind.of(url) {
                case .thisMac: place = nil
                case .localNetwork: place = networkPlace
                case .elsewhere: place = host(url)
                }
            case .anthropic, .openAI, .gemini:
                place = choice.provider.displayName
            }
            if let place, !out.contains(place) { out.append(place) }
        }
        return out
    }

    /// How a server on the local network is named in the line.
    public static let networkPlace = "a server on your network"

    static func host(_ url: URL) -> String? {
        guard var h = url.host(percentEncoded: false)?.lowercased() else { return nil }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h.isEmpty ? nil : h
    }
}
