import Foundation

/// A completed local operation carries no conversation identity or turn state.
package struct LocalOperation: Equatable, Sendable {
    package enum Kind: String, Decodable { case exec, upload, localTool = "local_tool" }
    package enum Outcome: String, Decodable { case ok, error, ask }
    package let kind: Kind
    package let outcome: Outcome
    package let ended: Date
}

package protocol RegularTailReader: Sendable {
    func regularTail(_ url: URL, stamp: PlatformFileMetadata, limit: Int) throws -> Data
}

package enum GrokHarness {
    #if os(macOS)
    static let definition = LocalHarnessDefinition(
        descriptor: .init(id: .grok, name: "Grok Bot", symbol: "g.circle",
            brand: .init(dark: .init(0xDBE4EE), light: .init(0x39424E), accentLift: 0.81, accentLuminance: 0.24),
            website: URL(string: "https://grok.com/")),
        platforms: [.macOS], home: ".grokbot", dataFile: "local-exec-daemon.log", windowsExecutables: [],
        macApplicationNames: ["Grok Bot"], macBundleIdentifiers: ["com.anysphere.sand"], macTeamIdentifier: "DCNK4UB866",
        makeMonitor: { GrokMonitor(io: $0) })
    #endif

    private struct Span: Decodable {
        let event: String
        let frameKind: LocalOperation.Kind
        let outcome: LocalOperation.Outcome
        let startEpochMs: Int64
        let durationMs: Int64
    }

    package static func latest(in bytes: Data, truncated: Bool, now: Date) -> LocalOperation? {
        // Ignore partial records on either edge, including a write in flight.
        guard let last = bytes.lastIndex(of: 10) else { return nil }
        let lines = bytes[..<last].split(separator: 10, omittingEmptySubsequences: false)
        let decoder = JSONDecoder()
        var latest: LocalOperation?
        for line in lines.dropFirst(truncated ? 1 : 0) where line.first == 123 && line.count <= 16384 {
            guard let span = try? decoder.decode(Span.self, from: Data(line)),
                  span.event == "sand.local_exec_daemon.span", span.startEpochMs > 0,
                  (0...86_400_000).contains(span.durationMs) else { continue }
            let end = Date(timeIntervalSince1970: (Double(span.startEpochMs) + Double(span.durationMs)) / 1000)
            guard end <= now, end >= (latest?.ended ?? .distantPast) else { continue }
            latest = LocalOperation(kind: span.frameKind, outcome: span.outcome, ended: end)
        }
        return latest
    }
}

#if os(macOS)
actor GrokMonitor: LocalHarnessMonitor {
    private let io: LocalHarnessIO
    private var watcher: ActivityLogWatcher?
    private var home: URL?
    private var policy = ActivityRefreshPolicy.collapsed
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var stamp: PlatformFileMetadata?
    private var previous: HarnessActivity?

    init(io: LocalHarnessIO) { self.io = io }

    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        stop()
        self.home = home
        self.policy = policy
        self.publish = publish
        watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval, fileExtensions: nil) { [weak self] _ in
            Task { await self?.refresh() }
        }
        await refresh()
    }

    func refresh() async {
        guard let home, let publish else { return }
        let url = home.appendingPathComponent(GrokHarness.definition.dataFile)
        let directory = io.files.metadata(home)
        let file = directory?.isDirectory == true ? io.files.metadata(url) : nil
        watcher?.update(directory?.isDirectory == true ? [home, url] : [], interval: policy.interval)
        watcher?.poll(after: 60, requiresDiscovery: true)
        if let stamp, stamp == file { return }
        stamp = nil
        var snapshot = HarnessActivity(status: .missing)
        if let file {
            let limit = 256 * 1024
            if file.isRegularFile, let reader = io.files as? any RegularTailReader,
               let bytes = try? reader.regularTail(url, stamp: file, limit: limit) {
                snapshot.status = .ready
                snapshot.latestOperation = GrokHarness.latest(in: bytes, truncated: file.size > limit, now: io.now())
                stamp = file
            } else { snapshot.status = .unavailable }
        } else if directory?.isDirectory == false { snapshot.status = .unavailable }
        guard snapshot != previous else { return }
        previous = snapshot
        await publish(snapshot)
    }

    func updatePolicy(_ policy: ActivityRefreshPolicy) async {
        self.policy = policy
        await refresh()
    }

    func stop() {
        watcher?.stop()
        watcher = nil
        home = nil
        stamp = nil
        previous = nil
        publish = nil
    }
}
#endif

package struct GrokBoard: Sendable, Equatable {
    package struct Bot: Identifiable, Sendable, Equatable {
        package let id, name, role, status, task: String
        package let updated: Date?

        package var isActive: Bool { status == "active" }

        package var summary: String { task.isEmpty ? role : task }

        fileprivate var displayOrder: Int {
            switch status {
            case "active": 0
            case "scheduled": 1
            case "idle": 2
            default: 3
            }
        }
    }
    package let bots: [Bot]
    package let updated: Date?
    package let partial: Bool

    package var sortedBots: [Bot] {
        bots.sorted { $0.displayOrder < $1.displayOrder }
    }

    package var activeBots: [Bot] { bots.filter(\.isActive) }
    package var activeNames: [String] { activeBots.map(\.name) }

    package var compactLabel: String? {
        let names = activeNames
        guard let first = names.first else { return nil }
        return names.count == 1 ? first : "\(first) +\(names.count - 1)"
    }

    package static func read(home: URL, files: any PlatformFileSystem) -> Self? {
        guard files.metadata(home)?.isDirectory == true,
              let data = try? files.readRegularFile(home.appendingPathComponent("pacer-status.json"), maximumBytes: 256 << 10)
        else { return nil }
        return GrokHarness.board(data)
    }
}

extension GrokHarness {
    package static func board(_ data: Data) -> GrokBoard? {
        guard let doc = try? JSONFieldView.document(data, maximumBytes: 256 << 10),
              let root = try? doc.fields(["version", "updatedAt", "bots"]),
              root["version"] == nil || root["version"]?.integer() == 1 || root["version"]?.string() == "1",
              let rows = try? root["bots"]?.elements(maximumCount: 256) else { return nil }
        var seen = Set<String>()
        let bots = rows.compactMap { row -> GrokBoard.Bot? in
            guard let fields = try? row.fields(["id", "name", "role", "status", "currentTask", "updatedAt"]) else { return nil }
            func value(_ key: String, limit: Int = 256) -> String {
                fields[key]?.string(limit: limit)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let id = value("id"), name = value("name"), status = value("status").lowercased()
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return .init(id: id, name: name.isEmpty ? id : name, role: value("role", limit: 2048),
                         status: ["active", "idle", "scheduled"].contains(status) ? status : "unknown",
                         task: value("currentTask", limit: 8192), updated: SessionActivity.parseDate(value("updatedAt")))
        }
        return .init(bots: bots, updated: root["updatedAt"]?.string().flatMap(SessionActivity.parseDate),
                     partial: bots.count != rows.count)
    }
}
