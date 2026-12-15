import Foundation

/// Removes secrets from text before it reaches an error message or a log.
public enum Redactor {
    public static let placeholder = "[redacted]"

    /// Replaces every occurrence of each secret (8+ characters), then anything that
    /// looks like a provider API key or a bearer token.
    public static func redact(_ text: String, secrets: [String] = []) -> String {
        var out = text
        for s in secrets where s.count >= 8 {
            out = out.replacingOccurrences(of: s, with: placeholder)
        }
        for pattern in patterns {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: placeholder)
        }
        return out
    }

    // Key-like tokens: sk-..., sk-ant-..., AIza..., "Bearer <token>", x-api-key headers.
    private static let patterns: [NSRegularExpression] = [
        #"sk-[A-Za-z0-9_\-]{8,}"#,
        #"AIza[0-9A-Za-z_\-]{20,}"#,
        #"(?i)(?<=bearer )[A-Za-z0-9._\-]{8,}"#,
        #"(?i)(?<=x-api-key: )\S{8,}"#,
        #"(?i)(?<=x-goog-api-key: )\S{8,}"#,
    ].map { try! NSRegularExpression(pattern: $0) }
}
