import Foundation
import PacerCore
import PacerMacSupport

struct CodexConnectionTurn: Hashable {
    let threadID: String
    let started: Date
}

struct CodexConnectionBanner: Equatable {
    let activityID: String
    let detail: String
    let checkingSince: Date?
    let expiresAt: Date?
}

extension IslandModel {
    static let codexConnectionDiagnosticsKey = "codexConnectionDiagnostics"
    static let codexConnectionPortKey = "codexConnectionProxyPort"

    private struct RunningConnection {
        let activity: SessionActivity
        let since: Date
    }

    private var codexConnectionRoute: MacCodexConnectionProbe.Route? {
        guard !demo, !sleeping, !stopped, isModuleEnabled(.codex),
              defaults.bool(forKey: Self.codexConnectionDiagnosticsKey) else { return nil }
        return .init(port: defaults.string(forKey: Self.codexConnectionPortKey) ?? "")
    }

    private var codexConnectionTurns: [CodexConnectionTurn: RunningConnection] {
        var turns: [CodexConnectionTurn: RunningConnection] = [:]
        let now = Date()
        for activity in activities {
            guard activity.provider == .codex, activity.sourceHostID == nil, activity.parentThreadID == nil,
                  !activity.isInternalReview, !activity.isCodexDelegation, !activity.waitingForApproval,
                  activity.observedPhase(at: now) == .running,
                  let thread = activity.threadID, let start = activity.turnStartedAt else { continue }
            let turn = CodexConnectionTurn(threadID: thread, started: start)
            let since = max(turns[turn]?.since ?? start, activity.lastModelOutputAt ?? start, start)
            turns[turn] = .init(activity: activity, since: since)
        }
        return turns
    }

    func syncCodexConnectionDiagnostics() {
        guard !demo else { return }
        guard codexConnectionRoute != nil else { stopCodexConnectionDiagnostics(); return }
        let turns = codexConnectionTurns
        refreshCodexConnectionBanner(turns)
        guard !turns.isEmpty else { stopCodexConnectionDiagnostics(); return }
        guard codexConnectionTask == nil else { return }
        codexConnectionTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollCodexConnection()
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard self != nil else { return }
            }
        }
    }

    func stopCodexConnectionDiagnostics() {
        codexConnectionTask?.cancel()
        codexConnectionTask = nil
        clearCodexConnectionBanner()
    }

    func openCodexConnectionBanner() {
        guard let banner = codexConnectionBanner,
              let activity = activities.first(where: { $0.id == banner.activityID }), canOpen(activity) else { return }
        open(activity)
    }

    private func refreshCodexConnectionBanner(_ turns: [CodexConnectionTurn: RunningConnection]) {
        guard let banner = codexConnectionBanner else { return }
        if let end = banner.expiresAt, end <= Date() {
            clearCodexConnectionBanner()
        } else if let checkingSince = banner.checkingSince,
                  !turns.values.contains(where: { $0.activity.id == banner.activityID && $0.since < checkingSince }) {
            clearCodexConnectionBanner()
        }
    }

    private func clearCodexConnectionBanner() {
        guard let banner = codexConnectionBanner else { return }
        codexConnectionBanner = nil
        if alert?.latest.isConnectionDiagnostic == true, alert?.latest.activity.id == banner.activityID {
            dismissAlert()
        }
    }

    private func pollCodexConnection() async {
        guard let route = codexConnectionRoute else { stopCodexConnectionDiagnostics(); return }
        let home = home
        if codexConnectionHome != home {
            codexConnectionHome = home
            codexConnectionAlerts.removeAll()
        }
        let turns = codexConnectionTurns
        refreshCodexConnectionBanner(turns)
        let now = Date()
        codexConnectionAlerts = codexConnectionAlerts.filter { turn, retry in
            turns[turn].map { $0.since <= retry } ?? (now.timeIntervalSince(retry) <= 60)
        }
        let pending = turns.filter { codexConnectionAlerts[$0.key] == nil }
        guard !pending.isEmpty else { return }
        let candidates = pending.map { MacCodexConnectionProbe.Candidate(threadID: $0.key.threadID, since: $0.value.since) }
        let retrying = await Task.detached(priority: .utility) {
            MacCodexConnectionProbe.retrying(in: home, candidates: candidates, now: now)
        }.value
        guard !Task.isCancelled, self.home == home, codexConnectionRoute == route else { return }
        let current = codexConnectionTurns
        let stalled = pending.keys.compactMap { turn -> (CodexConnectionTurn, MacCodexConnectionProbe.Retry)? in
            guard let retry = retrying[turn.threadID], retry.stillApplies(since: current[turn]?.since) else { return nil }
            return (turn, retry)
        }.max { $0.1.latest < $1.1.latest }
        guard let (turn, retry) = stalled, let activity = current[turn]?.activity else { return }
        let id = UUID().uuidString
        let checking = L10n.text("codex.network.checking")
        codexConnectionBanner = .init(activityID: activity.id, detail: checking, checkingSince: retry.first, expiresAt: nil)
        presentTaskAlerts([codexConnectionNotice(id: id, activity: activity, detail: checking)])

        let (path, result) = await MacCodexConnectionProbe.measure(route: route, service: retry.service)
        guard !Task.isCancelled else { return }
        guard self.home == home, codexConnectionRoute == route,
              retry.stillApplies(since: codexConnectionTurns[turn]?.since) else {
            clearCodexConnectionBanner()
            return
        }
        codexConnectionAlerts[turn] = retry.latest
        let detail = codexConnectionDetail(path, result: result)
        codexConnectionBanner = .init(activityID: activity.id, detail: detail, checkingSince: nil,
                                      expiresAt: Date().addingTimeInterval(15))
        let notice = codexConnectionNotice(id: id, activity: activity, detail: detail)
        presentTaskAlerts([notice])
        present([notice])
    }

    private func codexConnectionNotice(id: String, activity: SessionActivity, detail: String) -> IslandNotice {
        .init(id: "codex-connection:" + id, kind: .connectionDiagnostic,
              title: L10n.text("codex.network.retries"), detail: detail,
              taskProvider: .codex, taskActivityID: activity.id)
    }

    private func codexConnectionDetail(_ path: MacCodexConnectionProbe.Path, result: MacCodexConnectionProbe.Result) -> String {
        let label: String
        switch path {
        case .system: label = L10n.text("codex.network.system_route")
        case .localProxy: label = L10n.text("codex.network.local_proxy")
        case .flClashNode: label = L10n.text("codex.network.node")
        }
        switch result {
        case .responded(let milliseconds, _):
            return L10n.text("codex.network.response", label, milliseconds)
        case .timedOut:
            return L10n.text("codex.network.timeout", label)
        case .failed:
            return L10n.text("codex.network.failed", label)
        }
    }

    func showDemoCodexConnection(_ activity: SessionActivity) {
        guard demo else { return }
        let id = UUID().uuidString
        let checking = L10n.text("codex.network.checking")
        codexConnectionBanner = .init(activityID: activity.id, detail: checking, checkingSince: Date(), expiresAt: nil)
        presentTaskAlerts([codexConnectionNotice(id: id, activity: activity, detail: checking)])
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !self.stopped, self.codexConnectionBanner?.activityID == activity.id else { return }
            let detail = self.codexConnectionDetail(.localProxy, result: .responded(milliseconds: 180, status: 401))
            self.codexConnectionBanner = .init(activityID: activity.id, detail: detail, checkingSince: nil, expiresAt: nil)
            self.presentTaskAlerts([self.codexConnectionNotice(id: id, activity: activity, detail: detail)])
        }
    }
}
