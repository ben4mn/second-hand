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
    /// One of these anywhere before a verb in its clause takes it back ("don't send it", "do not
    /// under any circumstances send it", "show me before you send it"); so does a word that ends
    /// in `negationSuffix` ("won't"). A clause ends at a comma, a full stop and the like, or one of
    /// `negationClauseWords`.
    public var negations: Set<String>
    public var negationSuffix: String?
    public var negationReach: Int
    /// A clause verb or framed verb whose next word (or a word inside) is one of these is about
    /// the user, not a message to someone else: "ask me before you send it", "let me know".
    public var selfWords: Set<String>
    /// A clause verb followed by one of these is a noun: "message from Clay".
    public var nounFollowers: Set<String>
    /// Verbs that click a control the request names ("click the Send button": `namesControl`).
    public var clickVerbs: Set<String>
    /// Words that end the clause a negation reaches back through ("and", "then", "but").
    public var negationClauseWords: Set<String>
    /// Phrases that take back what came before them, anywhere after the verb in the rest of the
    /// request ("send it, no wait", "click send, actually no").
    public var retractions: [String]
    /// Words that may stand between such a verb and the control's title ("on", "the").
    public var controlLead: [String]
    /// Role words that may follow the title ("button").
    public var roleWords: Set<String>

    public init(verbs: [String: Set<RiskCategory>], clauseVerbs: [String: Set<RiskCategory>], framedVerbs: [FramedVerb] = [],
                clauseWords: Set<String> = [], leadWords: Set<String> = [], determiners: Set<String> = [], possessiveSuffix: String? = nil,
                negations: Set<String> = [], negationSuffix: String? = nil, negationReach: Int = 3, selfWords: Set<String> = [],
                nounFollowers: Set<String> = [], clickVerbs: Set<String> = [], controlLead: [String] = [], roleWords: Set<String> = [],
                negationClauseWords: Set<String> = [], retractions: [String] = []) {
        self.clickVerbs = clickVerbs
        self.negationClauseWords = negationClauseWords
        self.retractions = retractions
        self.controlLead = controlLead
        self.roleWords = roleWords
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
            selfWords: ["me", "us"], nounFollowers: ["from"],
            clickVerbs: ["click", "tap", "press", "hit", "select", "choose"], controlLead: ["on", "the"],
            roleWords: ["button", "link", "tab", "icon", "menu", "item", "option", "checkbox", "field"],
            negationClauseWords: ["and", "then", "but"],
            retractions: ["no wait", "don't", "dont", "do not", "never mind", "nevermind", "cancel that", "actually no", "not yet", "stop"])
    }()

    /// The words of `text`, folded, with the clause words of this language.
    func words(of text: String) -> [Word] {
        Self.words(text, clauseWords: Set(clauseWords.map(Self.fold)), leadWords: Set(leadWords.map(Self.fold)))
    }

    /// True when the verb at `i` is taken back: a negation anywhere before it in its clause, or
    /// a retraction anywhere after it, in the rest of this part or in a later part (`later`,
    /// each folded into words). When in doubt, the request asks.
    func takenBack(_ i: Int, in words: [Word], later: [[String]]) -> Bool {
        let negations = Set(self.negations.map(Self.fold)), suffix = negationSuffix.map(Self.fold)
        let boundaries = Set(negationClauseWords.map(Self.fold))
        func isNegation(_ w: String) -> Bool { negations.contains(w) || suffix.map { w.hasSuffix($0) } == true }
        if !words[i].afterStop {
            var j = i - 1
            while j >= 0 {
                let w = words[j].text
                if boundaries.contains(w) { break }
                if isNegation(w) { return true }
                if words[j].afterStop { break }
                j -= 1
            }
        }
        let phrases = retractions.map { Self.words($0, clauseWords: [], leadWords: []).map(\.text) }.filter { !$0.isEmpty }
        let rest = [words[(i + 1)...].map(\.text)] + later
        return rest.contains { seq in phrases.contains { Self.contains(seq, $0) } }
    }

    /// `seq` holds `phrase` as consecutive words.
    static func contains(_ seq: [String], _ phrase: [String]) -> Bool {
        guard phrase.count <= seq.count else { return false }
        return (0...(seq.count - phrase.count)).contains { start in (0..<phrase.count).allSatisfy { seq[start + $0] == phrase[$0] } }
    }

    /// True when `text` (one part of a request) clicks the control titled `title` by name: a
    /// click verb (`clickVerbs`), then optionally "on", optionally "the" (`controlLead`, in that
    /// order), then the title's words exactly (case and diacritics ignored), then nothing more in
    /// that clause, a clause word ("and", "then") or one role word (`roleWords`); with no
    /// negation within `negationReach` words before the verb. "click the Send button" names
    /// "Send"; "click the blue button", "click the send money button" and "don't click the send
    /// button" do not.
    func namesControl(_ title: String, in text: String, later: [[String]] = []) -> Bool {
        let clause = Set(clauseWords.map(Self.fold))
        let words = self.words(of: text)
        let name = Self.words(title, clauseWords: [], leadWords: []).map(\.text)
        guard !name.isEmpty else { return false }
        let verbs = Set(clickVerbs.map(Self.fold)), lead = controlLead.map(Self.fold), roles = Set(roleWords.map(Self.fold))
        /// The word at `j` in the same clause piece as the verb (no stop before it), if any.
        func word(_ j: Int) -> String? { j < words.count && !words[j].afterStop ? words[j].text : nil }
        for (i, w) in words.enumerated() where verbs.contains(w.text) {
            guard !takenBack(i, in: words, later: later) else { continue }
            var j = i + 1
            for l in lead where word(j) == l { j += 1 }
            guard (0..<name.count).allSatisfy({ word(j + $0) == name[$0] }) else { continue }
            guard let after = word(j + name.count) else { return true }
            if roles.contains(after) || clause.contains(after) { return true }
        }
        return false
    }

    /// One word of the request, and what comes right before it.
    struct Word {
        var text: String
        /// The request or a clause starts here (after lead words).
        var clauseStart: Bool
        /// A comma, full stop or the like stands right before it (or it is the first word).
        var afterStop: Bool
    }

    /// The kinds `text` (one part of a request) asks for in plain words. `later`: the parts
    /// after it, folded into words, for a retraction there.
    func kinds(in text: String, later: [[String]] = []) -> Set<RiskCategory> {
        let words = self.words(of: text)
        let verbs = Self.folded(self.verbs), clauseVerbs = Self.folded(self.clauseVerbs)
        let determiners = Set(self.determiners.map(Self.fold))
        let selfWords = Set(self.selfWords.map(Self.fold)), nounFollowers = Set(self.nounFollowers.map(Self.fold))
        let possessive = possessiveSuffix.map(Self.fold)

        func negated(_ i: Int) -> Bool { takenBack(i, in: words, later: later) }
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
        for (k, part) in words.parts.enumerated() {
            for language in languages { out.formUnion(language.kinds(in: part, later: later(words, after: k, language))) }
        }
        return out.intersection(Self.approvableKinds)
    }

    /// The parts after part `k`, as `language` reads their words (a retraction there counts).
    func later(_ words: RequestWords, after k: Int, _ language: RequestApprovalLanguage) -> [[String]] {
        words.parts.dropFirst(k + 1).map { language.words(of: $0).map(\.text) }
    }

    /// True if the words ask for `kind` and a request may approve it.
    public func approves(_ kind: RiskCategory, in words: RequestWords) -> Bool {
        approves([kind], in: words)
    }

    /// True if a click on the control titled `title`, whose risky words are of `kinds`, is
    /// named by the words (`RequestApprovalLanguage.namesControl`, in any part, any language) and
    /// a request may approve every one of those kinds. False for none at all: text that looks
    /// like a credential, a payment or a transfer always asks.
    public func approvesClick(on title: String, kinds: Set<RiskCategory>, in words: RequestWords) -> Bool {
        guard !kinds.isEmpty, kinds.isSubset(of: Self.approvableKinds) else { return false }
        return words.parts.enumerated().contains { k, part in
            languages.contains { $0.namesControl(title, in: part, later: later(words, after: k, $0)) }
        }
    }

    /// True if the words ask for every one of `kinds`, and a request may approve each. False for
    /// none at all.
    public func approves(_ kinds: Set<RiskCategory>, in words: RequestWords) -> Bool {
        guard !kinds.isEmpty, kinds.isSubset(of: Self.approvableKinds) else { return false }
        return kinds.isSubset(of: self.kinds(in: words))
    }
}
