import SwiftUI
import PacerCore
import PacerMacSupport

struct LocalHistoryCard: View {
    @ObservedObject var model: IslandModel
    let provider: AgentProvider
    @State private var report: LocalRunHistory?
    @State private var board: GrokBoard?
    @State private var refresh = 0
    @State private var expanded = false
    @State private var shown = 5
    @State private var flash = ""
    @State private var pro = ""

    private struct Request: Equatable {
        let home: URL
        let provider: AgentProvider
        let refresh: Int
        let expanded: Bool
    }

    private var home: URL? {
        guard !model.demo, !model.stopped, !model.sleeping, model.isModuleEnabled(provider) else { return nil }
        switch provider {
        case .codex: return model.home
        case .deepseek: return model.deepseekHome
        default: return model.localHarnessHome(provider)
        }
    }

    var body: some View {
        if let home {
            let request = Request(home: home, provider: provider, refresh: refresh, expanded: expanded)
            MainCard(title: L10n.text(provider == .grok ? "board.title" : "runs.title"),
                     footer: L10n.text(provider == .grok ? "board.note" : provider == .codex ? "runs.codex" : "runs.deepseek"),
                     titleTrailing: AnyView(Button(L10n.text("common.refresh")) { refresh += 1 }.buttonStyle(.link))) {
                if provider == .grok {
                    if let board { BotRows(board: board) }
                    else { Text(L10n.text("board.empty")) }
                } else {
                    if provider == .deepseek { prices }
                    if let report {
                        if report.runs.isEmpty { Text(L10n.text("runs.empty")) }
                        ForEach(report.runs.prefix(shown).indices, id: \.self) { index in
                            RunRow(run: report.runs[index], samples: samples)
                        }
                        if report.runs.count > shown {
                            Button(L10n.text("runs.more")) { shown += 20 }.buttonStyle(.link)
                        }
                        if report.partial {
                            if !expanded {
                                Button(L10n.text("runs.all")) { expanded = true }.buttonStyle(.link)
                            } else { Text(L10n.text("runs.partial")).foregroundStyle(.secondary) }
                        }
                    } else { ProgressView().controlSize(.small) }
                }
            }
            .task(id: request) { await load(request) }
        }
    }

    private var samples: [DeepSeekBalanceHistory.Sample] {
        guard provider == .deepseek, let source = model.deepseekBalanceBinding?.historySource,
              source == model.deepseekHistory.source else { return [] }
        return model.deepseekHistory.samples
    }

    private var prices: some View {
        DisclosureGroup(L10n.text("runs.prices")) {
            VStack(alignment: .leading) {
                Text(L10n.text("runs.units")).foregroundStyle(.secondary)
                LabeledContent { TextField("0.02 / 1 / 4", text: $flash) } label: { Text(verbatim: "Flash") }
                LabeledContent { TextField("0.15 / 4.5 / 13.5", text: $pro) } label: { Text(verbatim: "V4 Pro") }
                Button(L10n.text("runs.apply")) {
                    model.defaults.set(flash, forKey: "historyFlash")
                    model.defaults.set(pro, forKey: "historyPro")
                    refresh += 1
                }.disabled(!HistoryPrices(flash: flash, pro: pro).valid)
            }.padding(.top, 6)
        }
    }

    @MainActor private func load(_ request: Request) async {
        report = nil
        board = nil
        shown = request.expanded ? 20 : 5
        if provider == .grok {
            repeat {
                let snapshot = await Task.detached(priority: .utility) {
                    GrokBoard.read(home: request.home, files: MacFileSystem())
                }.value
                guard !Task.isCancelled, home == request.home else { return }
                if snapshot != board { board = snapshot }
                try? await Task.sleep(for: .seconds(5))
            } while !Task.isCancelled
            return
        }
        flash = model.defaults.string(forKey: "historyFlash") ?? ""
        pro = model.defaults.string(forKey: "historyPro") ?? ""
        let rates = provider == .deepseek ? HistoryPrices(flash: flash, pro: pro) : nil
        let worker = Task.detached(priority: .utility) {
            LocalRunHistory.read(home: request.home, files: MacFileSystem(), prices: rates,
                                 maximum: request.expanded ? 512 : 5)
        }
        let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        if !Task.isCancelled, home == request.home { report = value }
    }
}

struct BotRows: View {
    let board: GrokBoard

    var body: some View {
        let bots = board.sortedBots
        let names = board.activeNames
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: names.isEmpty ? L10n.text("board.noneActive")
                 : L10n.text("board.summary", names.count, names.joined(separator: L10n.text("board.separator"))))
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((names.isEmpty ? Color.gray : .green).opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            if let date = board.updated { Text(L10n.date(date)).foregroundStyle(.secondary) }
            if board.bots.isEmpty { Text(L10n.text("board.empty")) }
            if board.partial { Text(L10n.text("runs.partial")) }
            ForEach(bots) { bot in
                let active = bot.isActive
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Circle().fill(active ? Color.green : bot.status == "scheduled" ? .orange : .gray)
                            .frame(width: active ? 10 : 8, height: active ? 10 : 8)
                            .shadow(color: .green.opacity(active ? 0.65 : 0), radius: 3)
                        Text(verbatim: bot.name).bold()
                        if active {
                            Text(L10n.text("board.active"))
                                .font(.caption.bold())
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.green, in: Capsule())
                                .fixedSize()
                        } else {
                            Text(L10n.text("board." + bot.status))
                        }
                        Spacer()
                        if let date = bot.updated { Text(L10n.date(date)).font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(verbatim: bot.role).foregroundStyle(.secondary)
                    Text(verbatim: bot.task.isEmpty ? "—" : bot.task)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .padding(.vertical, active ? 9 : 4)
                .padding(.horizontal, active ? 10 : 0)
                .background {
                    if active {
                        RoundedRectangle(cornerRadius: 9)
                            .fill(.green.opacity(0.09))
                            .strokeBorder(.green.opacity(0.55))
                    }
                }
                if bot.id != bots.last?.id { Divider() }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RunRow: View {
    let run: LocalRun
    let samples: [DeepSeekBalanceHistory.Sample]
    private func points(_ value: Double?) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(0...3))) } ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: run.title.isEmpty ? L10n.text("runs.untitled") : run.title).lineLimit(2).bold()
                if let turn = run.turn { Text(L10n.text("runs.turn", turn)).fixedSize() }
            }
            Text(verbatim: L10n.date(run.start) + " – " + L10n.date(run.end)).foregroundStyle(.secondary)
            if run.turn == nil {
                Text(L10n.text("runs.delta", points(run.fiveHours), points(run.week))).bold()
            } else {
                if let estimate = run.estimate { Text(L10n.text("runs.cost", estimate)).bold() }
                else { Text(L10n.text("runs.unpriced")) }
                if let drop = run.balanceDrop(samples) { Text(L10n.text("runs.balance", drop)) }
            }
            if let t = run.tokens {
                Text(L10n.text("runs.tokens", t.input, t.cached, t.output, t.total)).font(.caption)
            } else { Text(L10n.text("runs.missing")) }
        }.monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
    }
}
