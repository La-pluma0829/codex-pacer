import Foundation
import SQLite3

/// Reads retry timestamps from Codex's local log without retrieving the logged message.
package enum MacCodexConnectionProbe {
    package struct Candidate: Equatable, Sendable {
        package let threadID: String
        package let since: Date

        package init(threadID: String, since: Date) {
            self.threadID = threadID
            self.since = since
        }
    }

    package enum Route: Equatable, Sendable {
        case system
        case loopback(Int)

        package init?(port: String) {
            let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
            if port.isEmpty { self = .system; return }
            guard let number = Int(port), (1...65535).contains(number) else { return nil }
            self = .loopback(number)
        }
    }

    package enum Result: Equatable, Sendable {
        case responded(milliseconds: Int, status: Int?)
        case timedOut
        case failed
    }

    package enum Service: String, Sendable {
        case chatGPT, openAIAPI, chatGPTWebSocket

        var url: URL {
            switch self {
            case .chatGPT: URL(string: "https://chatgpt.com/backend-api/codex/responses")!
            case .openAIAPI: URL(string: "https://api.openai.com/v1/responses")!
            case .chatGPTWebSocket: URL(string: "https://ws.chatgpt.com/")!
            }
        }
    }

    package struct Retry: Equatable, Sendable {
        package let first: Date
        package let latest: Date
        package let service: Service?

        /// The turn can disappear, ask for approval, or produce output while a probe runs.
        package func stillApplies(since: Date?) -> Bool { since.map { $0 < first } ?? false }
    }

    package enum Path: Sendable {
        case system, localProxy, flClashNode
    }

    /// A single recent retry may already have recovered. Require two since the last
    /// output (or since the current turn began) and give the newest retry a grace period.
    package static func retrying(in home: URL, candidates: [Candidate], now: Date) -> [String: Retry] {
        let url = home.appendingPathComponent("logs_2.sqlite")
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(url.path, &database, flags, nil)
        defer { sqlite3_close(database) }
        guard result == SQLITE_OK else { return [:] }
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
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              let statement else { return [:] }
        defer { sqlite3_finalize(statement) }

        var retrying: [String: Retry] = [:]
        for candidate in candidates {
            let since = max(candidate.since, now.addingTimeInterval(-30))
            sqlite3_reset(statement)
            // Bind the Swift string for the duration of stepping the statement.
            candidate.threadID.withCString { thread in
                sqlite3_bind_text(statement, 1, thread, -1, nil)
                defer {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                }
                sqlite3_bind_int64(statement, 2, Int64(since.timeIntervalSince1970))
                sqlite3_bind_int64(statement, 3, Int64(now.timeIntervalSince1970))
                func sample() -> (Date, Service?)? {
                    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
                    let seconds = Double(sqlite3_column_int64(statement, 0))
                    let nanos = Double(sqlite3_column_int64(statement, 1)) / 1_000_000_000
                    let service = sqlite3_column_text(statement, 2).flatMap { Service(rawValue: String(cString: $0)) }
                    return (Date(timeIntervalSince1970: seconds + nanos), service)
                }
                guard let (newest, service) = sample(), let (earlier, previousService) = sample(),
                      earlier > since, now.timeIntervalSince(newest) >= 2 else { return }
                retrying[candidate.threadID] = .init(first: earlier, latest: newest,
                    service: previousService == nil || service == previousService ? service : nil)
            }
        }
        return retrying
    }

    package static func measure(route: Route, service: Service?) async -> (Path, Result) {
        let config = configuration(timeout: 5)
        let url = (service ?? .chatGPT).url
        if let service, let node = await FlClashConnectionProbe.node(for: service.url), !Task.isCancelled {
            return (.flClashNode, await node.measure(url: url))
        }
        var path: Path = .system
        if case .loopback(let port) = route {
            path = .localProxy
            config.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port
            ]
        }
        return (path, await measure(configuration: config, url: url))
    }

    static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return config
    }

    package static func measure(configuration: URLSessionConfiguration, url: URL) async -> Result {
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "HEAD"
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let (_, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode != 407 else { return .failed }
            let elapsed = Int(((ProcessInfo.processInfo.systemUptime - start) * 1_000).rounded())
            return .responded(milliseconds: elapsed, status: response.statusCode)
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .failed
        }
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
