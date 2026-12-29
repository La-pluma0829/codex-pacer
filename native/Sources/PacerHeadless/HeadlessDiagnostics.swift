import Foundation
import SQLite3

enum HeadlessDiagnostics {
    struct Retry {
        var threadID: String
        var first: Date
        var latest: Date
        var service: String?
    }

    static func retrying(home: URL, threadIDs: [String], now: Date) -> [Retry] {
        let url = home.appendingPathComponent("logs_2.sqlite")
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard !threadIDs.isEmpty else { return [] }
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            return []
        }
        defer { sqlite3_close(database) }
        let query = """
            SELECT ts, ts_nanos,
              CASE
                WHEN instr(feedback_log_body, 'https://api.openai.com/') > 0 THEN 'openAIAPI'
                WHEN instr(feedback_log_body, 'wss://ws.chatgpt.com/') > 0
                  OR instr(feedback_log_body, 'https://ws.chatgpt.com/') > 0 THEN 'chatGPTWebSocket'
                WHEN instr(feedback_log_body, 'https://chatgpt.com/') > 0 THEN 'chatGPT'
              END
            FROM logs
            WHERE thread_id = ?1 AND ts BETWEEN ?2 AND ?3
              AND target = 'codex_core::responses_retry'
              AND instr(feedback_log_body, 'stream disconnected - retrying') > 0
            ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 2
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var retries: [Retry] = []
        for threadID in threadIDs.prefix(16) {
            let since = now.addingTimeInterval(-30)
            sqlite3_reset(statement)
            threadID.withCString { thread in
                defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
                sqlite3_bind_text(statement, 1, thread, -1, nil)
                sqlite3_bind_int64(statement, 2, Int64(since.timeIntervalSince1970))
                sqlite3_bind_int64(statement, 3, Int64(now.timeIntervalSince1970))
                func sample() -> (Date, String?)? {
                    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                    let seconds = Double(sqlite3_column_int64(statement, 0))
                    let nanos = Double(sqlite3_column_int64(statement, 1)) / 1_000_000_000
                    let service = sqlite3_column_text(statement, 2).map { String(cString: $0) }
                    return (Date(timeIntervalSince1970: seconds + nanos), service)
                }
                guard let (newest, service) = sample(), let (earlier, previous) = sample(),
                      earlier > since, now.timeIntervalSince(newest) >= 2 else { return }
                retries.append(Retry(threadID: threadID, first: earlier, latest: newest,
                                     service: previous == nil || service == previous ? service : nil))
            }
        }
        return retries
    }
}
