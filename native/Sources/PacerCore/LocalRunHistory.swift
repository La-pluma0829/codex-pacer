import Foundation

package struct LocalRun: Sendable {
    package struct Tokens: Sendable {
        package var input = 0, cached = 0, output = 0, total = 0
    }
    package var title: String
    package let start: Date
    package var end: Date
    package var tokens: Tokens?
    package var fiveHours: Double?
    package var week: Double?
    package var turn: Int?
    package var estimate: Double?
    package var finished = false

    package func balanceDrop(_ samples: [DeepSeekBalanceHistory.Sample]) -> Double? {
        guard finished, let before = samples.last(where: { $0.at <= start }),
              let after = samples.first(where: { $0.at >= end }), after.at > before.at,
              start.timeIntervalSince(before.at) <= 300, after.at.timeIntervalSince(end) <= 300 else { return nil }
        return before.total - after.total
    }
}

package struct LocalRunHistory: Sendable {
    package var runs: [LocalRun] = []
    package var partial = false
    package init() {}

    package static func read(home: URL, files: any PlatformFileSystem, prices: HistoryPrices? = nil,
                             maximum: Int = 512) -> Self {
        var result = Self()
        var logs: [(URL, Date)] = []
        var remaining = 16384
        func visit(_ folder: URL, depth: Int) {
            guard remaining > 0, !Task.isCancelled, files.metadata(folder)?.isDirectory == true,
                  let entries = try? files.entries(in: folder, maximum: min(4096, remaining)) else {
                result.partial = true
                return
            }
            if entries.count == min(4096, remaining) { result.partial = true }
            for url in entries {
                guard remaining > 0 else { result.partial = true; break }
                remaining -= 1
                guard let stamp = files.metadata(url) else { continue }
                if stamp.isDirectory, depth > 0 { visit(url, depth: depth - 1) }
                let name = url.lastPathComponent
                if stamp.isRegularFile, prices != nil ? name == DeepSeekSessionReader.logName :
                    name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst")) {
                    logs.append((url, stamp.modified))
                }
            }
        }
        guard files.metadata(home)?.isDirectory == true else { result.partial = true; return result }
        visit(home.appendingPathComponent("sessions"), depth: prices == nil ? 3 : 2)
        var titles = [String: String]()
        if prices == nil, let index = try? files.readRegularFile(home.appendingPathComponent("session_index.jsonl"), maximumBytes: 16 << 20) {
            for line in index.split(separator: 10) where line.count <= 16384 {
                if let row = try? JSONFieldView.document(Data(line)).fields(["id", "thread_name"]),
                   let id = row["id"]?.string(), let title = row["thread_name"]?.string(limit: 2048) {
                    titles[id] = title
                }
            }
        }
        result.partial = result.partial || logs.count > maximum
        for (url, _) in logs.sorted(by: { $0.1 > $1.1 }).prefix(maximum) {
            if Task.isCancelled { break }
            do {
                let bytes = try files.readRegularFile(url, maximumBytes: 128 << 20)
                let lines: [Data]
                if url.pathExtension == "jsonl" {
                    var records = [Data]()
                    var start = bytes.startIndex
                    while start < bytes.endIndex {
                        let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
                        records.append(bytes[start..<end])
                        start = end + 1
                    }
                    lines = records
                } else {
                    let block = try ZstdFrameDecoder.decode(bytes, maxFrames: 65536, maxDecodedBytes: 128 << 20,
                                                            maxLineBytes: DeepSeekSessionLog.maximumLineBytes)
                    guard block.skippedFrames == 0, block.consumed == bytes.count, (prices == nil || block.truncatedLines == 0) else {
                        result.partial = true
                        continue
                    }
                    lines = block.lines
                }
                if let prices {
                    let turns = DeepSeekRuns.parse(lines, prices: prices)
                    result.partial = result.partial || turns.isEmpty
                    result.runs += turns
                } else if let session = CodexRun.parse(lines, titles: titles) {
                    result.runs.append(session)
                } else { result.partial = true }
            } catch { result.partial = true }
        }
        result.runs.sort { $0.end > $1.end }
        return result
    }
}
