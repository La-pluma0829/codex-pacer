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

    public var modeName: String { demo ? "demo" : sample ? "sample" : "live" }

    public var isLoopback: Bool {
        ["127.0.0.1", "::1", "localhost"].contains(host)
    }

    public func redactedDictionary() -> [String: Any] {
        [
            "host": host,
            "port": port,
            "authToken": authToken == nil ? NSNull() : "********",
            "authEnabled": authToken != nil,
            "providers": providers.filter { Self.defaultProviders.contains($0) },
            "enableDiagnostics": enableDiagnostics,
            "dataDirectory": dataDirectory == nil ? NSNull() : "<configured>",
            "logLevel": ["debug", "info", "error"].contains(logLevel) ? logLevel : "unknown",
            "logFormat": ["json", "text"].contains(logFormat) ? logFormat : "unknown",
            "logFile": logFile == nil ? NSNull() : "<configured>",
            "demo": demo,
            "sample": sample,
            "corsOrigins": corsOrigins.map { $0 == "*" ? "*" : "<configured>" },
            "pollInterval": pollInterval
        ]
    }
}

public enum HeadlessConfigError: Error, Equatable {
    case invalid(String)
    case nonLoopbackWithoutAuth
}

public enum HeadlessConfigLoader {
    // Match the IPv4 listener. Reject ambiguous octal, abbreviated and signed forms.
    public static func isValidHost(_ host: String) -> Bool {
        if host == "localhost" { return true }
        guard host.utf8.count <= 15 else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            guard let byte = UInt8(part) else { return false }
            return String(byte) == String(part)
        }
    }

    public static func load(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment,
                            allowExternal: Bool? = nil) throws -> HeadlessConfig {
        var config = HeadlessConfig()
        if let envConfig = environment["PACER_CONFIG"], !envConfig.isEmpty {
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
        guard isValidHost(config.host) else {
            throw HeadlessConfigError.invalid("Use an IPv4 address such as 127.0.0.1 or localhost.")
        }
        if !config.isLoopback && config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw HeadlessConfigError.nonLoopbackWithoutAuth
        }
        if let token = config.authToken, token.isEmpty || !token.utf8.allSatisfy({ (33...126).contains($0) }) {
            throw HeadlessConfigError.invalid("invalid bearer token")
        }
        // An explicit CLI bind remains an opt-in for existing scripts. The
        // manager must separately authorize it, even for generated --host flags.
        let cliConsent = !arguments.contains("--manage") &&
            (arguments.contains("--host") || arguments.contains("--allow-external"))
        let optedIn = allowExternal ?? cliConsent
        if !config.isLoopback && !optedIn {
            throw HeadlessConfigError.invalid("Non-loopback host requires explicit opt-in. Use external on in the manager or --allow-external for a headless config.")
        }
        guard (0.2...86400).contains(config.pollInterval) else {
            throw HeadlessConfigError.invalid("pollInterval must be between 0.2 and 86400 seconds")
        }
        if config.port < 0 || config.port > 65535 {
            throw HeadlessConfigError.invalid("port must be between 0 and 65535")
        }
        return config
    }

    // Decode the options as their declared types. A misspelled boolean or
    // malformed path must not silently enable live collection from the default home.
    private struct FileOptions: Decodable {
        var host, authToken, dataDir, logLevel, logFormat, logFile: String?
        var port, logMaxBytes: Int?
        var providers, corsOrigins: [String]?
        var enableDiagnostics, demo, sample: Bool?
        var pollInterval: Double?
    }

    public static func merge(file: URL, into base: HeadlessConfig) throws -> HeadlessConfig {
        let data = try HeadlessFileSystem().readRegularFile(file, maximumBytes: 1 << 20)
        let options = try JSONDecoder().decode(FileOptions.self, from: data)
        var config = base
        if let host = options.host { config.host = host }
        if let port = options.port { config.port = port }
        if let token = options.authToken { config.authToken = token.isEmpty ? nil : token }
        if let providers = options.providers { config.providers = providers }
        if let diagnostics = options.enableDiagnostics { config.enableDiagnostics = diagnostics }
        if let dataDir = options.dataDir, !dataDir.isEmpty {
            guard !dataDir.utf8.contains(0) else { throw HeadlessConfigError.invalid("invalid dataDir") }
            config.dataDirectory = URL(fileURLWithPath: dataDir, isDirectory: true)
        }
        if let logLevel = options.logLevel { config.logLevel = logLevel }
        if let logFormat = options.logFormat { config.logFormat = logFormat }
        if let logFile = options.logFile, !logFile.isEmpty {
            guard !logFile.utf8.contains(0) else { throw HeadlessConfigError.invalid("invalid logFile") }
            config.logFile = URL(fileURLWithPath: logFile)
        }
        if let maxBytes = options.logMaxBytes { config.logMaxBytes = maxBytes }
        if let demo = options.demo { config.demo = demo }
        if let sample = options.sample { config.sample = sample }
        if let origins = options.corsOrigins { config.corsOrigins = origins }
        if let interval = options.pollInterval { config.pollInterval = interval }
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
                guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                    throw HeadlessConfigError.invalid("missing value for \(arg)")
                }
                return arguments[index]
            }
            switch arg {
            case "--host": config.host = try value()
            case "--headless", "--manage", "--allow-external": break // Checked against the final host after merging.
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
            case "--live":
                config.demo = false
                config.sample = false
            case "--demo": config.demo = true
            case "--sample": config.sample = true
            case "--cors-origins":
                config.corsOrigins = try value().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "--help", "-h":
                throw HeadlessConfigError.invalid("help")
            default:
                throw HeadlessConfigError.invalid("unknown argument")
            }
            index += 1
        }
    }
}
