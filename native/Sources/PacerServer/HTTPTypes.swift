import Foundation

struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data

    var authorization: String? { headers["authorization"] }
    var origin: String? { headers["origin"] }

    static func parse(_ data: Data) -> HTTPRequest? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.components(separatedBy: "\r\n\r\n")
        let headerText = parts[0]
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let bits = requestLine.split(separator: " ")
        guard bits.count >= 2 else { return nil }
        let rawPath = String(bits[1])
        let url = URL(string: "http://localhost\(rawPath)")
        var query: [String: String] = [:]
        URLComponents(url: url ?? URL(fileURLWithPath: "/"), resolvingAgainstBaseURL: false)?
            .queryItems?.forEach { query[$0.name] = $0.value ?? "" }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let body = parts.count > 1 ? Data(parts[1].utf8) : Data()
        let path = url?.path ?? rawPath
        return HTTPRequest(method: String(bits[0]), path: path, query: query, headers: headers, body: body)
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String]
    var body: Data

    func serialize() -> Data {
        var reason = "OK"
        switch status {
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 500: reason = "Internal Server Error"
        case 501: reason = "Not Implemented"
        default: break
        }
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        var fields = headers
        fields["Content-Length"] = String(body.count)
        fields["Connection"] = fields["Connection"] ?? "close"
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            header += "\(key): \(value)\r\n"
        }
        header += "\r\n"
        return Data(header.utf8) + body
    }
}
