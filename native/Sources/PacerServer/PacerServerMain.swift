import Foundation
import PacerHeadless
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import ucrt
#elseif canImport(Glibc)
import Glibc
#endif

@main
enum PacerServerMain {
    private static func fail(_ message: String, status: Int32) -> Never {
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        exit(status)
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") || arguments.contains("-h") {
            print("""
            pacer-server [--host 127.0.0.1] [--port 18420] [--config file] [--auth-token TOKEN]
                         [--providers codex,claude,deepseek,workbuddy,antigravity,grok]
                         [--enable-diagnostics] [--data-dir DIR] [--log-level info] [--demo] [--sample]
            """)
            return
        }
        let config: HeadlessConfig
        do {
            config = try HeadlessConfigLoader.load(arguments: arguments)
        } catch HeadlessConfigError.nonLoopbackWithoutAuth {
            fail("Refusing to listen on a non-loopback address without --auth-token or PACER_AUTH_TOKEN.", status: 2)
        } catch HeadlessConfigError.invalid(let message) {
            fail("Invalid configuration: \(message)", status: 2)
        } catch {
            fail("Invalid configuration.", status: 2)
        }
        let log = HeadlessLog(level: config.logLevel, format: config.logFormat, file: config.logFile, maxBytes: config.logMaxBytes)
        let runtime = HeadlessRuntime(config: config, log: log, startupArguments: arguments)
        do {
            try await runtime.start()
        } catch {
            log.error("start_failed", [:])
            exit(1)
        }
        guard let server = PacerHTTPServer(runtime: runtime, config: config) else {
            await runtime.stop()
            fail("Failed to bind server address.", status: 1)
        }
        log.info("listening", ["host": config.host, "port": String(server.boundPort)])
        let startup = "pacer-server listening on http://\(config.host):\(server.boundPort) mode=\(config.demo ? "demo" : config.sample ? "sample" : "live")\n"
        try? FileHandle.standardOutput.write(contentsOf: Data(startup.utf8))

        await server.run()
        await runtime.stop()
    }
}
