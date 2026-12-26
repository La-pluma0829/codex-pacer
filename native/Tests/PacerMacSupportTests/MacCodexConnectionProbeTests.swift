import Foundation
import SQLite3
import XCTest
import PacerMacSupport

final class MacCodexConnectionProbeTests: XCTestCase {
    func testRetriesMustBeRecentForTheSameThreadAfterItsLastOutput() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        var database: OpaquePointer?
        let result = sqlite3_open(home.appendingPathComponent("logs_2.sqlite").path, &database)
        defer { sqlite3_close(database) }
        XCTAssertEqual(result, SQLITE_OK)

        let sql = """
            CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER,
              thread_id TEXT, target TEXT, feedback_log_body TEXT);
            INSERT INTO logs (ts, ts_nanos, thread_id, target, feedback_log_body) VALUES
              (190, 0, 'with-retries', 'codex_core::responses_retry', 'stream disconnected - retrying sampling request'),
              (195, 0, 'with-retries', 'codex_core::responses_retry', 'stream disconnected - retrying https://chatgpt.com/backend-api/codex/responses'),
              (196, 0, 'single', 'codex_core::responses_retry', 'stream disconnected - retrying sampling request'),
              (197, 0, 'single', 'unrelated', 'stream disconnected - retrying sampling request'),
              (151, 0, 'stale', 'codex_core::responses_retry', 'stream disconnected - retrying sampling request'),
              (152, 0, 'stale', 'codex_core::responses_retry', 'stream disconnected - retrying sampling request'),
              (190, 0, 'grace', 'codex_core::responses_retry', 'stream disconnected - retrying sampling request'),
              (199, 0, 'grace', 'codex_core::responses_retry', 'stream disconnected - retrying sampling request');
            """
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        let now = Date(timeIntervalSince1970: 200)
        let candidates = ["with-retries", "single", "stale", "grace"].map {
            MacCodexConnectionProbe.Candidate(threadID: $0, since: Date(timeIntervalSince1970: 100))
        }
        let retries = MacCodexConnectionProbe.retrying(in: home, candidates: candidates, now: now)
        XCTAssertEqual(Set(retries.keys), ["with-retries"])
        let incident = try XCTUnwrap(retries["with-retries"])
        XCTAssertEqual(incident.latest, Date(timeIntervalSince1970: 195))
        XCTAssertEqual(incident.service, .chatGPT)
        XCTAssertFalse(incident.stillApplies(since: nil))
        XCTAssertFalse(incident.stillApplies(since: Date(timeIntervalSince1970: 192)))
        XCTAssertTrue(incident.stillApplies(since: Date(timeIntervalSince1970: 189)))

        let recovered = MacCodexConnectionProbe.Candidate(threadID: "with-retries", since: Date(timeIntervalSince1970: 192))
        XCTAssertTrue(MacCodexConnectionProbe.retrying(in: home, candidates: [recovered], now: now).isEmpty)
    }

    func testOnlyValidLocalPortsAreAccepted() {
        XCTAssertEqual(MacCodexConnectionProbe.Route(port: ""), .system)
        XCTAssertEqual(MacCodexConnectionProbe.Route(port: " 7890 "), .loopback(7890))
        XCTAssertNil(MacCodexConnectionProbe.Route(port: "0"))
        XCTAssertNil(MacCodexConnectionProbe.Route(port: "65536"))
        XCTAssertNil(MacCodexConnectionProbe.Route(port: "https://example.test"))
    }
}
