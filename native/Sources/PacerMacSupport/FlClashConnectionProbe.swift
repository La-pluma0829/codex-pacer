import Foundation

/// An existing FlClash controller is optional. Only a connection owned by the
/// local Codex app and aimed at the observed service can identify a route.
enum FlClashConnectionProbe {
    struct Connection: Decodable {
        struct Metadata: Decodable {
            let host: String?
            let destinationPort: String?
            let processPath: String?
        }
        let metadata: Metadata
        let chains: [String]
    }

    private struct Connections: Decodable { let connections: [Connection]? }
    private struct Proxy: Decodable {
        let type: String
        let all: [String]?
    }
    private struct Delay: Decodable { let delay: Int }
    private struct Controller {
        let port: Int
        let secret: String?

        func get(_ path: String, query: [URLQueryItem] = [], timeout: TimeInterval) async throws -> Data {
            var url = URLComponents()
            url.scheme = "http"
            url.host = "127.0.0.1"
            url.port = port
            url.percentEncodedPath = path
            if !query.isEmpty { url.queryItems = query }
            guard let endpoint = url.url else { throw URLError(.badURL) }
            var request = URLRequest(url: endpoint)
            if let secret { request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }

            let config = MacCodexConnectionProbe.configuration(timeout: timeout)
            config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0]
            let session = URLSession(configuration: config, delegate: MacCodexConnectionProbe.NoRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1_048_576 else {
                throw URLError(.badServerResponse)
            }
            return data
        }

        static func installed() -> Self? {
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/com.follow.clash/config.yaml")
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize, size <= 1_048_576,
                  let contents = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            var controller: String?
            var secret: String?
            for line in contents.split(separator: "\n") {
                if line.hasPrefix("external-controller:") { controller = scalar(line.dropFirst("external-controller:".count)) }
                if line.hasPrefix("secret:") { secret = scalar(line.dropFirst("secret:".count)) }
            }
            guard let controller, controller.hasPrefix("127.0.0.1:"),
                  let port = Int(controller.dropFirst("127.0.0.1:".count)), (1...65535).contains(port) else { return nil }
            return Self(port: port, secret: secret)
        }

        /// Accept the simple scalars FlClash writes. Complex YAML fails closed.
        private static func scalar(_ value: Substring) -> String? {
            var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let quote = text.first, quote == "'" || quote == "\"" {
                guard text.count >= 2, text.last == quote else { return nil }
                text = String(text.dropFirst().dropLast())
            }
            guard !text.isEmpty, text.utf8.count <= 512,
                  text.unicodeScalars.allSatisfy({ (33...126).contains($0.value) && !"'\\\"#[]{}".unicodeScalars.contains($0) })
            else { return nil }
            return text
        }
    }

    struct Node {
        private let measureDelay: (URL) async -> MacCodexConnectionProbe.Result

        fileprivate init(_ measureDelay: @escaping (URL) async -> MacCodexConnectionProbe.Result) {
            self.measureDelay = measureDelay
        }

        func measure(url: URL) async -> MacCodexConnectionProbe.Result { await measureDelay(url) }
    }

    static func node(for endpoint: URL) async -> Node? {
        guard let host = endpoint.host, let controller = Controller.installed(),
              let data = try? await controller.get("/connections", timeout: 1),
              let list = try? JSONDecoder().decode(Connections.self, from: data),
              let name = uniqueNode(in: list.connections ?? [], host: host) else { return nil }
        let characters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: characters) else { return nil }
        let path = "/proxies/" + encoded
        guard let definition = try? await controller.get(path, timeout: 1),
              let proxy = try? JSONDecoder().decode(Proxy.self, from: definition),
              proxy.all == nil,
              !["direct", "reject", "rejectdrop", "pass", "compatible", "relay"].contains(proxy.type.lowercased()) else { return nil }
        return Node { url in
            do {
                let data = try await controller.get(path + "/delay", query: [
                    .init(name: "url", value: url.absoluteString),
                    .init(name: "timeout", value: "4500"),
                    .init(name: "expected", value: "200-499"),
                ], timeout: 5)
                let delay = try JSONDecoder().decode(Delay.self, from: data).delay
                return .responded(milliseconds: delay, status: nil)
            } catch let error as URLError where error.code == .timedOut {
                return .timedOut
            } catch {
                return .failed
            }
        }
    }

    static func uniqueNode(in connections: [Connection], host: String) -> String? {
        let names = Set(connections.compactMap { connection -> String? in
            let metadata = connection.metadata
            guard metadata.host?.lowercased() == host.lowercased(), metadata.destinationPort == "443",
                  let path = metadata.processPath,
                  path.hasPrefix("/Applications/ChatGPT.app/Contents/") || path.hasPrefix("/Applications/Codex.app/Contents/"),
                  path.hasSuffix("/codex") || path.hasSuffix("/ChatGPT") || path.hasSuffix("/Codex"),
                  let name = connection.chains.first, !name.isEmpty, name.utf8.count <= 512 else { return nil }
            return name
        })
        return names.count == 1 ? names.first : nil
    }
}
