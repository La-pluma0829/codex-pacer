import Foundation

struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]

    var authorization: String? { headers["authorization"] }
    var origin: String? { headers["origin"] }

    private static func token(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                "!#$%&'*+-.^_`|~".utf8.contains($0)
        }
    }

    static func parse(_ data: Data) -> HTTPRequest? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let bits = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard bits.count == 3, token(bits[0]), bits[1].hasPrefix("/"),
              bits[1].utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 }),
              bits[2] == "HTTP/1.1" || bits[2] == "HTTP/1.0" else { return nil }
        let target = bits[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard String(target[0]).removingPercentEncoding != nil else { return nil }
        var query: [String: String] = [:]
        if target.count == 2 {
            for pair in target[1].split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = String(parts[0]).removingPercentEncoding,
                      let value = (parts.count == 2 ? String(parts[1]) : "").removingPercentEncoding else { return nil }
                query[name] = value
            }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), token(line[..<colon]) else { return nil }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...]
            guard headers[key] == nil, value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
            headers[key] = value.trimmingCharacters(in: .whitespaces)
        }
        // All supported requests are bodyless, with exactly one request per connection.
        guard bits[2] == "HTTP/1.0" || headers["host"]?.isEmpty == false,
              headers["transfer-encoding"] == nil,
              (headers["content-length"] ?? "0") == "0" else { return nil }
        return HTTPRequest(method: String(bits[0]), path: String(target[0]), query: query, headers: headers)
    }
}

struct HTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    func serialize() -> Data {
        var reason = "OK"
        switch status {
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 500: reason = "Internal Server Error"
        case 501: reason = "Not Implemented"
        case 503: reason = "Service Unavailable"
        default: break
        }
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        var fields = headers
        if status != 204 { fields["Content-Length"] = String(body.count) }
        fields["Connection"] = fields["Connection"] ?? "close"
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            header += "\(key): \(value)\r\n"
        }
        header += "\r\n"
        return Data(header.utf8) + body
    }
}
