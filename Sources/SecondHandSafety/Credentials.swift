import Foundation

/// Heuristics for text that looks like a secret (API key, token, private key, password).
public enum CredentialDetector {
    /// True if `text` contains something that looks like a credential.
    public static func looksLikeCredential(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        if patterns.contains(where: { $0.firstMatch(in: text, range: range) != nil }) { return true }
        return text.split(whereSeparator: \.isWhitespace).contains { looksLikePasswordToken(String($0)) }
    }

    /// A single token mixing character classes the way generated passwords and keys do.
    static func looksLikePasswordToken(_ t: String) -> Bool {
        guard t.count >= 8, t.count <= 256 else { return false }
        if t.contains("://") || t.contains("/") || t.contains("\\") { return false } // URLs and paths
        if t.contains("@"), t.contains(".") { return false } // email addresses
        var lower = false, upper = false, digit = false, symbol = false
        for c in t {
            if c.isLowercase { lower = true } else if c.isUppercase { upper = true } else if c.isNumber { digit = true } else { symbol = true }
        }
        let classes = [lower, upper, digit, symbol].filter { $0 }.count
        if classes == 4 { return true }
        return t.count >= 20 && classes >= 3 && digit
    }

    private static let patterns: [NSRegularExpression] = [
        #"sk-(ant-|proj-)?[A-Za-z0-9_\-]{16,}"#,
        #"AIza[0-9A-Za-z_\-]{30,}"#,
        #"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}"#,
        #"github_pat_[A-Za-z0-9_]{30,}"#,
        #"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#,
        #"\beyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\."#,
        #"(?i)\b(password|passwd|passcode|pwd|secret|api[_ -]?key|token)\s*[:=]\s*\S+"#,
    ].map { try! NSRegularExpression(pattern: $0) }
}
