import Foundation
import PacerCore

public struct APIErrorBody: Codable, Sendable {
    public var code: String
    public var message: String
    public var details: [String: String]
    public init(code: String, message: String, details: [String: String] = [:]) {
        self.code = code
        self.message = message
        self.details = details
    }
}

public struct APIEnvelope<T: Encodable>: Encodable {
    public var ok: Bool
    public var data: T?
    public var error: APIErrorBody?
    public static func success(_ data: T) -> APIEnvelope<T> { .init(ok: true, data: data, error: nil) }
    public static func failure(_ error: APIErrorBody) -> APIEnvelope<T> { .init(ok: false, data: nil, error: error) }
}

public struct HealthDTO: Codable, Sendable {
    public var status: String
    public var mode: String
    public var uptimeSeconds: Double
}

public struct MetaDTO: Codable, Sendable {
    public var name: String
    public var version: String
    public var apiVersion: String
    public var mode: String
    public var observer: String
    public var bind: String
    public var capabilities: [String: Bool]
}

public struct ProviderDTO: Codable, Sendable {
    public var id: String
    public var name: String
    public var available: Bool
    public var supported: Bool
    public var reason: String?
    public var capabilities: [String: Bool]
}

public struct ActivityDTO: Codable, Sendable, Equatable {
    public var id: String
    public var provider: String
    public var title: String?
    public var phase: String
    public var stage: String
    public var status: String
    public var waitingForApproval: Bool
    public var needsAttention: Bool
    public var model: String?
    public var effort: String?
    public var progress: Double?
    public var turnStartedAt: String?
    public var lastObserved: String?
    public var source: String
}

public struct AttentionDTO: Codable, Sendable, Equatable {

    public var id: String
    public var provider: String
    public var activityId: String
    public var kind: String
    public var detectedAt: String
}

public struct ActivitiesDTO: Codable, Sendable, Equatable {
    public var available: Bool
    public var reason: String?
    public var activities: [ActivityDTO]
    public var requests: [AttentionDTO]
}

public struct QuotaWindowDTO: Codable, Sendable, Equatable {
    public var id: String
    public var usedPercent: Double?
    public var remainingPercent: Double?
    public var durationMinutes: Int?
    public var resetsAt: String?
}

public struct QuotaDTO: Codable, Sendable, Equatable {
    public var provider: String
    public var available: Bool
    public var supported: Bool
    public var reason: String?
    public var capturedAt: String?
    public var windows: [QuotaWindowDTO]
}

public struct QuotasDTO: Codable, Sendable, Equatable {
    public var available: Bool
    public var reason: String?
    public var quotas: [QuotaDTO]
}

public struct HistoryRunDTO: Codable, Sendable {
    public var title: String
    public var start: String
    public var end: String
    public var finished: Bool
    public var inputTokens: Int?
    public var cachedTokens: Int?
    public var outputTokens: Int?
    public var totalTokens: Int?
}

public struct HistoryDTO: Codable, Sendable {
    public var available: Bool
    public var supported: Bool
    public var reason: String?
    public var partial: Bool
    public var provider: String
    public var runs: [HistoryRunDTO]
}

public struct GrokBotDTO: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var role: String
    public var status: String
    public var currentTask: String
    public var updatedAt: String?
}

public struct GrokBoardDTO: Codable, Sendable, Equatable {
    public var available: Bool
    public var supported: Bool
    public var reason: String?
    public var updatedAt: String?
    public var partial: Bool
    public var bots: [GrokBotDTO]
    public var latestOperation: [String: String]?
}

public struct DiagnosticsDTO: Codable, Sendable {
    public var enabled: Bool
    public var supported: Bool
    public var available: Bool
    public var reason: String?
    public var retryingThreads: Int
    public var probe: String?
}

public struct StreamEvent: Sendable {
    public var name: String
    public var payload: Data
}

public enum HeadlessJSON {
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    public static func encode<T: Encodable>(_ value: T) -> Data {
        (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    static func stamp(_ date: Date?) -> String? {
        guard let date else { return nil }
        return ISO8601DateFormatter().string(from: date)
    }

    static func activity(_ value: SessionActivity, requests: [PendingAttentionRequest]) -> ActivityDTO {
        let needs = value.phase == .waitingForInput || value.waitingForApproval ||
            requests.contains { $0.provider == value.provider && $0.threadID == value.threadID }
        return ActivityDTO(
            id: value.id,
            provider: value.provider.rawValue,
            title: HeadlessRedaction.redact(text: value.title ?? value.observedSessionLabel ?? ""),
            phase: value.phase.rawValue,
            stage: value.stage.rawValue,
            status: status(for: value, needsAttention: needs),
            waitingForApproval: value.waitingForApproval,
            needsAttention: needs,
            model: value.modelName,
            effort: value.reasoningEffort,
            progress: value.currentProgress.map { Double($0.percent) },
            turnStartedAt: stamp(value.turnStartedAt),
            lastObserved: stamp(value.lastObserved),
            source: value.sourceHost ?? "local"
        )
    }

    static func status(for value: SessionActivity, needsAttention: Bool) -> String {
        if needsAttention { return "needs_attention" }
        switch value.phase {
        case .running: return "running"
        case .waitingForInput: return "needs_attention"
        case .completed: return "completed"
        case .interrupted: return "interrupted"
        case .unknown: return "unknown"
        }
    }
}
