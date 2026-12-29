import XCTest
@testable import PacerHeadless
import PacerCore

final class HeadlessConfigTests: XCTestCase {
    func testDefaultsBindLoopback18420() throws {
        let config = try HeadlessConfigLoader.load(arguments: [], environment: [:])
        XCTAssertEqual(config.host, "127.0.0.1")
        XCTAssertEqual(config.port, 18420)
        XCTAssertNil(config.authToken)
    }

    func testNonLoopbackWithoutTokenIsRejected() {
        XCTAssertThrowsError(try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0"], environment: [:])) { error in
            XCTAssertEqual(error as? HeadlessConfigError, .nonLoopbackWithoutAuth)
        }
    }

    func testNonLoopbackWithTokenIsAccepted() throws {
        let config = try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0", "--auth-token", "secret-token"], environment: [:])
        XCTAssertEqual(config.host, "0.0.0.0")
        XCTAssertEqual(config.authToken, "secret-token")
    }

    func testInvalidListenerTokenAndPollDelayFailClosed() throws {
        for host in ["", "127.1", "1.2.3.4.", "1..2.3", "256.0.0.1", "01.2.3.4", "+1.2.3.4", "::1", "localhost "] {
            XCTAssertFalse(HeadlessConfigLoader.isValidHost(host))
        }
        XCTAssertTrue(HeadlessConfigLoader.isValidHost("localhost"))
        XCTAssertTrue(HeadlessConfigLoader.isValidHost("192.168.255.254"))
        for args in [["--host", "0.0.0.0", "--auth-token", "--demo"],
                     ["--host", "0.0.0.0", "--auth-token", "   "],
                     ["--host", "127.0.0.1\0extra", "--auth-token", "synthetic"],
                     ["--auth-token", "synthetic\r\n"]] {
            XCTAssertThrowsError(try HeadlessConfigLoader.load(arguments: args, environment: [:]))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try #"{"pollInterval":1e200}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try HeadlessConfigLoader.load(arguments: ["--config", file.path], environment: [:]))
        XCTAssertFalse(HeadlessFileSystem().replace(file, with: Data()))
        XCTAssertFalse(try Data(contentsOf: file).isEmpty)
    }

    func testManagerConsentAndLiveOverrideSurviveFileAndEnvironmentDefaults() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try #"{"host":"0.0.0.0","demo":true}"#.write(to: file, atomically: true, encoding: .utf8)
        let env = ["PACER_AUTH_TOKEN": "synthetic", "PACER_SAMPLE": "1"]
        let args = ["--manage", "--config", file.path, "--live"]
        XCTAssertThrowsError(try HeadlessConfigLoader.load(arguments: args, environment: env))
        XCTAssertThrowsError(try HeadlessConfigLoader.load(arguments: args + ["--host", "0.0.0.0"],
                                                          environment: env, allowExternal: false))
        let config = try HeadlessConfigLoader.load(arguments: args, environment: env, allowExternal: true)
        XCTAssertFalse(config.demo || config.sample)
        XCTAssertFalse(config.isLoopback)
        XCTAssertNotNil(config.authToken)
        let runtime = HeadlessRuntime(config: config, startupArguments: args, environment: env)
        try await runtime.reload()
        try #"{"host":"127.0.0.1"}"#.write(to: file, atomically: true, encoding: .utf8)
        do {
            try await runtime.reload()
            XCTFail("Reload changed the listener")
        } catch is HeadlessConfigError {}
        let after = await runtime.config
        XCTAssertEqual(after, config)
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

    func testWholeCredentialReplacementIncludingNestedFields() throws {
        for value in ["sk-abcdefgh", "SK-proj-XyZ_123-456", "Bearer abc.DEF+/==", "api_key='abc def'",
                      "Api-Key: abc", "user@example.com", "access_token=abc"] {
            XCTAssertTrue(HeadlessRedaction.containsSensitive(value))
            XCTAssertEqual(HeadlessRedaction.redact(text: value), "********")
        }
        XCTAssertEqual(HeadlessRedaction.redact(text: "sk-test_12345, Bearer abc.def"), "********, ********")
        let source = ["nested": [["SeT-CoOkie": "never-echo", "refresh_token": "never-echo",
                                  "currentTask": "never-echo", "message": "sk-never-echo"]]]
        let data = try JSONSerialization.data(withJSONObject: HeadlessRedaction.redact(source))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("never-echo"))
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

    func testReloadKeepsCommandLineAndExistingStream() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try #"{"pollInterval":60}"#.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let args = ["--config", file.path, "--host", "0.0.0.0", "--auth-token", "synthetic", "--demo"]
        let env = ["PACER_PORT": "12345"]
        let config = try HeadlessConfigLoader.load(arguments: args, environment: env)
        let runtime = HeadlessRuntime(config: config, startupArguments: args, environment: env)
        try await runtime.start()
        let events = EventRecorder()
        let id = await runtime.subscribe { events.record($0) }
        XCTAssertEqual(events.frames.filter { $0.name == "heartbeat" }.count, 1)
        try #"{"authToken":"","pollInterval":10,"enableDiagnostics":true}"#.write(to: file, atomically: true, encoding: .utf8)
        try await runtime.reload()
        let next = await runtime.config
        XCTAssertEqual(next.host, config.host)
        XCTAssertEqual(next.port, config.port)
        XCTAssertTrue(next.authToken == config.authToken)
        XCTAssertTrue(next.demo && next.enableDiagnostics)
        XCTAssertEqual(next.pollInterval, 10)
        try #"{"sample":true}"#.write(to: file, atomically: true, encoding: .utf8)
        do {
            try await runtime.reload()
            XCTFail("Mixed modes accepted")
        } catch is HeadlessConfigError {}
        let after = await runtime.config
        XCTAssertTrue(after == next)
        let other = await runtime.subscribe { _ in }
        XCTAssertEqual(events.frames.filter { $0.name == "heartbeat" }.count, 1)
        await runtime.refresh(forceEvents: false)
        XCTAssertGreaterThan(events.frames.filter { $0.name == "heartbeat" }.count, 1)
        await runtime.unsubscribe(other)
        await runtime.unsubscribe(id)
        await runtime.stop()
    }

    func testLiveMetadataExcludesFreeTextInRESTAndStream() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try HeadlessSampleHome.prepare(at: root)
        let index = root.appendingPathComponent(".codex/session_index.jsonl")
        let line = #"{"id":"\#(HeadlessSampleHome.threadID)","thread_name":"private prompt"}"#
        try (line + "\n").write(to: index, atomically: true, encoding: .utf8)
        let grok = #"{"bots":[{"name":"private name","role":"private prompt","status":"active","id":"private bot","currentTask":"private reply"}]}"#
        try grok.write(to: root.appendingPathComponent(".grokbot/pacer-status.json"), atomically: true, encoding: .utf8)
        let quota = #"{"capturedAt":"private stamp","windows":[{"id":"private label","resetsAt":"private date","usedPercent":25}]}"#
        try quota.write(to: root.appendingPathComponent("quota/codex.json"), atomically: true, encoding: .utf8)
        let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root, pollInterval: 60))
        try await runtime.start()
        let history = await runtime.history(provider: "codex", limit: 1, since: nil, until: nil)
        let activities = await runtime.activities(provider: nil, status: nil)
        let board = await runtime.grokBoard()
        let quotas = await runtime.quotas()
        XCTAssertEqual(history.runs.first?.title, "Run")
        XCTAssertFalse(activities.activities.isEmpty)
        XCTAssertNil(activities.activities.first?.title)
        XCTAssertEqual(board.bots.first?.status, "active")
        XCTAssertEqual(quotas.quotas.first?.windows.first?.usedPercent, 25)
        let events = EventRecorder()
        let id = await runtime.subscribe { events.record($0) }
        XCTAssertTrue(Set(events.frames.map(\.name)).isSuperset(of: ["activity.changed", "grok.changed", "quota.changed"]))
        let bodies = [HeadlessJSON.encode(history), HeadlessJSON.encode(activities), HeadlessJSON.encode(board), HeadlessJSON.encode(quotas)]
        for data in bodies + events.frames.map(\.payload) {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
        }
        let updated = #"{"buckets":[{"windows":[{"id":"private label","usedPercent":25},{"id":"day","usedPercent":5}]}]}"#
        try updated.write(to: root.appendingPathComponent("quota/codex.json"), atomically: true, encoding: .utf8)
        let changedBoard = grok.replacingOccurrences(of: #""bots":"#, with: #""updatedAt":"2024-01-01T00:00:00Z","bots":"#)
        try changedBoard.write(to: root.appendingPathComponent(".grokbot/pacer-status.json"), atomically: true, encoding: .utf8)
        await runtime.refresh(forceEvents: false)
        XCTAssertEqual(events.frames.filter { $0.name == "quota.changed" }.count, 2)
        XCTAssertEqual(events.frames.filter { $0.name == "grok.changed" }.count, 2)
        await runtime.unsubscribe(id)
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
        let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root, sample: true))
        try await runtime.start()
        let sample = await runtime.config.dataDirectory
        let sampleRoot = try XCTUnwrap(sample)
        XCTAssertNotEqual(sampleRoot, root)
        let all = await runtime.activities(provider: "codex", status: "running")
        XCTAssertTrue(all.available)
        XCTAssertEqual(all.activities.first?.id, "local:\(HeadlessSampleHome.threadID)")
        let grok = await runtime.grokBoard()
        XCTAssertEqual(grok.bots.first?.status, "active")
        let home = sampleRoot.appendingPathComponent(".codex")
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
        XCTAssertEqual(waiting.requests.first?.activityId, waiting.activities.first?.id)
        await runtime.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sampleRoot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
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
        try Data(repeating: 32, count: (256 << 10) + 1).write(to: home.appendingPathComponent("pacer-status.json"))
        XCTAssertNil(GrokBoard.read(home: home, files: files))
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [StreamEvent] = []

    func record(_ event: StreamEvent) {
        lock.lock()
        defer { lock.unlock() }
        events.append(event)
    }

    var frames: [StreamEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}
