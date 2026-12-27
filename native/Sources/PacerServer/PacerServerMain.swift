import Foundation
import PacerHeadless
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@main
enum PacerServerMain {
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
            fputs("Refusing to listen on a non-loopback address without --auth-token or PACER_AUTH_TOKEN.\n", stderr)
            exit(2)
        } catch HeadlessConfigError.invalid(let message) {
            fputs("Invalid configuration: \(message)\n", stderr)
            exit(2)
        } catch {
            fputs("Invalid configuration.\n", stderr)
            exit(2)
        }
        let log = HeadlessLog(level: config.logLevel, format: config.logFormat, file: config.logFile, maxBytes: config.logMaxBytes)
        let runtime = HeadlessRuntime(config: config, log: log)
        do {
            try await runtime.start()
        } catch {
            log.error("start_failed", [:])
            exit(1)
        }
        let server = PacerHTTPServer(runtime: runtime, config: config, log: log)
        do {
            try server.start()
        } catch {
            fputs("Failed to bind \(config.host):\(config.port)\n", stderr)
            exit(1)
        }
        print("pacer-server listening on http://\(config.host):\(server.boundPort) mode=\(config.demo ? "demo" : config.sample ? "sample" : "live")")
        fflush(stdout)

        // Keep signal delivery off the main queue: async main parks on a semaphore,
        // so a main-queue handler would never run after SIGINT/SIGTERM.
        let signalQueue = DispatchQueue(label: "pacer.server.signals")
        let signals = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        #if !os(Windows)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        #endif
        let shutdown: @Sendable () -> Void = {
            server.stop()
            Task { await runtime.stop() }
            exit(0)
        }
        signals.setEventHandler(handler: shutdown)
        term.setEventHandler(handler: shutdown)
        signals.resume()
        term.resume()
        let keepAlive = DispatchSemaphore(value: 0)
        keepAlive.wait()
    }
}
