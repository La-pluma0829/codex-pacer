import Foundation

/// Optional override for history only, in CNY per million tokens.
package struct HistoryPrices: Sendable, Equatable {
    package let flash, pro: String
    package init(flash: String = "", pro: String = "") {
        self.flash = flash
        self.pro = pro
    }

    private func override(_ text: String) -> DeepSeekPricing.Rate? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3, numbers.count == 3, numbers.allSatisfy({ (0...1_000_000).contains($0) }) else { return nil }
        return .init(cacheHit: numbers[0], cacheMiss: numbers[1], output: numbers[2])
    }

    package var valid: Bool { [flash, pro].allSatisfy { $0.isEmpty || override($0) != nil } }

    func cost(model: String, usage: DeepSeekUsage, at date: Date) -> Double? {
        let name = model.lowercased()
        let family = name == "deepseek-v4-flash" || name == "deepseek-v4-flash-vision-exp" ? "deepseek-flash" : name
        guard let standard = DeepSeekPricing.rate(for: family) else { return nil }
        let custom = family.hasPrefix("deepseek-flash") ? flash : pro
        guard let rate = custom.isEmpty ? standard : override(custom) else { return nil }
        return DeepSeekPricing.cost(rate: rate, usage: usage, at: date)
    }
}

enum DeepSeekRuns {
    static func parse(_ lines: [Data], prices: HistoryPrices) -> [LocalRun] {
        guard let first = lines.first, case .header = DeepSeekSessionLog.parse(first, light: true)?.event else { return [] }
        var turns = [Int: LocalRun](), title = "", invalid = Set<Int>(), seen = Set<String>()
        for line in lines.dropFirst() {
            if Task.isCancelled { return [] }
            switch DeepSeekSessionLog.type(of: line) {
            case "session/title", "turn/start", "turn/end":
                guard let record = DeepSeekSessionLog.parse(line, light: true) else { continue }
                switch record.event {
                case let .title(value): title = value
                case let .turnStart(turn):
                    if turns[turn] == nil {
                        turns[turn] = LocalRun(title: "", start: record.at, end: record.at, turn: turn)
                    }
                case let .turnEnd(turn, _):
                    turns[turn]?.end = record.at
                    turns[turn]?.finished = true
                default: break
                }
            case "assistant/message":
                guard let root = try? JSONFieldView.document(line).fields(["time", "data"]),
                      let data = try? root["data"]?.fields(["turn", "usage", "message"]),
                      let turn = data["turn"]?.integer(), var run = turns[turn] else { return [] }
                guard let at = DeepSeekSessionLog.milliseconds(root["time"]?.number()),
                      let message = try? data["message"]?.fields(["source", "id"]),
                      let id = message["id"]?.string(), !id.isEmpty,
                      let counts = try? data["usage"]?.fields(["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"]),
                      let input = counts["inputTokens"]?.integer(), let output = counts["outputTokens"]?.integer(),
                      let cached = counts["cacheReadTokens"]?.integer(),
                      counts["cacheWriteTokens"] == nil || counts["cacheWriteTokens"]?.integer() != nil,
                      let usage = DeepSeekUsage(input: input, cacheRead: cached,
                                                cacheWrite: counts["cacheWriteTokens"]?.integer() ?? 0, output: output)
                else { invalid.insert(turn); continue }
                guard seen.insert(id).inserted else { continue }
                var tokens = run.tokens ?? .init()
                tokens.input += input + usage.cacheWrite + cached
                tokens.cached += cached
                tokens.output += output
                tokens.total = tokens.input + tokens.output
                run.tokens = tokens
                run.end = max(run.end, at)
                let source = try? message["source"]?.fields(["model", "provider"])
                if let model = source?["model"]?.string(), let provider = source?["provider"]?.string(),
                   DeepSeekPricing.isOfficial(provider: provider), let cost = prices.cost(model: model, usage: usage, at: at) {
                    run.estimate = (run.estimate ?? 0) + cost
                } else { invalid.insert(turn) }
                turns[turn] = run
            default: continue
            }
        }
        return turns.map { turn, value in
            var run = value
            run.title = title
            if invalid.contains(turn) || !run.finished { run.estimate = nil }
            return run
        }
    }
}
