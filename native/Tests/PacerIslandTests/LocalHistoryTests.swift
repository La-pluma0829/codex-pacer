import AppKit
import SwiftUI
import Testing
@testable import PacerCore
@testable import PacerIsland
import PacerMacSupport

struct LocalHistoryTests {
    private func event(_ payload: String, type: String = "event_msg") -> Data {
        Data(#"{"timestamp":"2026-01-01T00:00:00Z","type":"\#(type)","payload":\#(payload)}"#.utf8)
    }

    @Test func cumulativeCountsAndIndependentWindows() throws {
        let meta = event(#"{"id":"s"}"#, type: "session_meta")
        func sample(_ n: Int, expiry: Int = 1900000000, baseline: Bool = false) -> Data {
            let info = baseline ? "null" : #"{"total_token_usage":{"input_tokens":10,"cached_input_tokens":8,"output_tokens":2,"total_tokens":12}}"#
            return event(#"{"type":"token_count","info":\#(info),"rate_limits":{"primary":{"used_percent":\#(n),"window_minutes":300,"resets_at":\#(expiry)},"secondary":{"used_percent":\#(n),"window_minutes":10080,"resets_at":1900000000}}}"#)
        }
        let base = sample(5, baseline: true), end = event(#"{"type":"task_complete"}"#)
        let run = try #require(CodexRun.parse([meta, base, sample(6), sample(9), end], titles: ["s":"Test"]))
        #expect(run.title == "Test")
        #expect(run.tokens?.total == 12)
        #expect(run.fiveHours == 4 && run.week == 4)
        let start = event(#"{"type":"task_started"}"#), abort = event(#"{"type":"turn_aborted"}"#)
        #expect(CodexRun.parse([meta, start, base, abort], titles: [:])?.week == nil)
        #expect(CodexRun.parse([meta, start, base, abort, start, sample(8), end], titles: [:])?.week == 3)
        #expect(CodexRun.parse([meta, start, base, end, start, sample(8), end], titles: [:])?.week == nil)
        let reset = CodexRun.parse([meta, base, sample(7, expiry: 1900000001), end], titles: [:])
        #expect(reset?.fiveHours == nil && reset?.week == 2)
        #expect(CodexRun.parse([meta, sample(6), sample(8), end], titles: [:])?.week == nil)
        #expect(CodexRun.parse([meta, base, sample(4), end], titles: [:])?.week == nil)
        #expect(CodexRun.parse([meta, base, sample(8)], titles: [:])?.week == nil)
    }

    @Test func turnPricesAndBalance() throws {
        let header = #"{"type":"session","id":"session-00000000-0000-4000-8000-000000000001","version":4,"createdAt":1800000000000}"#
        let start = #"{"type":"turn/start","time":1800000001000,"data":{"turn":1}}"#
        let message = #"{"type":"assistant/message","time":1800000002000,"data":{"turn":1,"message":{"id":"a","source":{"model":"deepseek-flash","provider":"deepseek"}},"usage":{"inputTokens":100,"cacheReadTokens":50,"cacheWriteTokens":10,"outputTokens":20}}}"#
        let end = #"{"type":"turn/end","time":1800000003000,"data":{"turn":1}}"#
        let prices = HistoryPrices(flash: "1 / 2 / 3")
        #expect(!HistoryPrices(pro: "-1/2/3").valid)
        func row(_ text: String) -> LocalRun? {
            DeepSeekRuns.parse([header,start,text,text,end].map { Data($0.utf8) }, prices: prices).first
        }
        let run = try #require(row(message))
        #expect(run.tokens?.total == 180)
        let expected = 330.0 * (DeepSeekPricing.isPeak(at: run.start) ? 2 : 1) / 1_000_000
        #expect(run.estimate == expected)
        #expect(row(message.replacingOccurrences(of: "cacheReadTokens", with: "missing"))?.estimate == nil)
        #expect(row(message.replacingOccurrences(of: "deepseek-flash", with: "unknown"))?.estimate == nil)
        var history = DeepSeekBalanceHistory()
        history.record(total: 10, at: run.start)
        #expect(run.balanceDrop(history.samples) == nil)
        history.record(total: 9, at: run.end)
        #expect(run.balanceDrop(history.samples) == 1)
    }

    @Test @MainActor func islandBoardSnapshot() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        var modules = ProviderModules()
        modules.setMode(.enabled, for: .grok)
        modules.save(to: defaults)
        defaults.set(["grok": directory.path], forKey: IslandModel.harnessHomesKey)
        let model = IslandModel(defaults: defaults, installation: .init(installed: [.grok]))
        let header = NSHostingView(rootView: CompactIslandHeader(model: model, baseHeight: 32, notchWidth: 160))
        let width = header.fittingSize.width
        let file = directory.appendingPathComponent("pacer-status.json")
        try Data(#"""
        {"version":1,"bots":[
          {"id":"a","status":"idle"},{"id":"b","status":"scheduled"},{"id":"c","status":"unknown"},
          {"id":"d","name":"Beacon","status":"active","role":"Editor","currentTask":"Check layout"},
          {"id":"e","name":"Nova","status":"active","role":"Review"}]}
        """#.utf8).write(to: file)
        model.startActivity(.grok)
        for _ in 0..<100 where model.grokBoard == nil { try await Task.sleep(for: .milliseconds(10)) }
        let bots = try #require(model.grokBoard?.activeBots)
        #expect(bots.map(\.name) == ["Beacon", "Nova"])
        #expect(bots.map(\.summary) == ["Check layout", "Review"])
        #expect(model.compactBarSnapshot().grokLabel == "Beacon +1")
        #expect(header.fittingSize.width > width)
        try FileManager.default.removeItem(at: file)
        for _ in 0..<750 where model.grokBoard != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.grokBoard == nil)
        #expect(model.compactBarSnapshot().grokLabel == nil)
        #expect(header.fittingSize.width == width)
    }

    @Test func boundedBoard() throws {
        let data = Data(#"{"bots":[null,{"id":"x","status":"future"},{"id":"x"}]}"#.utf8)
        let board = try #require(GrokHarness.board(data))
        #expect(board.partial && board.bots.count == 1 && board.bots.first?.status == "unknown")
        #expect(GrokHarness.board(Data(repeating: 32, count: 262145)) == nil)
        #expect(GrokHarness.board(Data(#"{"version":2,"bots":[]}"#.utf8)) == nil)
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let file = directory.appendingPathComponent("fixture")
        try data.write(to: file)
        try fm.createSymbolicLink(at: directory.appendingPathComponent("pacer-status.json"), withDestinationURL: file)
        #expect(GrokBoard.read(home: directory, files: MacFileSystem()) == nil)
    }

    @Test @MainActor func historyLayout() throws {
        _ = NSApplication.shared
        let data = Data(#"{"version":1,"bots":[{"id":"x","role":"Review","status":"scheduled","currentTask":"Check layout"}]}"#.utf8)
        let board = try #require(GrokHarness.board(data))
        let now = Date()
        let run = LocalRun(title: "Example", start: now, end: now, tokens: .init(input: 300, cached: 60, output: 100, total: 400))
        var deep = run
        deep.turn = 1
        deep.estimate = 0.0003
        for width in [420.0, 590.0] {
            let view = NSHostingView(rootView: VStack {
                RunRow(run: run, samples: [])
                RunRow(run: deep, samples: [])
                BotRows(board: board)
            }.frame(width: width))
            #expect(view.fittingSize.height > 120 && view.fittingSize.width == width)
        }
    }
}
