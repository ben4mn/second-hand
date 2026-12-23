import Foundation

/// What kind of consequence a risky control has.
public enum RiskCategory: String, Hashable, Sendable, Codable, CaseIterable {
    case send, delete, payment, publish, transfer
}

/// Finds words such as "Send", "Delete", "Pay" in accessibility titles, in several
/// languages. Matching is case- and diacritic-insensitive; Latin-script words must
/// match whole words (so "Postpone" is not "post"), CJK words match anywhere.
public struct RiskyWordMatcher: Hashable, Sendable {
    /// Lowercase keyword or phrase → category.
    public var words: [String: RiskCategory]

    public init(words: [String: RiskCategory] = RiskyWordMatcher.defaultWords) {
        self.words = words
    }

    /// The first risky word found in `title`, with its category.
    public func match(_ title: String) -> (word: String, category: RiskCategory)? {
        matches(title, all: false).first
    }

    /// Every risky word found in `title`, with its category, in the order `match` tries them
    /// ("Send money" holds both "send" and the transfer phrase "send money").
    public func matches(_ title: String) -> [(word: String, category: RiskCategory)] {
        matches(title, all: true)
    }

    private func matches(_ title: String, all: Bool) -> [(word: String, category: RiskCategory)] {
        let folded = Self.fold(title)
        guard !folded.isEmpty else { return [] }
        let tokens = Self.tokens(folded)
        let joined = " " + tokens.joined(separator: " ") + " "
        var out: [(word: String, category: RiskCategory)] = []
        for (word, category) in words.sorted(by: { $0.key < $1.key }) {
            let w = Self.fold(word)
            let found = if w.unicodeScalars.contains(where: Self.isCJK) {
                folded.contains(w)
            } else {
                joined.contains(" " + Self.tokens(w).joined(separator: " ") + " ")
            }
            guard found else { continue }
            out.append((word, category))
            if !all { break }
        }
        return out
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func tokens(_ s: String) -> [String] {
        s.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    static func isCJK(_ u: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(u.value) || (0x3400...0x9FFF).contains(u.value) || (0xAC00...0xD7AF).contains(u.value)
    }

    /// English plus common translations (de, fr, es, it, nl, pt, ja, zh, ko, ru).
    public static let defaultWords: [String: RiskCategory] = {
        var w: [String: RiskCategory] = [:]
        func add(_ c: RiskCategory, _ list: [String]) { for x in list { w[x] = c } }
        add(.send, ["send", "send now", "reply all", "senden", "envoyer", "enviar", "inviare", "invia", "verzenden", "versturen",
                    "送信", "发送", "發送", "보내기", "전송", "отправить"])
        add(.delete, ["delete", "remove", "erase", "move to trash", "empty trash", "trash", "discard", "wipe",
                      "löschen", "loschen", "entfernen", "supprimer", "effacer", "eliminar", "borrar", "quitar", "elimina", "cancella",
                      "rimuovi", "verwijderen", "wissen", "apagar", "excluir", "remover", "削除", "消去", "删除", "刪除", "삭제", "удалить", "стереть"])
        add(.payment, ["pay", "pay now", "buy", "buy now", "purchase", "checkout", "check out", "place order", "submit order",
                       "confirm order", "order now", "subscribe", "bezahlen", "kaufen", "jetzt kaufen", "bestellen", "zahlungspflichtig bestellen",
                       "payer", "acheter", "commander", "pagar", "comprar", "paga", "compra", "acquista", "betalen", "kopen", "bestellen",
                       "支払", "購入", "注文", "支付", "购买", "購買", "결제", "구매", "оплатить", "купить", "заказать"])
        add(.publish, ["post", "publish", "tweet", "share now", "veröffentlichen", "veroffentlichen", "posten", "publier", "publicar",
                       "pubblica", "publiceren", "投稿", "公開", "发布", "發佈", "게시", "опубликовать"])
        add(.transfer, ["transfer", "wire", "send money", "überweisen", "uberweisen", "virement", "transférer", "transferir",
                        "transferencia", "trasferisci", "bonifico", "overboeken", "overmaken", "送金", "振込", "转账", "轉帳", "송금", "перевести"])
        return w
    }()
}
