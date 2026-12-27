import Foundation
import PacerCore

public actor HeadlessRuntime {
    public private(set) var config: HeadlessConfig
    private let collector = HeadlessCollector()
    private let historyReader = HistoryReader()

    // Serialize expensive scans independently of polling, health and stream delivery.
    private actor HistoryReader {
        func read(home: URL, deepseek: Bool, maximum: Int) -> LocalRunHistory {
            LocalRunHistory.read(home: home, files: HeadlessFileSystem(),
                                 prices: deepseek ? HistoryPrices() : nil, maximum: maximum)
        }
    }
    private let startedAt = Date()
    private var observation: HeadlessObservation
    private var listeners: [UUID: @Sendable (StreamEvent) -> Void] = [:]
    private var pollTask: Task<Void, Never>?
    private var pollDelay: Task<Void, Never>?
    private var sampleRoot: URL?
    private let log: HeadlessLog
    private let startupConfig: HeadlessConfig
    private let startupArguments: [String]
    private let startupEnvironment: [String: String]

    public init(config: HeadlessConfig, log: HeadlessLog = HeadlessLog(),
                startupArguments: [String] = [], environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.config = config
        self.startupConfig = config
        self.startupArguments = startupArguments
        self.startupEnvironment = environment.filter { $0.key.hasPrefix("PACER_") }
        self.log = log
        self.observation = HeadlessObservation(
            activities: ActivitiesDTO(available: false, reason: "starting", activities: [], requests: []),
            quotas: QuotasDTO(available: false, reason: "starting", quotas: []),
            grok: GrokBoardDTO(available: false, supported: true, reason: "starting", updatedAt: nil, partial: false, bots: [], latestOperation: nil),
            providers: []
        )
    }

    public func start() async throws {
        guard pollTask == nil else { return }
        if config.sample {
            let parent = startupConfig.dataDirectory ?? FileManager.default.temporaryDirectory
            let root = parent.appendingPathComponent("pacer-server-sample-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            do {
                try HeadlessSampleHome.prepare(at: root)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
            sampleRoot = root
            config.dataDirectory = root
            log.info("sample_home_ready", ["mode": "sample"])
        }
        await refresh(forceEvents: true)
        pollTask = Task { [weak self] in
            while !Task.isCancelled, let delay = await self?.nextDelay() {
                await delay.value
                if !delay.isCancelled && !Task.isCancelled { await self?.refresh(forceEvents: false) }
            }
        }
    }

    // Reload can wake a long sleep without cancelling an in-flight collector read.
    private func nextDelay() -> Task<Void, Never>? {
        guard !Task.isCancelled else { return nil }
        let interval = min(86400, max(0.2, config.pollInterval))
        let delay = Task<Void, Never> {
            do { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) }
            catch { return }
        }
        pollDelay = delay
        return delay
    }

    public func stop() async {
        listeners.removeAll()
        pollTask?.cancel()
        pollDelay?.cancel()
        await pollTask?.value
        pollDelay = nil
        pollTask = nil
        await collector.stop()
        if let sampleRoot {
            try? FileManager.default.removeItem(at: sampleRoot)
            self.sampleRoot = nil
        }
    }

    public func reload() throws {
        guard let file = startupConfig.configPath else { return }
        var environment = startupEnvironment
        environment["PACER_CONFIG"] = file.path
        // Carry the consent of this listener through reload, including manager sessions.
        let next = try HeadlessConfigLoader.load(arguments: startupArguments, environment: environment,
                                                 allowExternal: !startupConfig.isLoopback)
        // Never change the security context of the bound listener or any
        // already-authorized stream. Source monitors and logs also need restart.
        var expected = startupConfig
        expected.enableDiagnostics = next.enableDiagnostics
        expected.pollInterval = next.pollInterval
        guard next == expected else {
            throw HeadlessConfigError.invalid("restart required for this configuration change")
        }
        config.enableDiagnostics = next.enableDiagnostics
        if config.pollInterval != next.pollInterval {
            config.pollInterval = next.pollInterval
            pollDelay?.cancel()
        }
        log.info("config_reloaded")
    }

    public func subscribe(_ listener: @escaping @Sendable (StreamEvent) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        emitChanges(from: nil, to: observation, only: listener)
        heartbeat(only: listener)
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

    public func history(provider: String?, limit: Int, since: Date?, until: Date?) async -> HistoryDTO {
        let id = provider ?? "codex"
        guard ["codex", "deepseek"].contains(id) else {
            let safeID = HeadlessConfig.defaultProviders.contains(id) ? id : "unknown"
            return HistoryDTO(available: false, supported: false, reason: "unsupported", partial: false, provider: safeID, runs: [])
        }
        guard config.providers.contains(id) else {
            return HistoryDTO(available: false, supported: true, reason: "provider_disabled", partial: false, provider: id, runs: [])
        }
        func overlaps(_ start: Date, _ end: Date) -> Bool {
            if let since, end < since { return false }
            if let until, start > until { return false }
            return true
        }
        if config.demo {
            let start = startedAt.addingTimeInterval(-600)
            let end = startedAt.addingTimeInterval(-60)
            let run = HistoryRunDTO(title: "Demo history run", start: HeadlessJSON.stamp(start) ?? "",
                                    end: HeadlessJSON.stamp(end) ?? "", finished: true,
                                    inputTokens: 1200, cachedTokens: 200, outputTokens: 400, totalTokens: 1600)
            return HistoryDTO(available: true, supported: true, reason: nil, partial: false, provider: id,
                              runs: overlaps(start, end) ? [run] : [])
        }
        let homes = HeadlessHomes.resolve(config: config)
        let home = id == "deepseek" ? homes.deepseek : homes.codex
        let files = HeadlessFileSystem()
        guard files.metadata(home)?.isDirectory == true else {
            return HistoryDTO(available: false, supported: true, reason: "source_unavailable", partial: false, provider: id, runs: [])
        }
        let maximum = since == nil && until == nil ? min(512, max(1, limit)) : 512
        let scan = await historyReader.read(home: home, deepseek: id == "deepseek", maximum: maximum)
        let runs = scan.runs.filter { overlaps($0.start, $0.end) }.prefix(max(1, min(limit, 512))).map { run in
            HistoryRunDTO(title: "Run",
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

    public var modeName: String { config.modeName }

    public func refresh(forceEvents: Bool) async {
        let homes = HeadlessHomes.resolve(config: config)
        let providers = Set(config.providers)
        let next = await collector.refresh(homes: homes, providers: providers, demo: config.demo, now: Date())
        let previous = observation
        observation = next
        emitChanges(from: forceEvents ? nil : previous, to: next)
        heartbeat()
    }

    private typealias Listener = @Sendable (StreamEvent) -> Void

    private func emitChanges(from previous: HeadlessObservation?, to next: HeadlessObservation, only: Listener? = nil) {
        if previous?.activities != next.activities {
            emit(name: "activity.changed", value: next.activities, only: only)
        }
        if previous?.activities.requests != next.activities.requests, !next.activities.requests.isEmpty {
            emit(name: "attention.needed", value: next.activities.requests, only: only)
        }
        if previous?.quotas != next.quotas {
            emit(name: "quota.changed", value: next.quotas, only: only)
        }
        if previous?.grok != next.grok {
            emit(name: "grok.changed", value: next.grok, only: only)
        }
    }

    private func heartbeat(only: Listener? = nil) {
        emit(name: "heartbeat", value: ["at": HeadlessJSON.stamp(Date()) ?? "", "mode": modeName], only: only)
    }

    private func emit<T: Encodable>(name: String, value: T, only: Listener?) {
        guard only != nil || !listeners.isEmpty else { return }
        let data = HeadlessJSON.encode(APIEnvelope.success(value))
        if HeadlessRedaction.containsSensitive(String(decoding: data, as: UTF8.self)) {
            log.error("blocked_sensitive_event", ["event": name])
            return
        }
        let event = StreamEvent(name: name, payload: data)
        if let only { only(event) }
        else { for listener in listeners.values { listener(event) } }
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

    public func info(_ event: String, _ fields: [String: String] = [:]) {
        if level != "error" { write("info", event, fields) }
    }
    public func error(_ event: String, _ fields: [String: String] = [:]) { write("error", event, fields) }
    public func debug(_ event: String, _ fields: [String: String] = [:]) {
        if level == "debug" { write("debug", event, fields) }
    }

    private func write(_ level: String, _ event: String, _ fields: [String: String]) {
        var safe: [String: String] = [:]
        for (key, value) in fields {
            safe[key] = HeadlessRedaction.sensitiveKey(key) ? "********" : HeadlessRedaction.redact(text: value)
        }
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
        try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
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
