import SecondHandCore

/// Splits text for typing with `CGEventKeyboardSetUnicodeString`.
public enum TextChunker {
    /// The most UTF-16 units one keyboard event carries reliably.
    public static let maxUnitsPerEvent = 20

    /// One unit of typing.
    public enum Piece: Hashable, Sendable {
        /// Sent as one Unicode key down/up pair.
        case text(String)
        /// Pressed as a real key (newlines become Return, tabs Tab).
        case key(NamedKey)
    }

    /// Splits `text` into pieces of at most `limit` UTF-16 units. Chunks break only
    /// between grapheme clusters, so emoji, flags and combining sequences stay whole;
    /// a single cluster longer than `limit` is split between Unicode scalars (never
    /// inside a surrogate pair). `\n`, `\r\n` and `\r` become `.key(.return)`, `\t` `.key(.tab)`.
    public static func pieces(_ text: String, limit: Int = maxUnitsPerEvent) -> [Piece] {
        let limit = max(2, limit)
        var out: [Piece] = []
        var current = ""
        var units = 0
        func flush() {
            if !current.isEmpty { out.append(.text(current)) }
            current = ""
            units = 0
        }
        for c in text {
            if c == "\n" || c == "\r\n" || c == "\r" {
                flush()
                out.append(.key(.return))
                continue
            }
            if c == "\t" {
                flush()
                out.append(.key(.tab))
                continue
            }
            let n = c.utf16.count
            if n > limit {
                flush()
                var part = ""
                var partUnits = 0
                for scalar in c.unicodeScalars {
                    let su = scalar.utf16.count
                    if partUnits + su > limit {
                        out.append(.text(part))
                        part = ""
                        partUnits = 0
                    }
                    part.unicodeScalars.append(scalar)
                    partUnits += su
                }
                if !part.isEmpty { out.append(.text(part)) }
                continue
            }
            if units + n > limit { flush() }
            current.append(c)
            units += n
        }
        flush()
        return out
    }
}

/// How one chunk of typed text is posted: as a person types it. Each character the layout
/// makes with one key press is that key (`stroke`, with its Shift or Option); the rest go as
/// Unicode-only events (`unicode`, consecutive ones joined).
public enum TypingPlanner {
    public enum Step: Hashable, Sendable {
        case stroke(Character, KeyStroke)
        case unicode(String)
    }

    /// `capsLock`: letters are typed as Unicode, so their case is as written whatever the
    /// app does with the Caps Lock state.
    public static func steps(_ text: String, layout: any KeyboardLayout, capsLock: Bool) -> [Step] {
        var out: [Step] = []
        var run = ""
        for c in text {
            if let stroke = layout.stroke(for: c), !(capsLock && c.isCased) {
                if !run.isEmpty { out.append(.unicode(run)); run = "" }
                out.append(.stroke(c, stroke))
            } else {
                run.append(c)
            }
        }
        if !run.isEmpty { out.append(.unicode(run)) }
        return out
    }
}
