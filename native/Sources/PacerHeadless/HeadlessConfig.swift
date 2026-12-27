import Foundation

public struct HeadlessConfig: Equatable, Sendable {
    public var host: String
    public var port: Int
    public var authToken: String?
    public var providers: [String]
    public var enableDiagnostics: Bool
    public var dataDirectory: URL?
    public var logLevel: String
    public var logFormat: String
    public var logFile: URL?
    public var logMaxBytes: Int
    public var demo: Bool
    public var sample: Bool
    public var corsOrigins: [String]
    public var pollInterval: TimeInterval
    public var configPath: URL?

    public static let defaultProviders = ["codex", "claude", "deepseek", "workbuddy", "antigravity", "grok"]

    public init(host: String = "127.0.0.1", port: Int = 18420, authToken: String? = nil,
                providers: [String] = HeadlessConfig.defaultProviders, enableDiagnostics: Bool = false,
                dataDirectory: URL? = nil, logLevel: String = "info", logFormat: String = "text",
                logFile: URL? = nil, logMaxBytes: Int = 1_048_576, demo: Bool = false, sample: Bool = false,
                corsOrigins: [String] = [], pollInterval: TimeInterval = 1, configPath: URL? = nil) {
        self.host = host
        self.port = port
        self.authToken = authToken?.isEmpty == true ? nil : authToken
        self.providers = providers
        self.enableDiagnostics = enableDiagnostics
        self.dataDirectory = dataDirectory
        self.logLevel = logLevel
        self.logFormat = logFormat
        self.logFile = logFile
        self.logMaxBytes = logMaxBytes
        self.demo = demo
        self.sample = sample
        self.corsOrigins = corsOrigins
        self.pollInterval = pollInterval
        self.configPath = configPath
    }

    public var isLoopback: Bool {
        ["127.0.0.1", "::1", "localhost"].contains(host)
    }

    public func redactedDictionary() -> [String: Any] {
        [
            "host": host,
            "port": port,
            "authToken": authToken == nil ? NSNull() : "********",
            "authEnabled": authToken != nil,
            "providers": providers,
            "enableDiagnostics": enableDiagnostics,
            "dataDirectory": dataDirectory == nil ? NSNull() : "<configured>",
            "logLevel": logLevel,
            "logFormat": logFormat,
            "logFile": logFile == nil ? NSNull() : "<configured>",
            "demo": demo,
            "sample": sample,
            "corsOrigins": corsOrigins,
            "pollInterval": pollInterval
        ]
    }
}

public enum HeadlessConfigError: Error, Equatable {
    case invalid(String)
    case nonLoopbackWithoutAuth
}

public enum HeadlessConfigLoader {
    public static func load(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) throws -> HeadlessConfig {
        var config = HeadlessConfig()
        if let envConfig = environment["PACER_CONFIG"], !envConfig.isEmpty {
            config = try merge(file: URL(fileURLWithPath: envConfig), into: config)
            config.configPath = URL(fileURLWithPath: envConfig)
        }
        applyEnvironment(environment, to: &config)
        try applyArguments(arguments, to: &config)
        if let path = config.configPath {
            config = try merge(file: path, into: HeadlessConfig())
            applyEnvironment(environment, to: &config)
            try applyArguments(arguments, to: &config)
            config.configPath = path
        }
        if config.demo && config.sample {
            throw HeadlessConfigError.invalid("Use either --demo or --sample, not both")
        }
        if !config.isLoopback && (config.authToken == nil || config.authToken?.isEmpty == true) {
            throw HeadlessConfigError.nonLoopbackWithoutAuth
        }
        if config.port < 0 || config.port > 65535 {
            throw HeadlessConfigError.invalid("port must be between 0 and 65535")
        }
        return config
    }

    public static func merge(file: URL, into base: HeadlessConfig) throws -> HeadlessConfig {
        let data = try Data(contentsOf: file)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HeadlessConfigError.invalid("config file must be a JSON object")
        }
        var config = base
        if let host = object["host"] as? String { config.host = host }
        if let port = object["port"] as? Int { config.port = port }
        if let token = object["authToken"] as? String { config.authToken = token.isEmpty ? nil : token }
        if let providers = object["providers"] as? [String] { config.providers = providers }
        if let diagnostics = object["enableDiagnostics"] as? Bool { config.enableDiagnostics = diagnostics }
        if let dataDir = object["dataDir"] as? String, !dataDir.isEmpty {
            config.dataDirectory = URL(fileURLWithPath: dataDir, isDirectory: true)
        }
        if let logLevel = object["logLevel"] as? String { config.logLevel = logLevel }
        if let logFormat = object["logFormat"] as? String { config.logFormat = logFormat }
        if let logFile = object["logFile"] as? String, !logFile.isEmpty {
            config.logFile = URL(fileURLWithPath: logFile)
        }
        if let maxBytes = object["logMaxBytes"] as? Int { config.logMaxBytes = maxBytes }
        if let demo = object["demo"] as? Bool { config.demo = demo }
        if let sample = object["sample"] as? Bool { config.sample = sample }
        if let origins = object["corsOrigins"] as? [String] { config.corsOrigins = origins }
        if let interval = object["pollInterval"] as? Double { config.pollInterval = interval }
        return config
    }

    private static func applyEnvironment(_ environment: [String: String], to config: inout HeadlessConfig) {
        if let host = environment["PACER_HOST"], !host.isEmpty { config.host = host }
        if let port = environment["PACER_PORT"], let value = Int(port) { config.port = value }
        if let token = environment["PACER_AUTH_TOKEN"], !token.isEmpty { config.authToken = token }
        if let providers = environment["PACER_PROVIDERS"], !providers.isEmpty {
            config.providers = providers.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        if let diagnostics = environment["PACER_ENABLE_DIAGNOSTICS"] {
            config.enableDiagnostics = ["1", "true", "yes"].contains(diagnostics.lowercased())
        }
        if let dataDir = environment["PACER_DATA_DIR"], !dataDir.isEmpty {
            config.dataDirectory = URL(fileURLWithPath: dataDir, isDirectory: true)
        }
        if let level = environment["PACER_LOG_LEVEL"], !level.isEmpty { config.logLevel = level }
        if environment["PACER_DEMO"] == "1" { config.demo = true }
        if environment["PACER_SAMPLE"] == "1" { config.sample = true }
        if let origins = environment["PACER_CORS_ORIGINS"], !origins.isEmpty {
            config.corsOrigins = origins.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    private static func applyArguments(_ arguments: [String], to config: inout HeadlessConfig) throws {
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            func value() throws -> String {
                index += 1
                guard index < arguments.count else { throw HeadlessConfigError.invalid("missing value for \(arg)") }
                return arguments[index]
            }
            switch arg {
            case "--host": config.host = try value()
            case "--port":
                guard let port = Int(try value()) else { throw HeadlessConfigError.invalid("invalid --port") }
                config.port = port
            case "--config":
                config.configPath = URL(fileURLWithPath: try value())
            case "--auth-token": config.authToken = try value()
            case "--providers":
                config.providers = try value().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "--enable-diagnostics": config.enableDiagnostics = true
            case "--data-dir": config.dataDirectory = URL(fileURLWithPath: try value(), isDirectory: true)
            case "--log-level": config.logLevel = try value()
            case "--log-format": config.logFormat = try value()
            case "--log-file": config.logFile = URL(fileURLWithPath: try value())
            case "--demo": config.demo = true
            case "--sample": config.sample = true
            case "--cors-origins":
                config.corsOrigins = try value().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "--help", "-h":
                throw HeadlessConfigError.invalid("help")
            default:
                if arg.hasPrefix("-") { throw HeadlessConfigError.invalid("unknown argument \(arg)") }
            }
            index += 1
        }
    }
}
