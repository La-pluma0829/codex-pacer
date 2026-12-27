import Foundation
import PacerCore

public actor HeadlessRuntime {
    public private(set) var config: HeadlessConfig
    private let collector = HeadlessCollector()
    private let startedAt = Date()
    private var observation: HeadlessObservation
    private var listeners: [UUID: @Sendable (StreamEvent) -> Void] = [:]
    private var pollTask: Task<Void, Never>?
    private var sampleRoot: URL?
    private let log: HeadlessLog

    public init(config: HeadlessConfig, log: HeadlessLog = HeadlessLog()) {
        self.config = config
        self.log = log
        self.observation = HeadlessObservation(
            activities: ActivitiesDTO(available: false, reason: "starting", activities: [], requests: []),
            quotas: QuotasDTO(available: false, reason: "starting", quotas: []),
            grok: GrokBoardDTO(available: false, supported: true, reason: "starting", updatedAt: nil, partial: false, bots: [], latestOperation: nil),
            providers: [],
            fingerprint: ""
        )
    }

    public func start() async throws {
        if config.sample {
            let root = config.dataDirectory ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("pacer-server-sample", isDirectory: true)
            try HeadlessSampleHome.prepare(at: root)
            sampleRoot = root
            config.dataDirectory = root
            log.info("sample_home_ready", ["mode": "sample"])
        }
        await refresh(forceEvents: true)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = await self?.config.pollInterval ?? 1
                try? await Task.sleep(nanoseconds: UInt64(max(0.2, interval) * 1_000_000_000))
                await self?.refresh(forceEvents: false)
            }
        }
    }

    public func stop() async {
        pollTask?.cancel()
        pollTask = nil
        await collector.stop()
    }

    public func reload(arguments: [String] = [], environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        var next = try HeadlessConfigLoader.load(arguments: arguments, environment: environment)
        if config.sample { next.sample = true; next.dataDirectory = sampleRoot ?? config.dataDirectory }
        if config.demo { next.demo = true }
        config = next
        log.info("config_reloaded", ["authEnabled": config.authToken == nil ? "false" : "true"])
    }

    public func subscribe(_ listener: @escaping @Sendable (StreamEvent) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    public func unsubscribe(_ id: UUID) { listeners.removeValue(forKey: id) }

    public func health() -> HealthDTO {
        HealthDTO(status: "ok", mode: modeName, uptimeSeconds: Date().timeIntervalSince(startedAt))
    }

    public func meta(bind: String) -> MetaDTO {
        MetaDTO(name: "pacer-server", version: "1.0.0", apiVersion: "v1", mode: modeName,
                observer: "passive-readonly", bind: bind,
                capabilities: [
                    "sse": true, "demo": config.demo, "sample": config.sample,
                    "diagnostics": config.enableDiagnostics, "openApplication": false, "notifications": false
                ])
    }

    public func providers() -> [ProviderDTO] { observation.providers }

    public func activities(provider: String?, status: String?) -> ActivitiesDTO {
        var value = observation.activities
        if let provider { value.activities = value.activities.filter { $0.provider == provider } }
        if let status { value.activities = value.activities.filter { $0.status == status || $0.phase == status } }
        if let provider { value.requests = value.requests.filter { $0.provider == provider } }
        return value
    }

    public func activity(id: String) -> ActivityDTO? {
        observation.activities.activities.first { $0.id == id }
    }

    public func quotas() -> QuotasDTO { observation.quotas }

    public func grokBoard() -> GrokBoardDTO { observation.grok }

    public func history(provider: String?, limit: Int, since: Date?, until: Date?) -> HistoryDTO {
        let id = provider ?? "codex"
        guard ["codex", "deepseek"].contains(id) else {
            return HistoryDTO(available: false, supported: false, reason: "unsupported", partial: false, provider: id, runs: [])
        }
        if config.demo {
            let now = Date()
            return HistoryDTO(available: true, supported: true, reason: nil, partial: false, provider: id, runs: [
                HistoryRunDTO(title: "Demo history run", start: HeadlessJSON.stamp(now.addingTimeInterval(-600)) ?? "",
                              end: HeadlessJSON.stamp(now.addingTimeInterval(-60)) ?? "", finished: true,
                              inputTokens: 1200, cachedTokens: 200, outputTokens: 400, totalTokens: 1600)
            ])
        }
        let homes = HeadlessHomes.resolve(config: config)
        let home = id == "deepseek" ? homes.deepseek : homes.codex
        let files = HeadlessFileSystem()
        guard files.metadata(home)?.isDirectory == true else {
            return HistoryDTO(available: false, supported: true, reason: "source_unavailable", partial: false, provider: id, runs: [])
        }
        let scan = LocalRunHistory.read(home: home, files: files, prices: id == "deepseek" ? HistoryPrices() : nil,
                                        maximum: min(512, max(1, limit)))
        let runs = scan.runs.filter { run in
            if let since, run.end < since { return false }
            if let until, run.start > until { return false }
            return true
        }.prefix(max(1, min(limit, 512))).map { run in
            HistoryRunDTO(title: HeadlessRedaction.redact(text: run.title),
                          start: HeadlessJSON.stamp(run.start) ?? "",
                          end: HeadlessJSON.stamp(run.end) ?? "",
                          finished: run.finished,
                          inputTokens: run.tokens?.input, cachedTokens: run.tokens?.cached,
                          outputTokens: run.tokens?.output, totalTokens: run.tokens?.total)
        }
        return HistoryDTO(available: true, supported: true, reason: nil, partial: scan.partial, provider: id, runs: Array(runs))
    }

    public func diagnostics() -> DiagnosticsDTO {
        guard config.enableDiagnostics else {
            return DiagnosticsDTO(enabled: false, supported: true, available: false, reason: "diagnostics_disabled",
                                  retryingThreads: 0, probe: nil)
        }
        if config.demo {
            return DiagnosticsDTO(enabled: true, supported: true, available: true, reason: nil, retryingThreads: 0, probe: "skipped_demo")
        }
        let homes = HeadlessHomes.resolve(config: config)
        let threads = observation.activities.activities.filter { $0.provider == "codex" }.compactMap { activity -> String? in
            activity.id.split(separator: ":").last.map(String.init)
        }
        let retries = HeadlessDiagnostics.retrying(home: homes.codex, threadIDs: threads, now: Date())
        return DiagnosticsDTO(enabled: true, supported: true, available: true, reason: nil,
                              retryingThreads: retries.count, probe: "sqlite_readonly")
    }

    public func redactedConfig() -> [String: Any] { config.redactedDictionary() }

    public var modeName: String {
        if config.demo { return "demo" }
        if config.sample { return "sample" }
        return "live"
    }

    public func refresh(forceEvents: Bool) async {
        let homes = HeadlessHomes.resolve(config: config)
        let providers = Set(config.providers)
        let next = await collector.refresh(homes: homes, providers: providers, demo: config.demo, now: Date())
        let previous = observation
        observation = next
        if forceEvents || previous.fingerprint != next.fingerprint {
            emitChanges(from: previous, to: next)
        }
        emit(name: "heartbeat", payload: ["at": HeadlessJSON.stamp(Date()) ?? "", "mode": modeName])
    }

    private func emitChanges(from previous: HeadlessObservation, to next: HeadlessObservation) {
        if previous.activities != next.activities || previous.fingerprint.isEmpty {
            emitEncodable(name: "activity.changed", value: APIEnvelope.success(next.activities))
        }
        if previous.activities.requests != next.activities.requests || next.activities.requests.contains(where: { _ in true }) && previous.fingerprint.isEmpty {
            if !next.activities.requests.isEmpty {
                emitEncodable(name: "attention.needed", value: APIEnvelope.success(next.activities.requests))
            }
        }
        if previous.quotas.available != next.quotas.available || previous.quotas.quotas.map(\.capturedAt) != next.quotas.quotas.map(\.capturedAt) || previous.fingerprint.isEmpty {
            emitEncodable(name: "quota.changed", value: APIEnvelope.success(next.quotas))
        }
        if previous.grok.bots != next.grok.bots || previous.fingerprint.isEmpty {
            emitEncodable(name: "grok.changed", value: APIEnvelope.success(next.grok))
        }
    }

    private func emitEncodable<T: Encodable>(name: String, value: T) {
        let data = HeadlessJSON.encode(value)
        if let text = String(data: data, encoding: .utf8), HeadlessRedaction.containsSensitive(text) {
            log.error("blocked_sensitive_event", ["event": name])
            return
        }
        emit(name: name, payloadData: data)
    }

    private func emit(name: String, payload: [String: String]) {
        emitEncodable(name: name, value: APIEnvelope.success(payload))
    }

    private func emit(name: String, payloadData: Data) {
        let event = StreamEvent(name: name, payload: payloadData)
        for listener in listeners.values { listener(event) }
    }
}

public struct HeadlessLog: Sendable {
    public var level: String
    public var format: String
    public var file: URL?
    public var maxBytes: Int

    public init(level: String = "info", format: String = "text", file: URL? = nil, maxBytes: Int = 1_048_576) {
        self.level = level
        self.format = format
        self.file = file
        self.maxBytes = maxBytes
    }

    public func info(_ event: String, _ fields: [String: String] = [:]) { write("info", event, fields) }
    public func error(_ event: String, _ fields: [String: String] = [:]) { write("error", event, fields) }
    public func debug(_ event: String, _ fields: [String: String] = [:]) {
        if level == "debug" { write("debug", event, fields) }
    }

    private func write(_ level: String, _ event: String, _ fields: [String: String]) {
        var safe = fields.mapValues { HeadlessRedaction.redact(text: $0) }
        safe["event"] = event
        safe["level"] = level
        let line: String
        if format == "json" {
            let data = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys])) ?? Data()
            line = String(decoding: data, as: UTF8.self)
        } else {
            line = ([level, event] + safe.filter { $0.key != "event" && $0.key != "level" }.map { "\($0.key)=\($0.value)" }).joined(separator: " ")
        }
        if HeadlessRedaction.containsSensitive(line) { return }
        fputs(line + "\n", stderr)
        if let file {
            rotateIfNeeded(file)
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data((line + "\n").utf8))
            } else {
                try? (line + "\n").write(to: file, atomically: true, encoding: .utf8)
            }
        }
    }

    private func rotateIfNeeded(_ file: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size >= maxBytes else { return }
        let rotated = file.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: rotated)
        try? FileManager.default.moveItem(at: file, to: rotated)
    }
}
