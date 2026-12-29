import Foundation

/// Package-visible constructors so the headless host can reuse local monitors
/// without taking ownership of GUI lifecycle or hook installation.
package enum CoreHarnessBridge {
    package static func monitor(id: String, io: LocalHarnessIO) -> (any LocalHarnessMonitor)? {
        switch id {
        case "workbuddy": return WorkBuddyHarness.china.makeMonitor(io)
        case "workbuddy-ai": return WorkBuddyHarness.international.makeMonitor(io)
        case "antigravity": return AntigravityHarness.definition.makeMonitor(io)
        default: return nil
        }
    }

    package static func antigravityHome(userHome: URL) -> URL {
        userHome.appendingPathComponent(".gemini/antigravity", isDirectory: true)
    }
}
