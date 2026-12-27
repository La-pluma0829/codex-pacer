import Foundation
import PacerCore

actor HeadlessCollector {
    private let files = HeadlessFileSystem()
    private let events = HeadlessFileEvents()
    private let codexReader = LocalActivityReader(fileMetadata: { url in
        guard let stamp = HeadlessFileSystem().metadata(url), stamp.isRegularFile else { return nil }
        return stamp
    })
    private var application = ActivityApplicationState()
    private var claude: ClaudeActivityMonitor?
    private var deepseek: DeepSeekActivityMonitor?
    private var workbuddy: (any LocalHarnessMonitor)?
    private var antigravity: (any LocalHarnessMonitor)?

    func start(homes: HeadlessHomes, providers: Set<String>) async {
        // A provider home may appear after the daemon starts.
        if claude == nil, providers.contains("claude"), files.metadata(homes.claude)?.isDirectory == true {
            let monitor = ClaudeActivityMonitor(
                sshExecutable: URL(fileURLWithPath: "/usr/bin/ssh"),
                processes: HeadlessNullLauncher(),
                fileEvents: events,
                telemetryTransport: HeadlessNullTelemetry(),
                remoteMirrorSessionIDs: { _ in [] },
                files: files,
                clock: { Date() },
                sshArguments: { _ in nil })
            claude = monitor
            await monitor.start(home: homes.claude, refreshPolicy: .expanded) { [weak self] rows, _, requests, _ in
                await self?.storeClaude(rows, requests: requests)
            }
        }
        if deepseek == nil, providers.contains("deepseek"), files.metadata(homes.deepseek)?.isDirectory == true {
            let monitor = DeepSeekActivityMonitor(files: files, fileEvents: events, liveSessions: { _ in [] })
            deepseek = monitor
            await monitor.start(home: homes.deepseek, refreshPolicy: .expanded) { [weak self] rows, _, requests, _, _ in
                await self?.storeDeepSeek(rows, requests: requests)
            }
        }
        let io = LocalHarnessIO(files: files, events: events, now: { Date() })
        if workbuddy == nil, providers.contains("workbuddy"), files.metadata(homes.workbuddy)?.isDirectory == true,
           let monitor = CoreHarnessBridge.monitor(id: "workbuddy", io: io) {
            workbuddy = monitor
            await monitor.start(home: homes.workbuddy, policy: .expanded) { [weak self] snapshot in
                await self?.storeHarness(.workbuddy, snapshot)
            }
        }
        if antigravity == nil, providers.contains("antigravity"), files.metadata(homes.antigravity)?.isDirectory == true,
           let monitor = CoreHarnessBridge.monitor(id: "antigravity", io: io) {
            antigravity = monitor
            await monitor.start(home: homes.antigravity, policy: .expanded) { [weak self] snapshot in
                await self?.storeHarness(.antigravity, snapshot)
            }
        }
    }

    func stop() async {
        await claude?.shutdown()
        await deepseek?.shutdown()
        await workbuddy?.stop()
        await antigravity?.stop()
        claude = nil
        deepseek = nil
        workbuddy = nil
        antigravity = nil
        await codexReader.reset()
        application = ActivityApplicationState()
    }

    func refresh(homes: HeadlessHomes, providers: Set<String>, demo: Bool, now: Date) async -> HeadlessObservation {
        if demo {
            return HeadlessObservation.demo(now: now, providers: providers)
        }
        await start(homes: homes, providers: providers)
        if providers.contains("codex"), files.metadata(homes.codex)?.isDirectory == true {
            let result = await codexReader.read(home: homes.codex, now: now)
            application.localActivities = result.activities
            application.codexLogRequests = result.requests
            application.excludedCodexActivityIDs = result.excludedIDs
        } else {
            application.localActivities = []
            application.codexLogRequests = []
            application.excludedCodexActivityIDs = []
        }
        await claude?.refresh()
        await deepseek?.refresh()
        await workbuddy?.refresh()
        await antigravity?.refresh()
        let update = application.reconcile(at: now, retention: 900, visibility: ActivityVisibilityOptions())
        return HeadlessObservation.live(homes: homes, files: files, providers: providers, update: update, now: now)
    }

    private func storeClaude(_ rows: [SessionActivity], requests: [PendingAttentionRequest]) {
        application.claudeActivities = rows
        application.claudeReceivedRequests = requests
    }

    private func storeDeepSeek(_ rows: [SessionActivity], requests: [PendingAttentionRequest]) {
        application.deepseekActivities = rows
        application.deepseekReceivedRequests = requests
    }

    private func storeHarness(_ provider: AgentProvider, _ snapshot: HarnessActivity) {
        application.replaceHarness(provider, with: snapshot)
    }
}

struct HeadlessHomes: Sendable {
    var root: URL
    var userHome: URL
    var codex: URL
    var claude: URL
    var deepseek: URL
    var workbuddy: URL
    var antigravity: URL
    var grok: URL
    var quota: URL

    static func resolve(config: HeadlessConfig) -> HeadlessHomes {
        let user = FileManager.default.homeDirectoryForCurrentUser
        let root = config.dataDirectory ?? user
        func home(_ name: String, fallback: String) -> URL {
            if config.dataDirectory != nil {
                return root.appendingPathComponent(name, isDirectory: true)
            }
            return user.appendingPathComponent(fallback, isDirectory: true)
        }
        return HeadlessHomes(
            root: root,
            userHome: user,
            codex: home(".codex", fallback: ".codex"),
            claude: home(".claude", fallback: ".claude"),
            deepseek: home(".deepseek", fallback: ".deepseek"),
            workbuddy: home(".workbuddy", fallback: ".workbuddy"),
            antigravity: config.dataDirectory != nil
                ? root.appendingPathComponent(".gemini/antigravity", isDirectory: true)
                : CoreHarnessBridge.antigravityHome(userHome: user),
            grok: home(".grokbot", fallback: ".grokbot"),
            quota: (config.dataDirectory ?? root).appendingPathComponent("quota", isDirectory: true)
        )
    }
}

struct HeadlessObservation: Sendable {
    var activities: ActivitiesDTO
    var quotas: QuotasDTO
    var grok: GrokBoardDTO
    var providers: [ProviderDTO]

    static func demo(now: Date, providers: Set<String>) -> HeadlessObservation {
        let tasks = DemoScenario.tasks(stage: .tool, at: now) + [DemoScenario.claudeTask(stage: .thinking, at: now)]
        let activities = tasks.filter { providers.contains($0.provider.rawValue) }.map {
            HeadlessJSON.activity($0, requests: [])
        }
        let quotas = providers.sorted().compactMap { id -> QuotaDTO? in
            guard ["codex", "claude"].contains(id), let provider = AgentProvider(rawValue: id) else { return nil }
            let snapshot = DemoScenario.quota(provider, at: now).last
            return QuotaDTO(provider: id, available: snapshot != nil, supported: true, reason: nil,
                            capturedAt: HeadlessJSON.stamp(snapshot?.capturedAt),
                            windows: (snapshot?.windows ?? []).map {
                                QuotaWindowDTO(id: $0.id, usedPercent: $0.usedPercent, remainingPercent: $0.remainingPercent,
                                               durationMinutes: $0.durationMinutes, resetsAt: HeadlessJSON.stamp($0.resetsAt))
                            })
        }
        let grok = GrokBoardDTO(available: providers.contains("grok"), supported: true, reason: nil,
                                updatedAt: HeadlessJSON.stamp(now), partial: false,
                                bots: providers.contains("grok") ? [GrokBotDTO(id: "beacon", name: "Beacon", role: "Review",
                                                                              status: "active", currentTask: "Demo review",
                                                                              updatedAt: HeadlessJSON.stamp(now))] : [],
                                latestOperation: providers.contains("grok") ? ["kind": "local_tool", "outcome": "ok"] : nil)
        return HeadlessObservation(
            activities: ActivitiesDTO(available: !activities.isEmpty, reason: activities.isEmpty ? "source_unavailable" : nil,
                                      activities: activities, requests: []),
            quotas: QuotasDTO(available: !quotas.isEmpty, reason: quotas.isEmpty ? "quota_unavailable" : nil, quotas: quotas),
            grok: grok,
            providers: providerList(providers: providers, homes: nil, files: HeadlessFileSystem(), demo: true)
        )
    }

    static func live(homes: HeadlessHomes, files: HeadlessFileSystem, providers: Set<String>,
                     update: ActivityApplicationUpdate, now: Date) -> HeadlessObservation {
        let requests = update.requests
        let activities = update.activities
            .filter { providers.contains($0.provider.rawValue) }
            .map { HeadlessJSON.activity($0, requests: requests) }
        let attention = requests.filter { providers.contains($0.provider.rawValue) }.map {
            AttentionDTO(id: CompletionDismissalStore.digest(["attention", $0.id]), provider: $0.provider.rawValue,
                         activityId: HeadlessRedaction.activityID($0.provider.activityID(sessionID: $0.threadID, sourceHostID: $0.sourceHostID)),
                         kind: $0.kind.rawValue, detectedAt: HeadlessJSON.stamp($0.detectedAt) ?? "")
        }
        let catalog = providerList(providers: providers, homes: homes, files: files, demo: false)
        let anyHome = catalog.contains { $0.available && $0.capabilities["activities"] == true }
        let activitiesDTO = ActivitiesDTO(
            available: anyHome,
            reason: anyHome ? nil : "source_unavailable",
            activities: activities,
            requests: attention
        )
        let quotas = loadQuotas(homes: homes, files: files, providers: providers)
        let grok = loadGrok(homes: homes, files: files, enabled: providers.contains("grok"), now: now)
        return HeadlessObservation(
            activities: activitiesDTO,
            quotas: quotas,
            grok: grok,
            providers: catalog
        )
    }

    static func loadQuotas(homes: HeadlessHomes, files: HeadlessFileSystem, providers: Set<String>) -> QuotasDTO {
        let formatter = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func timestamp(_ value: Any?) -> String? {
            guard let text = value as? String, text.utf8.count <= 64,
                  let date = formatter.date(from: text) ?? fractional.date(from: text) else { return nil }
            return formatter.string(from: date)
        }
        var rows: [QuotaDTO] = []
        var any = false
        for id in ["codex", "claude", "deepseek", "workbuddy", "antigravity"] where providers.contains(id) {
            let file = homes.quota.appendingPathComponent("\(id).json")
            if let data = try? files.readRegularFile(file, maximumBytes: 256 << 10),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let values = (object["windows"] as? [[String: Any]]) ?? (object["buckets"] as? [[String: Any]])?.flatMap({
                   $0["windows"] as? [[String: Any]] ?? []
               }) {
                any = true
                let windows = values.enumerated().map { index, window in
                    let label = window["id"] as? String ?? ""
                    let known = ["week", "day", "month", "fiveHours", "primary", "secondary"]
                    let used = (window["usedPercent"] as? Double).flatMap { (0...100).contains($0) ? $0 : nil }
                    return QuotaWindowDTO(id: known.contains(label) ? label : "window-\(index)",
                                          usedPercent: used, remainingPercent: used.map { 100 - $0 },
                                          durationMinutes: window["durationMinutes"] as? Int,
                                          resetsAt: timestamp(window["resetsAt"]))
                }
                rows.append(QuotaDTO(provider: id, available: true, supported: true, reason: nil,
                                     capturedAt: timestamp(object["capturedAt"]), windows: windows))
            } else {
                rows.append(QuotaDTO(provider: id, available: false, supported: true,
                                     reason: "quota_unavailable", capturedAt: nil, windows: []))
            }
        }
        return QuotasDTO(available: any, reason: any ? nil : "quota_unavailable", quotas: rows)
    }

    static func loadGrok(homes: HeadlessHomes, files: HeadlessFileSystem, enabled: Bool, now: Date) -> GrokBoardDTO {
        guard enabled else {
            return GrokBoardDTO(available: false, supported: true, reason: "provider_disabled",
                                updatedAt: nil, partial: false, bots: [], latestOperation: nil)
        }
        guard let board = GrokBoard.read(home: homes.grok, files: files) else {
            return GrokBoardDTO(available: false, supported: true, reason: "source_unavailable",
                                updatedAt: nil, partial: false, bots: [], latestOperation: nil)
        }
        var operation: [String: String]?
        let log = homes.grok.appendingPathComponent("local-exec-daemon.log")
        if let stamp = files.metadata(log), stamp.isRegularFile,
           let bytes = try? files.regularTail(log, stamp: stamp, limit: 256 * 1024),
           let latest = GrokHarness.latest(in: bytes, truncated: stamp.size > 256 * 1024, now: now) {
            operation = ["kind": latest.kind.rawValue, "outcome": latest.outcome.rawValue,
                         "endedAt": HeadlessJSON.stamp(latest.ended) ?? ""]
        }
        return GrokBoardDTO(
            available: true, supported: true, reason: nil,
            updatedAt: HeadlessJSON.stamp(board.updated), partial: board.partial,
            bots: board.sortedBots.map {
                GrokBotDTO(id: CompletionDismissalStore.digest(["bot", $0.id]), name: "Bot",
                           role: "", status: $0.status, currentTask: "",
                           updatedAt: HeadlessJSON.stamp($0.updated))
            },
            latestOperation: operation
        )
    }

    static func providerList(providers: Set<String>, homes: HeadlessHomes?, files: HeadlessFileSystem, demo: Bool) -> [ProviderDTO] {
        let catalog: [(String, String, URL?)] = [
            ("codex", "Codex", homes?.codex),
            ("claude", "Claude Code", homes?.claude),
            ("deepseek", "DeepSeek Harness", homes?.deepseek),
            ("workbuddy", "WorkBuddy", homes?.workbuddy),
            ("antigravity", "Antigravity", homes?.antigravity),
            ("grok", "Grok Bot", homes?.grok)
        ]
        return catalog.map { id, name, home in
            let enabled = providers.contains(id)
            let present = demo || (home.flatMap { files.metadata($0)?.isDirectory } == true)
            return ProviderDTO(id: id, name: name, available: enabled && present, supported: true,
                               reason: !enabled ? "provider_disabled" : (present ? nil : "source_unavailable"),
                               capabilities: [
                                "activities": id != "grok",
                                "quotas": ["codex", "claude", "deepseek", "workbuddy", "antigravity"].contains(id),
                                "history": ["codex", "deepseek"].contains(id),
                                "board": id == "grok",
                                "openApplication": false,
                                "notifications": false
                               ])
        }
    }
}
