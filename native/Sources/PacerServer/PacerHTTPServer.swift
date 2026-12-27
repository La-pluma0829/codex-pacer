import Foundation
import PacerHeadless
import PacerCore

public final class PacerHTTPServer: @unchecked Sendable {
    private let runtime: HeadlessRuntime
    private var config: HeadlessConfig
    private let log: HeadlessLog
    private var serverFD: Int32 = -1
    private var running = false
    public private(set) var boundPort: Int = 0

    public init(runtime: HeadlessRuntime, config: HeadlessConfig, log: HeadlessLog) {
        self.runtime = runtime
        self.config = config
        self.log = log
    }

    public func start() throws {
        serverFD = try SocketSupport.listen(host: config.host, port: config.port)
        boundPort = SocketSupport.boundPort(serverFD)
        running = true
        log.info("listening", ["host": config.host, "port": String(boundPort)])
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "pacer-server-accept"
        thread.start()
    }

    public func stop() {
        running = false
        if serverFD >= 0 { SocketSupport.closeSocket(serverFD) }
        serverFD = -1
    }

    public func update(config: HeadlessConfig) { self.config = config }

    private func acceptLoop() {
        while running {
            guard let client = SocketSupport.accept(serverFD) else { continue }
            let worker = Thread { [weak self] in self?.handle(client) }
            worker.name = "pacer-server-client"
            worker.start()
        }
    }

    private func handle(_ client: Int32) {
        defer { SocketSupport.closeSocket(client) }
        var buffer = Data()
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            guard let chunk = SocketSupport.read(client, max: 4096) else { return }
            buffer.append(chunk)
            if buffer.count > 64 * 1024 { return }
        }
        guard let request = HTTPRequest.parse(buffer) else { return }
        if request.path == "/v1/stream" {
            serveStream(client, request: request)
            return
        }
        let response = respond(request)
        SocketSupport.write(client, response.serialize())
        log.info("request", ["method": request.method, "path": request.path, "status": String(response.status)])
    }

    private func authorized(_ request: HTTPRequest) -> Bool {
        guard let token = config.authToken, !token.isEmpty else { return true }
        if request.authorization == "Bearer \(token)" { return true }
        if request.query["access_token"] == token { return true }
        return false
    }

    private func corsHeaders(_ request: HTTPRequest) -> [String: String] {
        var headers = ["Content-Type": "application/json; charset=utf-8"]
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

    private func respond(_ request: HTTPRequest) -> HTTPResponse {
        if request.method == "OPTIONS" {
            return HTTPResponse(status: 204, headers: corsHeaders(request), body: Data())
        }
        if !authorized(request) {
            return fail(401, "unauthorized", "Bearer token required", request: request)
        }
        let semaphore = DispatchSemaphore(value: 0)
        var response = fail(500, "internal", "no response", request: request)
        Task {
            response = await self.route(request)
            semaphore.signal()
        }
        semaphore.wait()
        return response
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
            let limit = Int(request.query["limit"] ?? "50") ?? 50
            let since = request.query["since"].flatMap { ISO8601DateFormatter().date(from: $0) }
            let until = request.query["until"].flatMap { ISO8601DateFormatter().date(from: $0) }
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
            let object = await runtime.redactedConfig()
            let data = (try? JSONSerialization.data(withJSONObject: ["ok": true, "data": object], options: [.sortedKeys])) ?? Data()
            return HTTPResponse(status: 200, headers: corsHeaders(request), body: data)
        case ("POST", "/v1/config/reload"):
            do {
                try await runtime.reload()
                let next = await runtime.config
                update(config: next)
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

    private func serveStream(_ client: Int32, request: HTTPRequest) {
        if !authorized(request) {
            SocketSupport.write(client, fail(401, "unauthorized", "Bearer token required", request: request).serialize())
            return
        }
        var headers = corsHeaders(request)
        headers["Content-Type"] = "text/event-stream"
        headers["Cache-Control"] = "no-cache"
        headers["Connection"] = "keep-alive"
        headers.removeValue(forKey: "Content-Length")
        var head = "HTTP/1.1 200 OK\r\n"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"
        SocketSupport.write(client, Data(head.utf8))
        let semaphore = DispatchSemaphore(value: 0)
        var subscription: UUID?
        Task {
            subscription = await runtime.subscribe { event in
                var frame = "event: \(event.name)\n"
                if let payload = String(data: event.payload, encoding: .utf8) {
                    frame += "data: \(payload)\n\n"
                    SocketSupport.write(client, Data(frame.utf8))
                }
            }
            await runtime.refresh(forceEvents: true)
        }
        // Keep the socket open until the client disconnects or the process stops.
        while running {
            if SocketSupport.read(client, max: 1) == nil { break }
        }
        if let subscription {
            Task { await runtime.unsubscribe(subscription); semaphore.signal() }
            semaphore.wait()
        }
    }
}
