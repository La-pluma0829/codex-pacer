import Foundation

public enum HeadlessRedaction {
    private static let sensitiveKeys: Set<String> = [
        "authorization", "cookie", "set-cookie", "apikey", "api_key", "api-key", "token",
        "authtoken", "auth_token", "password", "secret", "prompt", "reply", "response",
        "email", "account", "credential", "credentials"
    ]

    public static func redact(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, item) in dictionary {
                if sensitiveKeys.contains(key.lowercased()) {
                    result[key] = "********"
                } else {
                    result[key] = redact(item)
                }
            }
            return result
        }
        if let array = value as? [Any] { return array.map(redact) }
        if let text = value as? String { return redact(text: text) }
        return value
    }

    public static func redact(text: String) -> String {
        var output = text
        let patterns = [
            #"(?i)(bearer\s+)[A-Za-z0-9._\-]+"#,
            #"(?i)(api[_-]?key\s*[:=]\s*)\S+"#,
            #"(?i)(sk-[A-Za-z0-9]{8,})"#,
            #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                let template = pattern.contains("(") ? "$1********" : "********"
            output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: template)
            }
        }
        return output
    }

    public static func containsSensitive(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("sk-") { return true }
        if lowered.contains("bearer ") && !lowered.contains("********") { return true }
        return text.range(of: #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
