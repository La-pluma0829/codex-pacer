import CPacerSockets
import Dispatch
import Foundation
import PacerHeadless

final class PacerHTTPServer: @unchecked Sendable {
    private let runtime: HeadlessRuntime
    let config: HeadlessConfig
    private let listener: UInt
    let boundPort: UInt16

    private let io = DispatchQueue(label: "pacer.server.io", attributes: .concurrent)
    private let workers = DispatchGroup()
    private let streamSlots = DispatchSemaphore(value: 16)
    private let lock = NSLock()
    private var clients: [UInt: Task<Void, Never>] = [:]
    private var stopRequested = false

    private init?(runtime: HeadlessRuntime, config: HeadlessConfig) {
        var fd: UInt = 0
        guard var port = UInt16(exactly: config.port), !config.host.utf8.contains(0),
              config.host.withCString({ pacer_listen($0, &port, &fd) }) else { return nil }
        self.listener = fd
        self.boundPort = port
        self.runtime = runtime
        // Listener address, authorization and CORS stay fixed until restart.
        self.config = config
    }

    enum StartError: Error {
        case runtime, bind

        var message: String {
            switch self {
            case .runtime: return "Cannot start monitoring. Check the data directory and permissions."
            case .bind: return "Cannot listen. The port may be in use or the host unavailable. Try host 127.0.0.1 and port 0."
            }
        }
    }

    static func start(config: HeadlessConfig, arguments: [String], environment: [String: String]) async throws -> PacerHTTPServer {
        let log = HeadlessLog(level: config.logLevel, format: config.logFormat, file: config.logFile, maxBytes: config.logMaxBytes)
        let runtime = HeadlessRuntime(config: config, log: log, startupArguments: arguments, environment: environment)
        do {
            try await runtime.start()
        } catch {
            log.error("start_failed", [:])
            await runtime.stop()
            throw StartError.runtime
        }
        guard let server = PacerHTTPServer(runtime: runtime, config: config) else {
            await runtime.stop()
            throw StartError.bind
        }
        log.info("listening", ["host": config.host, "port": String(server.boundPort)])
        return server
    }

    // Stop only this listener. A subsequent start owns a fresh server and runtime.
    func requestStop() {
        lock.withLock { stopRequested = true }
    }

    fileprivate var stopping: Bool {
        pacer_stopping() || lock.withLock { stopRequested }
    }

    // Blocking waits run outside Swift's cooperative executor. Each admitted
    // client owns one descriptor until all its I/O and unsubscribe work ends.
    private func blocking<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: operation()) }
        }
    }

    func run() async {
        await blocking { self.acceptLoop() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workers.notify(queue: io) { continuation.resume() }
        }
        pacer_cleanup()
        await runtime.stop()
    }

    private func acceptLoop() {
        while !stopping {
            var fd: UInt = 0
            let result = pacer_accept(listener, &fd)
            if result < 0 { Thread.sleep(forTimeInterval: 0.05) }
            guard result > 0 else { continue }
            let client = fd
            lock.withLock {
                guard clients.count < 32 else {
                    pacer_close(client)
                    return
                }
                workers.enter()
                clients[client] = Task {
                    await self.handle(client)
                    self.lock.withLock {
                        self.clients.removeValue(forKey: client)
                        pacer_close(client)
                    }
                    self.workers.leave()
                }
            }
        }
        pacer_close(listener)
        // Wake blocked readers and writers. Only their owning workers close
        // the descriptors, avoiding races with descriptor reuse.
        lock.withLock {
            for (client, worker) in clients {
                worker.cancel() // LocalRunHistory checks cancellation between files and records.
                pacer_shutdown(client)
            }
        }
    }

    private func handle(_ client: UInt) async {
        let request: HTTPRequest
        switch await blocking({ SocketSupport.readRequest(client) }) {
        case .request(let parsed): request = parsed
        case .disconnected: return
        case .invalid:
            let error = APIEnvelope<HealthDTO>.failure(APIErrorBody(code: "bad_request", message: "Invalid HTTP request"))
            let response = HTTPResponse(status: 400, headers: ["Content-Type": "application/json"], body: HeadlessJSON.encode(error))
            await send(response, to: client)
            return
        }
        let response: HTTPResponse
        if request.method == "OPTIONS" {
            response = HTTPResponse(status: 204, headers: corsHeaders(request), body: Data())
        } else if let token = config.authToken, request.authorization != "Bearer \(token)" {
            var denied = fail(401, "unauthorized", "Bearer token required", request: request)
            denied.headers["WWW-Authenticate"] = "Bearer"
            response = denied
        } else if request.path == "/v1/stream" {
            guard request.method == "GET" else {
                await send(fail(405, "method_not_allowed", "Use GET for streams", request: request), to: client)
                return
            }
            guard streamSlots.wait(timeout: .now()) == .success else {
                await send(fail(503, "busy", "Stream limit reached", request: request), to: client)
                return
            }
            defer { streamSlots.signal() }
            await serveStream(client, request: request)
            return
        } else {
            response = await route(request)
        }
        await send(response, to: client)
    }

    private func send(_ response: HTTPResponse, to client: UInt) async {
        _ = await blocking { SocketSupport.write(client, response.serialize()) }
    }

    private static func timestamp(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if text.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
        return formatter.date(from: text)
    }

    private func corsHeaders(_ request: HTTPRequest) -> [String: String] {
        var headers = ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"]
        if let origin = request.origin, config.corsOrigins.contains(origin) || config.corsOrigins.contains("*") {
            headers["Access-Control-Allow-Origin"] = origin
            headers["Access-Control-Allow-Headers"] = "Authorization, Content-Type"
            headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
        }
        return headers
    }

    private func json<T: Encodable>(_ status: Int, _ value: T, request: HTTPRequest) -> HTTPResponse {
        HTTPResponse(status: status, headers: corsHeaders(request), body: HeadlessJSON.encode(value))
    }

    private func fail(_ status: Int, _ code: String, _ message: String, request: HTTPRequest) -> HTTPResponse {
        json(status, APIEnvelope<HealthDTO>.failure(APIErrorBody(code: code, message: message)), request: request)
    }

    private func route(_ request: HTTPRequest) async -> HTTPResponse {
        switch (request.method, request.path) {
        case ("GET", "/v1/health"):
            return json(200, APIEnvelope.success(await runtime.health()), request: request)
        case ("GET", "/v1/meta"):
            return json(200, APIEnvelope.success(await runtime.meta(bind: "\(config.host):\(boundPort)")), request: request)
        case ("GET", "/v1/providers"):
            return json(200, APIEnvelope.success(await runtime.providers()), request: request)
        case ("GET", "/v1/activities"):
            let value = await runtime.activities(provider: request.query["provider"], status: request.query["status"])
            return json(200, APIEnvelope.success(value), request: request)
        case ("GET", "/v1/quotas"):
            return json(200, APIEnvelope.success(await runtime.quotas()), request: request)
        case ("GET", "/v1/history"):
            let since = request.query["since"].flatMap(Self.timestamp)
            let until = request.query["until"].flatMap(Self.timestamp)
            guard let limit = Int(request.query["limit"] ?? "50"), (1...512).contains(limit),
                  request.query["since"] == nil || since != nil,
                  request.query["until"] == nil || until != nil else {
                return fail(400, "invalid_filter", "Invalid history filter", request: request)
            }
            return json(200, APIEnvelope.success(await runtime.history(provider: request.query["provider"], limit: limit, since: since, until: until)), request: request)
        case ("GET", "/v1/grok/board"):
            return json(200, APIEnvelope.success(await runtime.grokBoard()), request: request)
        case ("GET", "/v1/diagnostics/codex"):
            let value = await runtime.diagnostics()
            if !value.enabled {
                return json(403, APIEnvelope<DiagnosticsDTO>.failure(APIErrorBody(code: "diagnostics_disabled", message: "Diagnostics are disabled")), request: request)
            }
            return json(200, APIEnvelope.success(value), request: request)
        case ("GET", "/v1/config"):
            let object = (await runtime.config).redactedDictionary()
            let data = (try? JSONSerialization.data(withJSONObject: ["ok": true, "data": object], options: [.sortedKeys])) ?? Data()
            return HTTPResponse(status: 200, headers: corsHeaders(request), body: data)
        case ("POST", "/v1/config/reload"):
            do {
                try await runtime.reload()
                return json(200, APIEnvelope.success(await runtime.health()), request: request)
            } catch {
                return fail(400, "reload_failed", "Configuration reload failed", request: request)
            }
        case ("POST", "/v1/applications/open"), ("POST", "/v1/notifications"):
            return fail(501, "unsupported", "This capability is not available in the headless daemon", request: request)
        default:
            if request.method == "GET", request.path.hasPrefix("/v1/activities/") {
                let id = String(request.path.dropFirst("/v1/activities/".count)).removingPercentEncoding ?? ""
                if let activity = await runtime.activity(id: id) {
                    return json(200, APIEnvelope.success(activity), request: request)
                }
                return fail(404, "not_found", "Activity not found", request: request)
            }
            return fail(404, "not_found", "Unknown path", request: request)
        }
    }

    private func serveStream(_ client: UInt, request: HTTPRequest) async {
        var headers = corsHeaders(request)
        headers["Content-Type"] = "text/event-stream"
        headers["Connection"] = "close"
        let head = "HTTP/1.1 200 OK\r\n" + headers.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        guard await blocking({ SocketSupport.write(client, Data(head.utf8)) }) else { return }
        let buffer = StreamBuffer()
        let id = await runtime.subscribe { buffer.enqueue($0) }
        await blocking { buffer.drain(to: client, server: self) }
        await runtime.unsubscribe(id)
    }
}

// The runtime actor only enqueues. A stalled subscriber cannot delay polling,
// REST responses or other subscribers. Disconnect on overflow or write timeout.
private final class StreamBuffer: @unchecked Sendable {
    private let condition = NSCondition()
    private var pending: [StreamEvent] = []
    private var bytes = 0
    private var overflow = false

    func enqueue(_ event: StreamEvent) {
        condition.lock()
        defer { condition.signal(); condition.unlock() }
        guard !overflow, pending.count < 16, event.payload.count <= 2_097_152 - bytes else {
            overflow = true
            return
        }
        pending.append(event)
        bytes += event.payload.count
    }

    func drain(to client: UInt, server: PacerHTTPServer) {
        while !server.stopping, !pacer_stream_ended(client) {
            condition.lock()
            if pending.isEmpty && !overflow { _ = condition.wait(until: Date().addingTimeInterval(0.25)) }
            if overflow { condition.unlock(); return }
            let event = pending.isEmpty ? nil : pending.removeFirst()
            bytes -= event?.payload.count ?? 0
            condition.unlock()
            guard let event else { continue }
            let frame = Data("event: \(event.name)\ndata: ".utf8) + event.payload + Data("\n\n".utf8)
            guard SocketSupport.write(client, frame) else { return }
        }
    }
}
