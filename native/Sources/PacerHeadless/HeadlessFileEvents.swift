import Foundation
import PacerCore

/// Polling watcher used when the host has no vnode/kqueue adapter.
public struct HeadlessFileEvents: ActivityFileEvents {
    public init() {}
    public func watch(_ url: URL, isDirectory: Bool,
                      changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? {
        HeadlessFileWatch(url: url, isDirectory: isDirectory, changed: changed)
    }
}

private final class HeadlessFileWatch: ActivityFileWatch, @unchecked Sendable {
    private let timer: DispatchSourceTimer
    private var last: Date?
    init(url: URL, isDirectory: Bool, changed: @escaping @Sendable (ActivityFileEvent) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "pacer.headless.watch", qos: .utility))
        self.timer = timer
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
            if stamp != self?.last {
                self?.last = stamp
                changed(ActivityFileEvent(requiresDiscovery: isDirectory, invalidated: stamp == nil))
            }
        }
        timer.resume()
    }
    func stop() { timer.cancel() }
    deinit { timer.cancel() }
}

final class HeadlessNullProcess: ChildProcessConnection, @unchecked Sendable {
    var isRunning: Bool { false }
    var terminationStatus: Int32? { 1 }
    func write(_ data: Data) throws { throw CocoaError(.featureUnsupported) }
    func errorMessage() -> String { "unsupported" }
    var exited: ShutdownSignal { ShutdownSignal() }
    var ioClosed: ShutdownSignal { ShutdownSignal() }
    func close() {}
    func terminateImmediately() {}
}

struct HeadlessNullLauncher: HelperProcessLauncher {
    func launch(_ request: ChildProcessRequest, output: @escaping @Sendable (Data) async -> Void,
                ended: @escaping @Sendable () async -> Void) throws -> any ChildProcessConnection {
        throw CocoaError(.featureUnsupported)
    }
}

struct HeadlessNullTelemetry: TelemetryTransport {
    func listen(port: UInt16, backlog: Int,
                accepted: @escaping @Sendable (any TelemetryConnection) -> Void) throws -> any TelemetryListener {
        throw TelemetryTransportFailure.unavailable
    }
}
