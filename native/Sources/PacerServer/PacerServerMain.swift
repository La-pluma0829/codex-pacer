import CPacerSockets
import Dispatch
import Foundation
import PacerHeadless
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import ucrt
#elseif canImport(Glibc)
import Glibc
#endif

private func output(_ message: String, end: String = "\n") {
    try? FileHandle.standardOutput.write(contentsOf: Data((message + end).utf8))
}

private func message(for error: Error) -> String {
    switch error {
    case HeadlessConfigError.nonLoopbackWithoutAuth:
        return "A non-loopback host requires a bearer token. Set PACER_AUTH_TOKEN or use token in the manager."
    case HeadlessConfigError.invalid(let reason):
        return "Invalid configuration: \(reason)"
    case let failure as PacerHTTPServer.StartError:
        return failure.message
    default:
        return "Invalid configuration. Check the file, permissions and JSON."
    }
}

@main
enum PacerServerMain {
    private static func fail(_ message: String, status: Int32) -> Never {
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        exit(status)
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") || arguments.contains("-h") {
            output("""
            pacer-server [--headless | --manage] [--host 127.0.0.1] [--port 18420] [--config file]
                         [--allow-external] [--auth-token TOKEN] [--live | --demo | --sample]
                         [--providers codex,claude,deepseek,workbuddy,antigravity,grok]
                         [--enable-diagnostics] [--data-dir DIR] [--log-level info]
            Default: start immediately. --manage waits for start. Use help in the manager.
            Non-loopback requires a bearer token and explicit consent. Use TLS for remote access.
            """)
            return
        }
        pacer_install_signals()
        let environment = ProcessInfo.processInfo.environment
        if arguments.contains("--manage") {
            guard !arguments.contains("--headless"), !arguments.contains("--allow-external"),
                  !arguments.contains("--auth-token") else {
                fail("Use --manage without --headless, --allow-external or --auth-token. Use token and external on inside the manager.", status: 2)
            }
            await ServerManager(arguments: arguments, environment: environment).run()
            return
        }
        do {
            let config = try HeadlessConfigLoader.load(arguments: arguments, environment: environment)
            let server = try await PacerHTTPServer.start(config: config, arguments: arguments, environment: environment)
            output("pacer-server listening on http://\(config.host):\(server.boundPort) mode=\(config.modeName)")
            await server.run()
        } catch {
            fail(message(for: error), status: error is PacerHTTPServer.StartError ? 1 : 2)
        }
    }
}

// One command at a time. Only the listener task runs concurrently.
private final class ServerManager {
    private let arguments: [String]
    private var environment: [String: String]
    private var overrides: [String: String] = [:]
    private var mode: String?
    private var external = false
    private var running: (server: PacerHTTPServer, task: Task<Void, Never>)?

    init(arguments: [String], environment: [String: String]) {
        self.arguments = arguments
        self.environment = environment
    }

    private var options: [String] {
        var result = arguments
        for (key, value) in overrides { result += ["--" + key, value] }
        if let mode {
            result.append("--live") // Reset inherited demo and sample flags first.
            if mode != "live" { result.append("--" + mode) }
        }
        return result
    }

    private func status() {
        do {
            let config = try running?.server.config ?? HeadlessConfigLoader.load(
                arguments: options, environment: environment, allowExternal: external)
            let port = running.map { Int($0.server.boundPort) } ?? config.port
            let state = running == nil ? "stopped" : "running"
            output("\(state) http://\(config.host):\(port) mode=\(config.modeName) auth=\(config.authToken == nil ? "off" : "on") external=\(external ? "on" : "off")")
        } catch {
            output("stopped external=\(external ? "on" : "off") \(message(for: error))")
        }
    }

    private func stop() async {
        running?.server.requestStop()
        await running?.task.value
        running = nil
    }

    // A blocked console/pipe read must not prevent signal shutdown. Start a
    // single read only after configuring echo, off the cooperative executor.
    private func input(_ prompt: String, secret: Bool = false) async -> String? {
        let hidden = secret && pacer_console_interactive()
        if hidden && !pacer_console_hide_input() {
            output("Cannot hide input. Use PACER_AUTH_TOKEN instead.")
            return nil
        }
        defer {
            if hidden {
                pacer_console_restore_input()
                output("")
            }
        }
        output(prompt, end: "")
        #if os(Linux)
        // A pending readLine holds glibc's stdin lock through process exit.
        // Finish the read itself before restoring echo and leaving the manager.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: Self.readLinuxLine())
            }
        }
        #else
        let (lines, writer) = AsyncStream<String>.makeStream()
        DispatchQueue.global().async {
            if let line = readLine() { writer.yield(line) }
            writer.finish()
        }
        let monitor = Task {
            while !pacer_stopping() && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            writer.finish()
        }
        defer { monitor.cancel() }
        var iterator = lines.makeAsyncIterator()
        return await iterator.next()
        #endif
    }

    #if os(Linux)
    private static func readLinuxLine() -> String? {
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var bytes: [UInt8] = []
        while !pacer_stopping() {
            let ready = Glibc.poll(&input, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return nil }
            // Leave subsequent commands in the pipe until their prompts.
            var byte: UInt8 = 0
            let count = Glibc.read(STDIN_FILENO, &byte, 1)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else {
                return count == 0 && !bytes.isEmpty ? String(decoding: bytes, as: UTF8.self) : nil
            }
            if byte == 10 {
                if bytes.last == 13 { bytes.removeLast() }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
        }
        return nil
    }
    #endif

    func run() async {
        output("Pacer Server | start, status, stop, help, exit")
        status()
        while !pacer_stopping(), let line = await input("pacer> "), !pacer_stopping() {
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard let command = parts.first else { continue }
            let value = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            if !value.isEmpty && ["start", "stop", "status", "exit", "quit"].contains(String(command)) {
                output("This command takes no arguments. Type help.")
                continue
            }
            switch command {
            case "exit", "quit":
                await stop()
                output("Goodbye")
                return
            case "help":
                output("""
                start | status | stop | exit | docs | openapi
                While stopped: config PATH | data-dir PATH | host IPv4 | port 0..65535
                mode live|demo|sample | token (prompt) | external on|off
                External HTTP needs a bearer token and a trusted TLS proxy.
                """)
            case "status": status()
            case "stop":
                await stop()
                status()
            case "docs", "openapi":
                let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
                let file = executable.deletingLastPathComponent()
                    .appendingPathComponent(command == "docs" ? "server-api.md" : "openapi.yaml")
                if let text = try? String(contentsOf: file, encoding: .utf8) { output(text) }
                else { output("Documentation unavailable. Use the packaged server.") }
            default:
                guard running == nil else { output("Already running. Stop first."); continue }
                switch command {
                case "start":
                    do {
                        let args = options
                        let config = try HeadlessConfigLoader.load(arguments: args, environment: environment,
                                                                   allowExternal: external)
                        let server = try await PacerHTTPServer.start(config: config, arguments: args, environment: environment)
                        running = (server, Task { await server.run() })
                        status()
                    } catch { output(message(for: error)) }
                    continue
                case "host":
                    guard HeadlessConfigLoader.isValidHost(value) else { output("Invalid host"); continue }
                    overrides["host"] = value
                case "port":
                    guard let port = UInt16(value) else { output("Invalid port"); continue }
                    overrides["port"] = String(port)
                case "config", "data-dir":
                    guard !value.isEmpty, !value.utf8.contains(0), !value.hasPrefix("--") else {
                        output("Invalid path"); continue
                    }
                    overrides[String(command)] = value
                case "mode":
                    guard ["live", "demo", "sample"].contains(value) else { output("Invalid mode"); continue }
                    mode = value
                case "external":
                    guard ["on", "off"].contains(value) else { output("Use external on or external off"); continue }
                    external = value == "on"
                case "token":
                    guard value.isEmpty else { output("Use token alone, then enter the secret."); continue }
                    guard let token = await input("Bearer token: ", secret: true) else { await stop(); return }
                    guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                        output("Invalid bearer token"); continue
                    }
                    environment["PACER_AUTH_TOKEN"] = token
                default:
                    output("Unknown command. Type help.")
                    continue
                }
                output("OK")
            }
        }
        await stop()
        output("Goodbye")
    }
}
