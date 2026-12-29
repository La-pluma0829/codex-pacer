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
                print("FAIL \(name): \((error as? CheckError)?.description ?? "unexpected error")")
            }
        }

        await check("defaults bind loopback 18420") {
            let config = try HeadlessConfigLoader.load(arguments: [], environment: [:])
            try expect(config.host == "127.0.0.1", "host")
            try expect(config.port == 18420, "port")
            try expect(config.authToken == nil, "token")
        }
        await check("non-loopback without token is rejected") {
            do {
                _ = try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0"], environment: [:])
                throw CheckError("expected rejection")
            } catch HeadlessConfigError.nonLoopbackWithoutAuth {
            }
        }
        await check("a missing token cannot swallow the demo flag") {
            do {
                let args = ["--host", "0.0.0.0", "--auth-token", "--demo"]
                _ = try HeadlessConfigLoader.load(arguments: args, environment: [:])
                throw CheckError("missing credential accepted")
            } catch is HeadlessConfigError {}
        }
        await check("non-loopback with token is accepted") {
            let config = try HeadlessConfigLoader.load(arguments: ["--host", "0.0.0.0", "--auth-token", "secret-token"], environment: [:])
            try expect(config.host == "0.0.0.0", "host")
            try expect(config.authToken == "secret-token", "token")
        }
        await check("external access requires both explicit consent and authentication") {
            let env = ["PACER_HOST": "0.0.0.0", "PACER_AUTH_TOKEN": "synthetic"]
            let host = ["--host", "0.0.0.0"]
            do {
                _ = try HeadlessConfigLoader.load(arguments: [], environment: env)
                throw CheckError("inherited listener accepted")
            } catch is HeadlessConfigError {}
            do {
                _ = try HeadlessConfigLoader.load(arguments: host, environment: env, allowExternal: false)
                throw CheckError("manager consent bypassed")
            } catch is HeadlessConfigError {}
            do {
                _ = try HeadlessConfigLoader.load(arguments: host, environment: [:], allowExternal: true)
                throw CheckError("unauthenticated listener accepted")
            } catch HeadlessConfigError.nonLoopbackWithoutAuth {}
            do {
                _ = try HeadlessConfigLoader.load(arguments: ["--manage"] + host, environment: env)
                throw CheckError("managed host implied consent")
            } catch is HeadlessConfigError {}
            let managed = try HeadlessConfigLoader.load(arguments: ["--manage", "--live"], environment: env,
                                                         allowExternal: true)
            try expect(managed.modeName == "live" && !managed.isLoopback, "manager opt-in")
            let config = try HeadlessConfigLoader.load(arguments: ["--headless", "--allow-external"], environment: env)
            try expect(config.host == "0.0.0.0" && config.authToken != nil, "authenticated opt-in")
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
        await check("whole credentials and nested sensitive fields are masked") {
            for value in ["sk-abcdefgh", "SK-proj-test_123", "Bearer a.b+/==", "apiKey='abc def'", "api-key: abc",
                          "access_token=abc", "user@example.com"] {
                try expect(HeadlessRedaction.containsSensitive(value), "detection")
                try expect(HeadlessRedaction.redact(text: value) == "********", "mask")
            }
            let object = ["nested": [["Set-Cookie": "hidden", "accessToken": "hidden", "prompt": "hidden", "text": "sk-hidden"]]]
            let data = try JSONSerialization.data(withJSONObject: HeadlessRedaction.redact(object))
            try expect(!String(decoding: data, as: UTF8.self).contains("hidden"), "nested fields")
        }
        await check("reload preserves command line, auth and live mode") {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try "{}".write(to: file, atomically: true, encoding: .utf8)
            let args = ["--config", file.path, "--host", "0.0.0.0", "--auth-token", "synthetic"]
            let env = ["PACER_PORT": "12345"]
            let config = try HeadlessConfigLoader.load(arguments: args, environment: env)
            let runtime = HeadlessRuntime(config: config, startupArguments: args, environment: env)
            try #"{"authToken":"","enableDiagnostics":true}"#.write(to: file, atomically: true, encoding: .utf8)
            try await runtime.reload()
            let next = await runtime.config
            try expect(next.host == config.host && next.port == config.port, "listener")
            try expect(next.authToken == config.authToken && next.enableDiagnostics, "authentication")
            try #"{"demo":true}"#.write(to: file, atomically: true, encoding: .utf8)
            do {
                try await runtime.reload()
                throw CheckError("accepted mode change")
            } catch is HeadlessConfigError {}
            let after = await runtime.config
            try expect(after == next, "failed reload must be atomic")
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
            let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root, sample: true))
            try await runtime.start()
            guard let sample = await runtime.config.dataDirectory, sample != root else { throw CheckError("sample isolation") }
            let all = await runtime.activities(provider: "codex", status: "running")
            try expect(all.available, "sample available")
            try expect(all.activities.first?.id == "local:\(HeadlessSampleHome.threadID)", "sample id")
            let grok = await runtime.grokBoard()
            try expect(grok.bots.first?.status == "active", "grok active")
            let home = sample.appendingPathComponent(".codex")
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
            try expect(waiting.requests.first?.activityId == waiting.activities.first?.id, "attention linkage")
            await runtime.stop()
            try expect(!FileManager.default.fileExists(atPath: sample.path), "sample cleanup")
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
        await check("live metadata omits private task text") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-grok-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try HeadlessSampleHome.prepare(at: root)
            let line = #"{"id":"\#(HeadlessSampleHome.threadID)","thread_name":"private prompt"}"#
            try (line + "\n").write(to: root.appendingPathComponent(".codex/session_index.jsonl"), atomically: true, encoding: .utf8)
            let grok = #"{"bots":[{"name":"private name","role":"private prompt","id":"private id","status":"active","currentTask":"private reply"}]}"#
            try grok.write(to: root.appendingPathComponent(".grokbot/pacer-status.json"), atomically: true, encoding: .utf8)
            let quota = #"{"capturedAt":"private stamp","windows":[{"id":"private label","resetsAt":"private date","usedPercent":25}]}"#
            try quota.write(to: root.appendingPathComponent("quota/codex.json"), atomically: true, encoding: .utf8)
            let runtime = HeadlessRuntime(config: HeadlessConfig(dataDirectory: root))
            try await runtime.start()
            let board = await runtime.grokBoard()
            let activities = await runtime.activities(provider: nil, status: nil)
            let history = await runtime.history(provider: "codex", limit: 1, since: nil, until: nil)
            let quotas = await runtime.quotas()
            let (stream, continuation) = AsyncStream<StreamEvent>.makeStream()
            let subscription = await runtime.subscribe { event in
                continuation.yield(event)
            }
            await runtime.unsubscribe(subscription)
            continuation.finish()
            var names = Set<String>()
            for await event in stream {
                names.insert(event.name)
                try expect(!String(decoding: event.payload, as: UTF8.self).contains("private"), "unexpected stream text")
            }
            try expect(names.isSuperset(of: ["activity.changed", "grok.changed", "quota.changed", "heartbeat"]), "initial snapshots")
            try expect(board.available && board.bots.first?.status == "active", "grok status")
            try expect(board.bots.first?.name == "Bot" && board.bots.first?.currentTask == "", "grok metadata")
            try expect(!activities.activities.isEmpty && activities.activities.first?.title == nil, "activity metadata")
            try expect(history.runs.first?.title == "Run", "history metadata")
            try expect(quotas.quotas.first?.windows.first?.usedPercent == 25, "quota")
            for data in [HeadlessJSON.encode(board), HeadlessJSON.encode(activities), HeadlessJSON.encode(history), HeadlessJSON.encode(quotas)] {
                try expect(!String(decoding: data, as: UTF8.self).contains("private"), "unexpected private text")
            }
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
