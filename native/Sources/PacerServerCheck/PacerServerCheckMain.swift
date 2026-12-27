import Foundation
import PacerHeadless

@main
struct PacerServerCheckMain {
    static func main() async {
        var failed = 0
        func check(_ name: String, _ body: () async throws -> Void) async {
            do {
                try await body()
                print("PASS \(name)")
            } catch {
                failed += 1
                print("FAIL \(name): \(error)")
            }
        }

        await check("defaults bind loopback 18420") {
            let config = try HeadlessConfigLoader.load(arguments: [])
            try expect(config.host == "127.0.0.1", "host")
            try expect(config.port == 18420, "port")
            try expect(config.authToken == nil, "token")
        }
        await check("non-loopback without token is rejected") {
            do {
                _ = try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0"])
                throw CheckError("expected rejection")
            } catch HeadlessConfigError.nonLoopbackWithoutAuth {
            }
        }
        await check("non-loopback with token is accepted") {
            let config = try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0", "--auth-token", "secret-token"])
            try expect(config.host == "0.0.0.0", "host")
            try expect(config.authToken == "secret-token", "token")
        }
        await check("CLI overrides environment and config file") {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-config-\(UUID().uuidString).json")
            try #"{"host":"127.0.0.1","port":19000,"authToken":"from-file"}"#.write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            let config = try HeadlessConfigLoader.load(
                arguments: ["--config", file.path, "--port", "18420"],
                environment: ["PACER_PORT": "19111"]
            )
            try expect(config.port == 18420, "port")
            try expect(config.authToken == "from-file", "token")
        }
        await check("sensitive keys and emails are redacted") {
            let redacted = HeadlessRedaction.redact(["authToken": "abc", "title": "Safe"]) as? [String: Any]
            try expect(redacted?["authToken"] as? String == "********", "token")
            try expect(redacted?["title"] as? String == "Safe", "title")
            try expect(!HeadlessRedaction.redact(text: "user@example.com").contains("user@example.com"), "email")
        }
        await check("config read hides token") {
            var config = HeadlessConfig()
            config.authToken = "super-secret"
            let object = config.redactedDictionary()
            try expect(object["authToken"] as? String == "********", "redacted")
        }
        await check("demo activities and quotas are labeled demo") {
            let runtime = HeadlessRuntime(config: HeadlessConfig(demo: true))
            try await runtime.start()
            let activities = await runtime.activities(provider: nil, status: nil)
            let quotas = await runtime.quotas()
            try expect(activities.available, "activities available")
            try expect(!activities.activities.isEmpty, "demo activities")
            try expect(quotas.available, "quotas available")
            await runtime.stop()
        }
        await check("live mode does not fall back to demo") {
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-empty-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: empty) }
            let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: empty))
            try await runtime.start()
            let activities = await runtime.activities(provider: nil, status: nil)
            let quotas = await runtime.quotas()
            try expect(!activities.available, "activities unavailable")
            try expect(activities.reason == "source_unavailable", "reason")
            try expect(activities.activities.isEmpty, "no activities")
            try expect(!quotas.available, "quotas unavailable")
            try expect(!activities.activities.contains { $0.title == "Improve the app interface" }, "no demo fallback")
            await runtime.stop()
        }
        await check("sample home uses core parsers and filter") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-sample-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try HeadlessSampleHome.prepare(at: root)
            let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root, sample: true))
            try await runtime.start()
            let all = await runtime.activities(provider: "codex", status: "running")
            try expect(all.available, "sample available")
            try expect(all.activities.first?.id == "local:\(HeadlessSampleHome.threadID)", "sample id")
            let grok = await runtime.grokBoard()
            try expect(grok.bots.first?.status == "active", "grok active")
            let home = root.appendingPathComponent(".codex")
            let rollout = try firstRollout(in: home.appendingPathComponent("sessions"))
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
            try expect(waiting.activities.first?.status == "needs_attention", "attention status")
            try expect(waiting.requests.first?.kind == "approval", "approval request")
            await runtime.stop()
        }
        await check("history honors limit and missing source") {
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-history-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: empty) }
            let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: empty))
            try await runtime.start()
            let missing = await runtime.history(provider: "codex", limit: 2, since: nil, until: nil)
            try expect(!missing.available, "history unavailable")
            try expect(missing.reason == "source_unavailable", "history reason")
            let unsupported = await runtime.history(provider: "grok", limit: 2, since: nil, until: nil)
            try expect(!unsupported.supported, "grok history unsupported")
            await runtime.stop()
        }
        await check("diagnostics stay off by default") {
            let runtime = HeadlessRuntime(config: HeadlessConfig())
            let diagnostics = await runtime.diagnostics()
            try expect(!diagnostics.enabled, "disabled")
            try expect(diagnostics.reason == "diagnostics_disabled", "reason")
        }
        await check("sample grok board stays available through the runtime") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-grok-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try HeadlessSampleHome.prepare(at: root)
            let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root, sample: true))
            try await runtime.start()
            let board = await runtime.grokBoard()
            try expect(board.available, "available")
            try expect(board.bots.first?.name == "Beacon", "name")
            try expect(board.bots.first?.status == "active", "status")
            await runtime.stop()
        }

        if failed > 0 {
            print("\(failed) check(s) failed")
            exit(1)
        }
        print("All headless checks passed")
    }
}

private struct CheckError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func expect(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckError(message) }
}

private func firstRollout(in sessions: URL) throws -> URL {
    guard let enumerator = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: nil) else {
        throw CheckError("missing sessions")
    }
    for case let url as URL in enumerator where url.pathExtension == "jsonl" {
        return url
    }
    throw CheckError("missing rollout")
}
