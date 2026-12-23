import Foundation

/// The user's own words for the request that runs: the request's text, then each thing they
/// added to it by speech while it ran (talking over the agent, or resuming it by voice), one
/// part each. Never text read from the screen, never the model's words, never an earlier
/// request of the session. The policy reads them (`DefaultSafetyPolicy.requestApproval`); they
/// are never logged.
public struct RequestWords: Hashable, Sendable {
    public var parts: [String]

    public init(_ parts: [String]) { self.parts = parts }
    public init(_ text: String) { parts = [text] }
}

/// A phrase with a few words inside that works as one verb: "let <Sam> know".
public struct FramedVerb: Hashable, Sendable {
    /// The phrase's first and last words.
    public var first: String
    public var last: String
    /// How many words may stand between them (at least one).
    public var maxInside: Int
    public var kinds: Set<RiskCategory>

    public init(first: String, last: String, maxInside: Int, kinds: Set<RiskCategory>) {
        self.first = first
        self.last = last
        self.maxInside = maxInside
        self.kinds = kinds
    }
}

/// One language's words for `RequestApprovalMatcher`, lowercase and without diacritics (the
/// request is folded the same way: case, diacritics and width ignored). Every word matches
/// whole: "sending" is not "send".
public struct RequestApprovalLanguage: Hashable, Sendable {
    /// Verbs that count anywhere in the request, with the kinds each approves.
    public var verbs: [String: Set<RiskCategory>]
    /// Verbs that count only at the start of the request or of a clause, because they are
    /// also nouns: "message Clay" asks for a send, "open the message" does not.
    public var clauseVerbs: [String: Set<RiskCategory>]
    /// Phrases counted like a clause verb ("let Sam know").
    public var framedVerbs: [FramedVerb]
    /// Words after which a clause starts, besides a comma, a full stop, `;`, `:`, `!`, `?` and a
    /// line break.
    public var clauseWords: Set<String>
    /// Words that may come between the start of a clause and its verb ("please message Clay").
    public var leadWords: Set<String>
    /// A verb right after one of these is a noun ("draft a reply"); so is one after a possessive
    /// (`possessiveSuffix`: "Clay's reply").
    public var determiners: Set<String>
    public var possessiveSuffix: String?
    /// One of these within `negationReach` words before a verb takes it back ("don't send it",
    /// "show me before you send it"); so does a word that ends in `negationSuffix` ("won't").
    public var negations: Set<String>
    public var negationSuffix: String?
    public var negationReach: Int
    /// A clause verb or framed verb whose next word (or a word inside) is one of these is about
    /// the user, not a message to someone else: "ask me before you send it", "let me know".
    public var selfWords: Set<String>
    /// A clause verb followed by one of these is a noun: "message from Clay".
    public var nounFollowers: Set<String>

    public init(verbs: [String: Set<RiskCategory>], clauseVerbs: [String: Set<RiskCategory>], framedVerbs: [FramedVerb] = [],
                clauseWords: Set<String> = [], leadWords: Set<String> = [], determiners: Set<String> = [], possessiveSuffix: String? = nil,
                negations: Set<String> = [], negationSuffix: String? = nil, negationReach: Int = 3, selfWords: Set<String> = [],
                nounFollowers: Set<String> = []) {
        self.verbs = verbs
        self.clauseVerbs = clauseVerbs
        self.framedVerbs = framedVerbs
        self.clauseWords = clauseWords
        self.leadWords = leadWords
        self.determiners = determiners
        self.possessiveSuffix = possessiveSuffix
        self.negations = negations
        self.negationSuffix = negationSuffix
        self.negationReach = negationReach
        self.selfWords = selfWords
        self.nounFollowers = nounFollowers
    }

    /// English.
    public static let english: RequestApprovalLanguage = {
        var verbs: [String: Set<RiskCategory>] = [:]
        for w in ["send", "resend", "reply", "respond"] { verbs[w] = [.send] }
        for w in ["post", "submit"] { verbs[w] = [.send, .publish] }
        verbs["publish"] = [.publish]
        for w in ["delete", "remove", "trash", "erase", "discard"] { verbs[w] = [.delete] }
        var clauseVerbs: [String: Set<RiskCategory>] = [:]
        // "forward" too: "forward this to Sam" asks for a send, "move forward" and "fast forward" do not.
        for w in ["message", "text", "email", "mail", "dm", "ping", "tell", "ask", "notify", "forward"] { clauseVerbs[w] = [.send] }
        return RequestApprovalLanguage(
            verbs: verbs, clauseVerbs: clauseVerbs,
            framedVerbs: [FramedVerb(first: "let", last: "know", maxInside: 3, kinds: [.send])],
            clauseWords: ["and", "then"], leadWords: ["please", "also", "now", "just"],
            determiners: ["a", "an", "the", "my", "your", "his", "her", "their", "this", "that", "our", "its"], possessiveSuffix: "'s",
            negations: ["don't", "dont", "not", "never", "without", "no", "before"], negationSuffix: "n't", negationReach: 3,
            selfWords: ["me", "us"], nounFollowers: ["from"])
    }()

    /// One word of the request, and what comes right before it.
    struct Word {
        var text: String
        /// The request or a clause starts here (after lead words).
        var clauseStart: Bool
        /// A comma, full stop or the like stands right before it (or it is the first word).
        var afterStop: Bool
    }

    /// The kinds `text` (one part of a request) asks for in plain words.
    func kinds(in text: String) -> Set<RiskCategory> {
        let words = Self.words(text, clauseWords: Set(clauseWords.map(Self.fold)), leadWords: Set(leadWords.map(Self.fold)))
        let verbs = Self.folded(self.verbs), clauseVerbs = Self.folded(self.clauseVerbs)
        let determiners = Set(self.determiners.map(Self.fold)), negations = Set(self.negations.map(Self.fold))
        let selfWords = Set(self.selfWords.map(Self.fold)), nounFollowers = Set(self.nounFollowers.map(Self.fold))
        let possessive = possessiveSuffix.map(Self.fold), negationSuffix = self.negationSuffix.map(Self.fold)

        func isNegation(_ w: String) -> Bool { negations.contains(w) || negationSuffix.map { w.hasSuffix($0) } == true }
        func negated(_ i: Int) -> Bool { words[max(0, i - negationReach)..<i].contains { isNegation($0.text) } }
        func determined(_ i: Int) -> Bool {
            guard i > 0, !words[i].afterStop else { return false }
            let before = words[i - 1].text
            return determiners.contains(before) || possessive.map { before.hasSuffix($0) && before.count > $0.count } == true
        }
        /// The word right after `i` in the same clause piece (no stop between), if any.
        func next(_ i: Int) -> String? { i + 1 < words.count && !words[i + 1].afterStop ? words[i + 1].text : nil }

        var out = Set<RiskCategory>()
        for (i, w) in words.enumerated() {
            if let k = verbs[w.text], !determined(i), !negated(i) { out.formUnion(k) }
            guard w.clauseStart, !negated(i) else { continue }
            if let k = clauseVerbs[w.text], !determined(i), next(i).map({ selfWords.contains($0) || nounFollowers.contains($0) }) != true {
                out.formUnion(k)
            }
            for f in framedVerbs where Self.fold(f.first) == w.text {
                let last = Self.fold(f.last)
                var inside: [String] = []
                var j = i + 1
                while j < words.count, !words[j].afterStop, inside.count <= f.maxInside {
                    if words[j].text == last {
                        if !inside.isEmpty, !inside.contains(where: { selfWords.contains($0) }) { out.formUnion(f.kinds) }
                        break
                    }
                    inside.append(words[j].text)
                    j += 1
                }
            }
        }
        return out
    }

    static func fold(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func folded(_ d: [String: Set<RiskCategory>]) -> [String: Set<RiskCategory>] {
        Dictionary(d.map { (fold($0.key), $0.value) }, uniquingKeysWith: { $0.union($1) })
    }

    /// Marks that end a clause.
    static let stops: Set<Character> = [",", ".", ";", ":", "!", "?", "\n", "\r", "\u{2028}", "\u{2029}"]

    /// The words of `text`, folded, each with whether a clause starts there. A word is a run of
    /// letters and digits; an apostrophe between letters stays in it ("don't", "Clay's"), and so
    /// does a full stop between letters or digits ("2.5", "example.com").
    static func words(_ text: String, clauseWords: Set<String>, leadWords: Set<String>) -> [Word] {
        let chars = Array(fold(text))
        var out: [Word] = []
        var current = ""
        var start = true, stopped = true
        func flush() {
            guard !current.isEmpty else { return }
            out.append(Word(text: current, clauseStart: start, afterStop: stopped))
            stopped = false
            if clauseWords.contains(current) { start = true } else if !(start && leadWords.contains(current)) { start = false }
            current = ""
        }
        for (i, c) in chars.enumerated() {
            let nextIsWordChar = i + 1 < chars.count && (chars[i + 1].isLetter || chars[i + 1].isNumber)
            if c.isLetter || c.isNumber {
                current.append(c)
            } else if (c == "'" || c == ".") && !current.isEmpty && nextIsWordChar {
                current.append(c)
            } else {
                flush()
                if stops.contains(c) {
                    start = true
                    stopped = true
                }
            }
        }
        flush()
        return out
    }
}

/// Finds, in the user's own words for a request (`RequestWords`), a plain ask for the kinds
/// of action the safety policy would otherwise confirm. Local and deterministic: no model is
/// asked. English for now; each language is one `RequestApprovalLanguage`, so more can join.
///
/// A request can approve a send, a delete or a publish (`approvableKinds`); never a payment or
/// a transfer, whatever a language lists.
public struct RequestApprovalMatcher: Hashable, Sendable {
    /// The only kinds a request may approve.
    public static let approvableKinds: Set<RiskCategory> = [.send, .delete, .publish]

    public var languages: [RequestApprovalLanguage]

    public init(languages: [RequestApprovalLanguage] = [.english]) {
        self.languages = languages
    }

    /// The kinds the words ask for, in any part, in any language; only `approvableKinds`. Each
    /// part is read on its own: a negation never reaches into the next part.
    public func kinds(in words: RequestWords) -> Set<RiskCategory> {
        var out = Set<RiskCategory>()
        for part in words.parts {
            for language in languages { out.formUnion(language.kinds(in: part)) }
        }
        return out.intersection(Self.approvableKinds)
    }

    /// True if the words ask for `kind` and a request may approve it.
    public func approves(_ kind: RiskCategory, in words: RequestWords) -> Bool {
        approves([kind], in: words)
    }

    /// True if the words ask for every one of `kinds`, and a request may approve each. False for
    /// none at all.
    public func approves(_ kinds: Set<RiskCategory>, in words: RequestWords) -> Bool {
        guard !kinds.isEmpty, kinds.isSubset(of: Self.approvableKinds) else { return false }
        return kinds.isSubset(of: self.kinds(in: words))
    }
}
