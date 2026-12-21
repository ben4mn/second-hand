import Darwin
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
                place = host(url).flatMap { isLoopback($0) ? nil : $0 }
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

    /// This Mac only: `localhost`, a dotted IPv4 literal in 127.0.0.0/8, or the IPv6
    /// loopback `::1` (in any spelling). A `.local` name, a LAN address, or a name that
    /// merely starts with "127." is another machine.
    static func isLoopback(_ host: String) -> Bool {
        if host == "localhost" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return UInt32(bigEndian: v4.s_addr) >> 24 == 127
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            var loopback = in6addr_loopback
            return memcmp(&v6, &loopback, MemoryLayout<in6_addr>.size) == 0
        }
        return false
    }
}
