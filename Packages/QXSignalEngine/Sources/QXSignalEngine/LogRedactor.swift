import Foundation

/// Cross-platform, Swift 6 `Sendable` sensitive-data redactor using native `Regex`.
/// Always redacts BEFORE truncating so partial tokens/secrets are never leaked.
public enum LogRedactor: Sendable {
    private static let sensitiveKeyPattern =
        #"(?i)(ssid|session(?:_?id)?|sid|cf_clearance|bearer|csrf(?:_?token)?|cookie|token|authorization|password|passwd|email|liveBalance|demoBalance|uid|accountId|account_id)"#

    // Matches JWTs: eyJ<header>.<payload>.<sig>
    private nonisolated(unsafe) static let jwtRegex: Regex<Substring> = {
        try! Regex(#"eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]*"#)
    }()

    // Matches Bearer tokens in headers or strings
    private nonisolated(unsafe) static let bearerRegex: Regex<Substring> = {
        try! Regex(#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{6,}"#)
    }()

    // Matches JSON / escaped JSON key-value pairs with string values
    private nonisolated(unsafe) static let jsonStringSecretRegex: Regex<Substring> = {
        try! Regex(#"(?i)\\?"(?:ssid|session(?:_?id)?|sid|cf_clearance|bearer|csrf(?:_?token)?|cookie|token|authorization|password|passwd|email|liveBalance|demoBalance|uid|accountId|account_id)\\?"\s*:\s*\\?"[^"\\]{1,512}\\?""#)
    }()

    // Matches JSON / escaped JSON key-value pairs with numeric values (e.g. liveBalance, demoBalance, uid, accountId)
    private nonisolated(unsafe) static let jsonNumberSecretRegex: Regex<Substring> = {
        try! Regex(#"(?i)\\?"(?:liveBalance|demoBalance|uid|accountId|account_id|sid|session(?:_?id)?)\\?"\s*:\s*-?[0-9]+(?:\.[0-9]+)?"#)
    }()

    // Matches URL query params or key=value pairs (e.g. ?ssid=abc&token=xyz, ssid="abc", or Cookie: cf_clearance=abc)
    private nonisolated(unsafe) static let querySecretRegex: Regex<Substring> = {
        try! Regex(#"(?i)\b(?:ssid|session(?:_?id)?|sid|cf_clearance|csrf(?:_?token)?|cookie|token|authorization|password|passwd|email|liveBalance|demoBalance|uid|accountId|account_id)\s*[:=]\s*(?:"[^"]{1,512}"|'[^']{1,512}'|[^\s&;,\"'\}]+)"#)
    }()

    // Matches email addresses anywhere in free text
    private nonisolated(unsafe) static let emailRegex: Regex<Substring> = {
        try! Regex(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#)
    }()

    private static let sensitiveKeysLower: Set<String> = [
        "ssid", "session", "sessionid", "session_id", "sid", "cf_clearance",
        "bearer", "csrf", "csrftoken", "csrf_token", "cookie", "set-cookie",
        "token", "authorization", "password", "passwd", "email",
        "livebalance", "demobalance", "uid", "accountid", "account_id"
    ]

    /// Redacts all sensitive credentials, tokens, emails, and balances BEFORE applying optional truncation.
    public static func redact(_ input: String, maxLength: Int? = nil) -> String {
        guard !input.isEmpty else { return input }
        var out = input

        out = out.replacing(jwtRegex, with: "[REDACTED_JWT]")
        out = out.replacing(bearerRegex, with: "Bearer [REDACTED]")

        // Redact JSON string values while preserving key name for diagnostics
        out = replaceCapturePreservingPrefix(
            in: out,
            regex: jsonStringSecretRegex,
            replacementValue: "[REDACTED]"
        )

        // Redact JSON numeric balances/IDs while preserving key name
        out = replaceNumericCapturePreservingPrefix(
            in: out,
            regex: jsonNumberSecretRegex,
            replacementValue: "\"[REDACTED]\""
        )

        // Redact query/header key=value pairs
        out = replaceQueryCapturePreservingPrefix(
            in: out,
            regex: querySecretRegex,
            replacementValue: "[REDACTED]"
        )

        // Redact bare email addresses
        out = out.replacing(emailRegex, with: "[REDACTED_EMAIL]")

        if let maxLength, maxLength > 0, out.count > maxLength {
            let cutoff = out.index(out.startIndex, offsetBy: maxLength)
            return String(out[..<cutoff]) + "…"
        }
        return out
    }

    public static func redactMetadata(_ metadata: [String: String], maxValueLength: Int = 256) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(metadata.count)
        for (key, value) in metadata {
            let lower = key.lowercased()
            if sensitiveKeysLower.contains(lower) || lower.contains("token") || lower.contains("secret") || lower.contains("cookie") || lower.contains("password") {
                result[key] = "[REDACTED]"
            } else {
                result[key] = redact(value, maxLength: maxValueLength)
            }
        }
        return result
    }

    /// Produces a structural redacted skeleton (keys & value types) for unknown WS frames.
    public static func frameSkeleton(_ raw: String, maxLength: Int = 200) -> String {
        let safe = redact(raw)
        if safe.count <= maxLength { return safe }
        let idx = safe.index(safe.startIndex, offsetBy: maxLength)
        return String(safe[..<idx]) + "…"
    }

    private static func replaceCapturePreservingPrefix(
        in text: String,
        regex: Regex<Substring>,
        replacementValue: String
    ) -> String {
        // Use simple scan over matches: keep prefix up to opening quote of value, replace value, keep closing quote
        var result = ""
        var lastIndex = text.startIndex
        for match in text.matches(of: regex) {
            result += String(text[lastIndex..<match.range.lowerBound])
            let matched = String(text[match.range])
            if let colonIdx = matched.firstIndex(of: ":") {
                let afterColon = matched[matched.index(after: colonIdx)...]
                if let firstQuote = afterColon.firstIndex(of: "\"") {
                    let prefixEnd = matched.index(after: firstQuote)
                    let prefix = String(matched[..<prefixEnd])
                    let isEscaped = matched.hasSuffix("\\\"")
                    let suffix = isEscaped ? "\\\"" : "\""
                    result += prefix + replacementValue + suffix
                } else {
                    result += "[REDACTED]"
                }
            } else {
                result += "[REDACTED]"
            }
            lastIndex = match.range.upperBound
        }
        result += String(text[lastIndex...])
        return result
    }

    private static func replaceNumericCapturePreservingPrefix(
        in text: String,
        regex: Regex<Substring>,
        replacementValue: String
    ) -> String {
        var result = ""
        var lastIndex = text.startIndex
        for match in text.matches(of: regex) {
            result += String(text[lastIndex..<match.range.lowerBound])
            let matched = String(text[match.range])
            if let colonIdx = matched.firstIndex(of: ":") {
                let prefix = String(matched[...colonIdx])
                result += prefix + " " + replacementValue
            } else {
                result += replacementValue
            }
            lastIndex = match.range.upperBound
        }
        result += String(text[lastIndex...])
        return result
    }

    private static func replaceQueryCapturePreservingPrefix(
        in text: String,
        regex: Regex<Substring>,
        replacementValue: String
    ) -> String {
        var result = ""
        var lastIndex = text.startIndex
        for match in text.matches(of: regex) {
            result += String(text[lastIndex..<match.range.lowerBound])
            let matched = String(text[match.range])
            if let sepIdx = matched.firstIndex(where: { $0 == "=" || $0 == ":" }) {
                let prefix = String(matched[...sepIdx])
                result += prefix + replacementValue
            } else {
                result += replacementValue
            }
            lastIndex = match.range.upperBound
        }
        result += String(text[lastIndex...])
        return result
    }
}
