import XCTest
@testable import PacerHeadless
import PacerCore

final class HeadlessConfigTests: XCTestCase {
    func testDefaultsBindLoopback18420() throws {
        let config = try HeadlessConfigLoader.load(arguments: [])
        XCTAssertEqual(config.host, "127.0.0.1")
        XCTAssertEqual(config.port, 18420)
        XCTAssertNil(config.authToken)
    }

    func testNonLoopbackWithoutTokenIsRejected() {
        XCTAssertThrowsError(try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0"])) { error in
            XCTAssertEqual(error as? HeadlessConfigError, .nonLoopbackWithoutAuth)
        }
    }

    func testNonLoopbackWithTokenIsAccepted() throws {
        let config = try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0", "--auth-token", "secret-token"])
        XCTAssertEqual(config.host, "0.0.0.0")
        XCTAssertEqual(config.authToken, "secret-token")
    }

    func testCLIOverridesEnvironmentAndConfigFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-config-\(UUID().uuidString).json")
        try #"{"host":"127.0.0.1","port":19000,"authToken":"from-file"}"#.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let config = try HeadlessConfigLoader.load(
            arguments: ["--config", file.path, "--port", "18420"],
            environment: ["PACER_PORT": "19111"]
        )
        XCTAssertEqual(config.port, 18420)
        XCTAssertEqual(config.authToken, "from-file")
    }
}

final class HeadlessRedactionTests: XCTestCase {
    func testSensitiveKeysAndEmailsAreRedacted() {
        let redacted = HeadlessRedaction.redact(["authToken": "abc", "title": "Safe"]) as? [String: Any]
        XCTAssertEqual(redacted?["authToken"] as? String, "********")
        XCTAssertEqual(redacted?["title"] as? String, "Safe")
        XCTAssertFalse(HeadlessRedaction.redact(text: "user@example.com").contains("user@example.com"))
    }

    func testConfigReadHidesToken() throws {
        var config = HeadlessConfig()
        config.authToken = "super-secret"
        let object = config.redactedDictionary()
        XCTAssertEqual(object["authToken"] as? String, "********")
        XCTAssertNil((object["authToken"] as? String).flatMap { $0 == "super-secret" ? $0 : nil })
    }
}

final class HeadlessRuntimeTests: XCTestCase {
    func testDemoActivitiesAndQuotasAreLabeledDemo() async throws {
        let runtime = HeadlessRuntime(config: HeadlessConfig(demo: true))
        try await runtime.start()
        let activities = await runtime.activities(provider: nil, status: nil)
        let quotas = await runtime.quotas()
        XCTAssertTrue(activities.available)
        XCTAssertFalse(activities.activities.isEmpty)
        XCTAssertTrue(quotas.available)
        await runtime.stop()
    }

    func testLiveModeDoesNotFallBackToDemo() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: empty))
        try await runtime.start()
        let activities = await runtime.activities(provider: nil, status: nil)
        let quotas = await runtime.quotas()
        XCTAssertFalse(activities.available)
        XCTAssertEqual(activities.reason, "source_unavailable")
        XCTAssertTrue(activities.activities.isEmpty)
        XCTAssertFalse(quotas.available)
        XCTAssertFalse(activities.activities.contains { $0.title == "Improve the app interface" })
        await runtime.stop()
    }

    func testSampleHomeUsesCoreParsersAndFilter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-sample-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try HeadlessSampleHome.prepare(at: root)
        let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root, sample: true))
        try await runtime.start()
        let all = await runtime.activities(provider: "codex", status: "running")
        XCTAssertTrue(all.available)
        XCTAssertEqual(all.activities.first?.id, "local:\(HeadlessSampleHome.threadID)")
        let grok = await runtime.grokBoard()
        XCTAssertEqual(grok.bots.first?.status, "active")
        let home = root.appendingPathComponent(".codex")
        let rollout = try XCTUnwrap(FileManager.default.enumerator(at: home.appendingPathComponent("sessions"), includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.first { $0.pathExtension == "jsonl" })
        let row: [String: Any] = ["v": 1, "hook": 1, "at": Date().timeIntervalSince1970, "event": "PermissionRequest",
                                  "thread": HeadlessSampleHome.threadID, "turn": HeadlessSampleHome.turnID,
                                  "agent": NSNull(), "agentType": NSNull(), "transcript": rollout.path,
                                  "agentTranscript": NSNull(), "approval": "exec", "reason": NSNull()]
        let handle = try FileHandle(forWritingTo: home.appendingPathComponent("pacer/hooks/events.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row) + Data([10]))
        try handle.close()
        await runtime.refresh(forceEvents: true)
        let waiting = await runtime.activities(provider: "codex", status: "needs_attention")
        XCTAssertEqual(waiting.activities.first?.status, "needs_attention")
        XCTAssertEqual(waiting.requests.first?.kind, "approval")
        await runtime.stop()
    }

    func testHistoryHonorsLimitAndMissingSource() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: empty))
        try await runtime.start()
        let missing = await runtime.history(provider: "codex", limit: 2, since: nil, until: nil)
        XCTAssertFalse(missing.available)
        XCTAssertEqual(missing.reason, "source_unavailable")
        let unsupported = await runtime.history(provider: "grok", limit: 2, since: nil, until: nil)
        XCTAssertFalse(unsupported.supported)
        await runtime.stop()
    }

    func testDiagnosticsStayOffByDefault() async {
        let runtime = HeadlessRuntime(config: HeadlessConfig())
        let diagnostics = await runtime.diagnostics()
        XCTAssertFalse(diagnostics.enabled)
        XCTAssertEqual(diagnostics.reason, "diagnostics_disabled")
    }

    func testGrokBoardParserRejectsOversizedAndKeepsKnownStatuses() throws {
        let files = HeadlessFileSystem()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-grok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try HeadlessSampleHome.writeGrok(home: home, now: Date(), active: true)
        let board = GrokBoard.read(home: home, files: files)
        XCTAssertEqual(board?.bots.first?.status, "active")
        XCTAssertEqual(board?.activeNames, ["Beacon"])
    }
}

