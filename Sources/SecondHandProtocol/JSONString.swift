// JSON-style string literals for the action language, decoded incrementally so
// `type` lines can stream. Tolerant: unknown escapes are kept literally.

enum JSONString {
    struct Decoded {
        /// Decoded UTF-8 bytes.
        var bytes: [UInt8]
        /// Index of the first byte not consumed.
        var next: Int
        /// True if the closing quote was found (`next` is just past it).
        var closed: Bool
    }

    private static func hexValue(_ c: UInt8) -> UInt32? {
        switch c {
        case 0x30...0x39: UInt32(c - 0x30)
        case 0x41...0x46: UInt32(c - 0x41 + 10)
        case 0x61...0x66: UInt32(c - 0x61 + 10)
        default: nil
        }
    }

    private enum Hex4 { case value(UInt32), needMore, invalid }

    /// Reads `\uXXXX` starting at `i` (the backslash).
    private static func readEscapedU(_ b: [UInt8], _ i: Int, _ end: Int) -> Hex4 {
        let pattern: [UInt8?] = [0x5C, 0x75, nil, nil, nil, nil]
        var v: UInt32 = 0
        for k in 0..<6 {
            guard i + k < end else { return .needMore }
            let c = b[i + k]
            if let want = pattern[k] {
                if c != want { return .invalid }
            } else {
                guard let h = hexValue(c) else { return .invalid }
                v = v << 4 | h
            }
        }
        return .value(v)
    }

    private static func appendScalar(_ v: UInt32, to out: inout [UInt8]) {
        let scalar = Unicode.Scalar(v) ?? "\u{FFFD}"
        out.append(contentsOf: Array(String(Character(scalar)).utf8))
    }

    /// Decodes a string body starting just after the opening quote.
    ///
    /// With `final == false` (streaming), stops before an escape that might be
    /// incomplete. With `final == true`, an incomplete escape is taken literally and
    /// an unterminated string runs to `end`.
    static func decode(_ b: [UInt8], from start: Int, end: Int, final: Bool) -> Decoded {
        var out: [UInt8] = []
        var i = start
        scan: while i < end {
            let c = b[i]
            if c == 0x22 { return Decoded(bytes: out, next: i + 1, closed: true) }
            if c != 0x5C {
                out.append(c)
                i += 1
                continue
            }
            guard i + 1 < end else {
                if final { out.append(c); i += 1; continue }
                break scan
            }
            let e = b[i + 1]
            switch e {
            case 0x22: out.append(0x22); i += 2
            case 0x5C: out.append(0x5C); i += 2
            case 0x2F: out.append(0x2F); i += 2
            case 0x62: out.append(0x08); i += 2
            case 0x66: out.append(0x0C); i += 2
            case 0x6E: out.append(0x0A); i += 2
            case 0x72: out.append(0x0D); i += 2
            case 0x74: out.append(0x09); i += 2
            case 0x75:
                switch readEscapedU(b, i, end) {
                case .needMore where !final:
                    break scan
                case .needMore, .invalid:
                    out.append(contentsOf: [0x5C, 0x75])
                    i += 2
                case .value(let v):
                    if (0xD800...0xDBFF).contains(v) {
                        switch readEscapedU(b, i + 6, end) {
                        case .needMore where !final:
                            break scan
                        case .value(let lo) where (0xDC00...0xDFFF).contains(lo):
                            appendScalar(0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00), to: &out)
                            i += 12
                        default:
                            appendScalar(0xFFFD, to: &out)
                            i += 6
                        }
                    } else {
                        appendScalar((0xDC00...0xDFFF).contains(v) ? 0xFFFD : v, to: &out)
                        i += 6
                    }
                }
            default:
                // Unknown escape (e.g. a Windows path): keep it as written.
                out.append(contentsOf: [0x5C, e])
                i += 2
            }
        }
        return Decoded(bytes: out, next: i, closed: false)
    }

    /// Encodes `s` as a quoted literal that `decode` turns back into `s`.
    static func encode(_ s: String) -> String {
        var r = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": r += "\\\""
            case "\\": r += "\\\\"
            case "\n": r += "\\n"
            case "\r": r += "\\r"
            case "\t": r += "\\t"
            case "\u{08}": r += "\\b"
            case "\u{0C}": r += "\\f"
            default:
                if u.value < 0x20 || u.value == 0x7F {
                    let hex = String(u.value, radix: 16)
                    r += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    r.unicodeScalars.append(u)
                }
            }
        }
        return r + "\""
    }
}
