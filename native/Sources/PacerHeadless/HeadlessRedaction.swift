import Foundation
import PacerCore

public enum HeadlessRedaction {
    private static let sensitiveKeys: Set<String> = [
        "authorization", "cookie", "setcookie", "apikey", "token", "accesstoken", "refreshtoken",
        "authtoken", "password", "secret", "prompt", "reply", "response", "currenttask",
        "email", "account", "credential", "credentials"
    ]

    static func sensitiveKey(_ key: String) -> Bool {
        sensitiveKeys.contains(key.lowercased().filter { $0 != "-" && $0 != "_" })
    }

    public static func redact(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, item) in dictionary {
                result[key] = sensitiveKey(key) ? "********" : redact(item)
            }
            return result
        }
        if let array = value as? [Any] { return array.map(redact) }
        if let text = value as? String { return redact(text: text) }
        return value
    }

    // Never copy a capture into the replacement. This is a last check for
    // credentials, not a way to make arbitrary conversation text safe.
    private static let sensitive = try! NSRegularExpression(pattern: [
        #"bearer\s+[^\s"',;]+"#,
        #"(?:api[_-]?key|(?:access[_-]?|refresh[_-]?|auth[_-]?)?token|password|secret|authorization|cookie)["']?\s*[:=]\s*[^\r\n]+"#,
        #"sk-[a-z0-9._~+/=-]+"#,
        #"[a-z0-9._%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}"#
    ].joined(separator: "|"), options: .caseInsensitive)

    public static func redact(text: String) -> String {
        sensitive.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "********")
    }

    public static func containsSensitive(_ text: String) -> Bool {
        sensitive.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // Keep local UUIDs usable by diagnostics. Other IDs can contain names,
    // file paths, tool call arguments or arbitrary provider text.
    static func activityID(_ id: String) -> String {
        if id.hasPrefix("local:"), let uuid = UUID(uuidString: String(id.dropFirst(6))) {
            return "local:" + uuid.uuidString.lowercased()
        }
        return CompletionDismissalStore.digest(["activity", id])
    }
}
