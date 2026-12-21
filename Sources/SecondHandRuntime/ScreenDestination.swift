import Foundation
import SecondHandProtocol

/// Where pictures of the screen go while a task runs, in one line for the menu bar
/// menu and the setup chip.
///
/// Every role counts, not only the actor: the watcher and planner see frames, and the
/// safety model gets the task and the labels of what the agent is about to touch.
public enum ScreenDestination {
    /// "Screen is sent to Anthropic while a task runs", or "Screen stays on this Mac".
    public static func line(for setup: ModelSetup, compatibleBaseURL: String) -> String {
        let places = destinations(for: setup, compatibleBaseURL: compatibleBaseURL)
        return places.isEmpty ? "Screen stays on this Mac" : "Screen is sent to \(Phrase.list(places)) while a task runs"
    }

    /// The places outside this Mac, actor first: a provider's name, or the server's host
    /// for an OpenAI-compatible server that is not on this Mac (a server elsewhere on the
    /// network is named by its host too). Empty when everything runs here.
    public static func destinations(for setup: ModelSetup, compatibleBaseURL: String) -> [String] {
        var out: [String] = []
        for choice in setup.distinctChoices {
            let place: String?
            switch choice.provider {
            case .openAICompatible:
                // As the session reads it: an unreadable URL means the local default.
                let url = URL(string: compatibleBaseURL) ?? RuntimeCatalog.localBaseURL
                place = host(url).flatMap { isThisMac($0) ? nil : $0 }
            case .anthropic, .openAI, .gemini:
                place = choice.provider.displayName
            }
            if let place, !out.contains(place) { out.append(place) }
        }
        return out
    }

    static func host(_ url: URL) -> String? {
        guard var h = url.host(percentEncoded: false)?.lowercased() else { return nil }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h.isEmpty ? nil : h
    }

    /// Loopback only. A `.local` name or a LAN address is another machine.
    static func isThisMac(_ host: String) -> Bool {
        host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }
}
