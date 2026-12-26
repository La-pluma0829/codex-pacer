import Foundation
import Testing
@testable import PacerCore
import PacerMacSupport

struct GrokHarnessTests {
    private let now = Date(timeIntervalSince1970: 100)
    private let span = #"{"event":"sand.local_exec_daemon.span","frameKind":"exec","outcome":"ok","startEpochMs":50000,"durationMs":500}"#

    @Test func boardOrderAndActiveCount() {
        func board(_ statuses: [String]) -> GrokBoard {
            let bots = statuses.enumerated().map { index, status in
                GrokBoard.Bot(id: String(index), name: "Bot \(index)", role: "", status: status, task: "", updated: nil)
            }
            return GrokBoard(bots: bots, updated: nil, partial: false)
        }
        let mixed = board(["unknown", "idle", "scheduled", "active", "idle", "active", "unknown", "scheduled"])
        #expect(mixed.sortedBots.map(\.id) == ["3", "5", "2", "7", "1", "4", "0", "6"])
        #expect(mixed.activeNames.count == 2)
        #expect(mixed.activeNames == ["Bot 3", "Bot 5"])
        #expect(board(["scheduled", "idle", "unknown"]).activeNames.isEmpty)
        #expect(board([]).activeNames.isEmpty)
        #expect(board([]).compactLabel == nil)
        #expect(board(["idle", "scheduled", "unknown"]).compactLabel == nil)
        #expect(board(["idle", "active"]).compactLabel == "Bot 1")
        #expect(board(["active", "scheduled", "active", "active"]).compactLabel == "Bot 0 +2")
    }

    @Test func registration() throws {
        let definition = GrokHarness.definition
        #expect(AgentProvider(rawValue: "grok") == .grok)
        #expect(definition.platforms == [.macOS])
        #expect(definition.macBundleIdentifiers == ["com.anysphere.sand"])
        #expect(definition.descriptor.balance == nil)
        #expect(!definition.descriptor.hasTaskProgress)
        #expect(definition.progressTarget(dataHome: URL(fileURLWithPath: "/tmp"), reporter: "unused", enabled: true) == nil)
        #expect(ProviderIcon.resource(for: .grok) != nil)
        #expect(ProviderIcon.resource(for: .grok, outline: true) != nil)
        var modules = ProviderModules()
        let detection = ProviderInstallationDetection(installed: [.grok])
        #expect(modules.enabledProviders(detection: detection, supported: [.grok]) == [.grok])
        modules.setMode(.disabled, for: .grok)
        #expect(modules.enabledProviders(detection: detection, supported: [.grok]).isEmpty)
    }

    @Test func boundedRecords() {
        func parse(_ text: String, truncated: Bool = false) -> LocalOperation? {
            GrokHarness.latest(in: Data(text.utf8), truncated: truncated, now: now)
        }
        #expect(parse(span) == nil)
        #expect(parse(span + "\n", truncated: true) == nil)
        for bad in ["{}", "broken", span.replacingOccurrences(of: ".span", with: ".watch_outage"),
                    span.replacingOccurrences(of: "ok", with: "unknown"),
                    span.replacingOccurrences(of: "50000", with: "100000"),
                    span.replacingOccurrences(of: "50000", with: "-1")] {
            #expect(parse(bad + "\n") == nil)
        }
        let ask = span.replacingOccurrences(of: "exec\"", with: "local_tool\"")
            .replacingOccurrences(of: "ok", with: "ask").replacingOccurrences(of: "50000", with: "60000")
        let value = parse("partial\n" + ask + "\n" + span + "\n{", truncated: true)
        #expect(value?.kind == .localTool)
        #expect(value?.outcome == .ask)
        #expect(value?.ended == Date(timeIntervalSince1970: 60.5))
    }

    private actor Recorder {
        var snapshots = [HarnessActivity]()
        func record(_ value: HarnessActivity) { snapshots.append(value) }
    }
    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }

    @Test func rotationAndStop() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(GrokHarness.definition.dataFile)
        let recorder = Recorder()
        let monitor = GrokMonitor(io: .init(files: MacFileSystem(), events: NoEvents(), now: { Date() }))
        await monitor.start(home: home, policy: .expanded) { await recorder.record($0) }
        try Data((String(repeating: "x", count: 300000) + "\n" + span + "\n").utf8).write(to: file)
        await monitor.refresh()
        await monitor.refresh()
        try Data((span.replacingOccurrences(of: "ok", with: "error") + "\n").utf8).write(to: file, options: .atomic)
        await monitor.refresh()
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: home)
        await monitor.refresh()
        await monitor.stop()
        try FileManager.default.removeItem(at: file)
        await monitor.refresh()
        let readings = await recorder.snapshots
        #expect(readings.map(\.status) == [.missing, .ready, .ready, .unavailable])
        var sources = HarnessActivitySources()
        sources.bind(.grok, home: home, generation: 1)
        for reading in readings {
            let result = sources.receive(.grok, snapshot: reading)
            #expect(result?.activity == reading)
            #expect(reading.activities.isEmpty && reading.requests.isEmpty && reading.usage == nil)
        }
        #expect(readings.compactMap { $0.latestOperation?.outcome } == [.ok, .error])
    }
}
