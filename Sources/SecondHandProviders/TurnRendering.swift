import Foundation
import SecondHandCore
import SecondHandProtocol

/// One piece of a rendered user turn.
enum TurnPart: Equatable {
    case text(String)
    case image(EncodedFrame)
}

/// Turns a `TurnInput` into provider-neutral parts. Every provider uses the same
/// wording so behavior is comparable and earlier turns stay byte-stable (cacheable).
public enum TurnRenderer {
    /// Parts of one user turn: for each frame a label and its picture (or a note
    /// that the picture was dropped from history), then one text block.
    static func parts(_ input: TurnInput, includeImages: Bool, space: CoordinateSpace, resize: ImageResizeRule? = nil) -> [TurnPart] {
        var parts: [TurnPart] = []
        for f in input.frames {
            let id = f.encoded.frameID.rawValue
            if includeImages {
                let seen = resize?.resized(f.encoded.pixelSize) ?? f.encoded.pixelSize
                let size = "\(Int(seen.width))x\(Int(seen.height))"
                parts.append(.text(space == .pixels ? "Frame \(id) (\(size) pixels):" : "Frame \(id):"))
                parts.append(.image(f.encoded))
            } else {
                parts.append(.text("Frame \(id) (picture no longer shown)."))
            }
        }
        let body = text(for: input)
        if !body.isEmpty || parts.isEmpty { parts.append(.text(body.isEmpty ? "Continue." : body)) }
        return parts
    }

    /// The text block of a turn: user text, receipts, keyboard focus and notes, one item per line.
    public static func text(for input: TurnInput) -> String {
        var lines: [String] = []
        if let t = input.userText, !t.isEmpty { lines.append("User: \(t)") }
        if !input.receipts.isEmpty {
            // One receipt per line: a held-back one says what to do in a full sentence.
            lines.append("Receipts: " + input.receipts.map(\.modelText).joined(separator: "\n"))
        }
        if let f = input.focus, !f.isEmpty { lines.append("Keyboard focus: \(f)") }
        for n in input.notes { lines.append("Note: " + note(n)) }
        return lines.joined(separator: "\n")
    }

    static func note(_ n: TurnNote) -> String {
        switch n {
        case .userInterrupted(.mouse):
            "The user moved or clicked the mouse, so your remaining commands were dropped. Look at the new frame before acting."
        case .userInterrupted(.keyboard):
            "The user pressed a key, so your remaining commands were dropped. Look at the new frame before acting."
        case .userInterrupted(.doubleEscape):
            "The user pressed Escape twice to stop you."
        case .userInterrupted(.voice):
            "The user started speaking while you worked, so your remaining commands were dropped. Look at the new frame before acting."
        case .userAnswered(let a):
            "The user answered: \(a)"
        case .confirmation(let approved):
            approved ? "The user approved the confirmation; the commands after it ran."
                : "The user declined the confirmation; that action and the commands after it did not run. Do not retry it unless the user asks."
        case .parseIssues(let issues):
            "These lines were not understood and did not run: " + issues.map { "line \($0.line) (\($0.kind.rawValue)): \($0.text)" }.joined(separator: "; ")
        case .text(let t):
            t
        }
    }

    /// `data:<mime>;base64,<...>`
    static func dataURI(_ f: EncodedFrame) -> String {
        "data:\(f.encoding.mimeType);base64,\(f.data.base64EncodedString())"
    }
}

/// JSON helpers. Requests are serialized with sorted keys so equal input gives equal
/// bytes, which prompt caching needs.
enum JSON {
    static func data(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func object(_ text: String) -> [String: Any]? {
        guard let d = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        return nil
    }
}

/// FNV-1a 64-bit, hex. Stable across launches (unlike `hashValue`).
func stableHash(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 0x100000001b3
    }
    return String(h, radix: 16)
}
