import Foundation
import PacerCore

/// Writes a sanitized Codex/Grok home that the original Core parsers can read.
public enum HeadlessSampleHome {
    public static let threadID = "019a0000-0000-7000-8000-00000000a001"
    public static let turnID = "sample-turn-1"

    @discardableResult
    public static func prepare(at root: URL, now: Date = Date(), attention: Bool = false) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let codex = root.appendingPathComponent(".codex", isDirectory: true)
        let grok = root.appendingPathComponent(".grokbot", isDirectory: true)
        try files.createDirectory(at: grok, withIntermediateDirectories: true)
        try writeCodex(home: codex, now: now, attention: attention)
        try writeGrok(home: grok, now: now, active: true)
        try writeQuota(root: root, now: now)
        return root
    }

    public static func writeCodex(home: URL, now: Date, attention: Bool, completed: Bool = false) throws {
        let files = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy/MM/dd"
        let day = home.appendingPathComponent("sessions/" + formatter.string(from: now), isDirectory: true)
        try files.createDirectory(at: day, withIntermediateDirectories: true)
        let rollout = day.appendingPathComponent("rollout-\(threadID).jsonl")
        var lines: [String] = [
            #"{"timestamp":"\#(iso(now.addingTimeInterval(-30)))","type":"session_meta","payload":{"id":"\#(threadID)","originator":"codex_cli_rs"}}"#,
            #"{"timestamp":"\#(iso(now.addingTimeInterval(-20)))","type":"event_msg","payload":{"type":"task_started","turn_id":"\#(turnID)"}}"#
        ]
        if completed {
            lines.append(#"{"timestamp":"\#(iso(now.addingTimeInterval(-2)))","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(turnID)"}}"#)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: rollout, atomically: true, encoding: .utf8)
        let hooks = home.appendingPathComponent("pacer/hooks", isDirectory: true)
        try files.createDirectory(at: hooks, withIntermediateDirectories: true)
        let event = attention ? "PermissionRequest" : (completed ? "Stop" : "UserPromptSubmit")
        var row: [String: Any] = [
            "v": 1, "hook": 1, "at": now.timeIntervalSince1970, "event": event, "thread": threadID,
            "turn": turnID, "agent": NSNull(), "agentType": NSNull(), "transcript": rollout.path,
            "agentTranscript": NSNull(), "approval": attention ? "exec" : NSNull(), "reason": NSNull()
        ]
        if completed { row["event"] = "Stop" }
        let data = try JSONSerialization.data(withJSONObject: row) + Data([10])
        try data.write(to: hooks.appendingPathComponent("events.jsonl"))
        let index = #"{"id":"\#(threadID)","thread_name":"Sample compile task"}"# + "\n"
        try index.write(to: home.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)
    }

    public static func writeGrok(home: URL, now: Date, active: Bool) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let status = active ? "active" : "idle"
        let board: [String: Any] = [
            "version": 1,
            "updatedAt": iso(now),
            "bots": [[
                "id": "beacon",
                "name": "Beacon",
                "role": "Review",
                "status": status,
                "currentTask": active ? "Check layout" : "",
                "updatedAt": iso(now)
            ]]
        ]
        try JSONSerialization.data(withJSONObject: board).write(to: home.appendingPathComponent("pacer-status.json"))
        let start = Int64(now.addingTimeInterval(-8).timeIntervalSince1970 * 1000)
        let log = #"{"event":"sand.local_exec_daemon.span","frameKind":"local_tool","outcome":"ok","startEpochMs":\#(start),"durationMs":1200}"# + "\n"
        try log.write(to: home.appendingPathComponent("local-exec-daemon.log"), atomically: true, encoding: .utf8)
    }

    public static func writeQuota(root: URL, now: Date, remaining: Double = 64) throws {
        let snapshot: [String: Any] = [
            "provider": "codex",
            "capturedAt": iso(now),
            "windows": [[
                "id": "week",
                "usedPercent": 100 - remaining,
                "durationMinutes": 10080,
                "resetsAt": iso(now.addingTimeInterval(2 * 86400))
            ]]
        ]
        let folder = root.appendingPathComponent("quota", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: snapshot).write(to: folder.appendingPathComponent("codex.json"))
    }

    private static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
