import Foundation

enum CodexRun {
    private struct Window {
        var reset: Int?
        var initial = 0.0, last = 0.0
        var invalid = false

        mutating func observe(_ node: JSONFieldView?, at date: Date, baseline: Bool) {
            guard let fields = try? node?.fields(["resets_at", "used_percent"]),
                  let expiry = fields["resets_at"]?.integer(), Double(expiry) > date.timeIntervalSince1970,
                  let used = fields["used_percent"]?.number(), (0...100).contains(used), used >= last,
                  reset == nil ? baseline : reset == expiry else { invalid = true; return }
            if reset == nil { initial = used; reset = expiry }
            last = used
        }

        func delta(through end: Date) -> Double? {
            guard !invalid, let reset, Double(reset) > end.timeIntervalSince1970 else { return nil }
            return last - initial
        }
    }

    static func parse(_ lines: [Data], titles: [String: String]) -> LocalRun? {
        var run: LocalRun?
        var short = Window(), long = Window()
        var broken = false, measured = false, pending = false, hasBaseline = false
        let marker = Data(#""token_count""#.utf8)
        let meta = Data(#""session_meta""#.utf8)
        let started = Data(#""task_started""#.utf8)
        let complete = Data(#""task_complete""#.utf8)
        let aborted = Data(#""turn_aborted""#.utf8)
        var pool: String?
        for line in lines {
            if Task.isCancelled { return nil }
            let prefix = line.prefix(384)
            guard prefix.range(of: marker) != nil || prefix.range(of: meta) != nil ||
                    prefix.range(of: started) != nil || prefix.range(of: complete) != nil || prefix.range(of: aborted) != nil else { continue }
            guard let root = try? JSONFieldView.document(Data(line)).fields(["timestamp", "type", "payload"]),
                  let date = root["timestamp"]?.string().flatMap(SessionActivity.parseDate),
                  let payload = try? root["payload"]?.fields(["type", "id", "info", "rate_limits"]) else {
                broken = true
                continue
            }
            if root["type"]?.string() == "session_meta", let id = payload["id"]?.string() {
                if run == nil { run = LocalRun(title: titles[id] ?? "", start: date, end: date) }
                else { broken = true }
                continue
            }
            guard root["type"]?.string() == "event_msg", let kind = payload["type"]?.string() else { continue }
            if let previous = run?.end, date < previous { broken = true }
            if kind == "task_started" {
                if pending { broken = true }
                pending = true
                run?.finished = false
                run?.end = date
            }
            if kind == "task_complete" || kind == "turn_aborted" {
                // A cancelled first turn may contribute only the pre-usage snapshot.
                // Keep that baseline for a later measured turn in the same window.
                if pending && kind == "turn_aborted" && !measured && hasBaseline { pending = false }
                if pending { broken = true }
                run?.finished = true
                run?.end = date
                continue
            }
            guard kind == "token_count" else { continue }
            run?.end = date
            let info = try? payload["info"]?.fields(["total_token_usage"])
            let totals = try? info?["total_token_usage"]?.fields(["input_tokens", "cached_input_tokens", "output_tokens", "total_tokens"])
            let baseline = !measured && (payload["info"]?.isNull == true || totals?["total_tokens"]?.integer() == 0)
            if baseline { hasBaseline = true } else {
                measured = true
                pending = false
                if let input = totals?["input_tokens"]?.integer(), let cached = totals?["cached_input_tokens"]?.integer(),
                   let output = totals?["output_tokens"]?.integer(), let total = totals?["total_tokens"]?.integer(),
                   input >= cached, cached >= 0, output >= 0, total >= max(input, output) {
                    if total < (run?.tokens?.total ?? 0) { broken = true }
                    run?.tokens = .init(input: input, cached: cached, output: output, total: total)
                } else { broken = true }
            }
            let limits = try? payload["rate_limits"]?.fields(["limit_id", "primary", "secondary"])
            let scope = limits?["limit_id"]?.string() ?? ""
            if let pool, pool != scope { broken = true }
            pool = scope
            let windows = [limits?["primary"], limits?["secondary"]].compactMap { $0 }
            func window(_ minutes: Int) -> JSONFieldView? {
                windows.first { (try? $0.fields(["window_minutes"])["window_minutes"]?.integer()) == minutes }
            }
            short.observe(window(300), at: date, baseline: baseline)
            long.observe(window(10080), at: date, baseline: baseline)
        }
        if !broken, measured, !pending, run?.finished == true, let end = run?.end {
            run?.fiveHours = short.delta(through: end)
            run?.week = long.delta(through: end)
        }
        return run
    }
}
