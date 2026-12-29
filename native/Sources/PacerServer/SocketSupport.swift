import CPacerSockets
import Dispatch
import Foundation

enum SocketSupport {
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let maximumHeaderBytes = 64 * 1024

    // One monotonic deadline per request or response, including partial I/O.
    private static func remaining(_ deadline: DispatchTime) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline.uptimeNanoseconds else { return 0 }
        return Int32((deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
    }

    enum ReadResult: Sendable {
        case request(HTTPRequest)
        case invalid
        case disconnected
    }

    static func readRequest(_ fd: UInt) -> ReadResult {
        let deadline = DispatchTime.now() + .seconds(5)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maximumHeaderBytes {
            let timeout = remaining(deadline)
            guard timeout > 0 else { return .disconnected }
            let count = chunk.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                pacer_receive(fd, raw.baseAddress, Int32(raw.count), timeout)
            }
            guard count > 0 else { return .disconnected }
            let start = max(0, buffer.count - headerEnd.count + 1)
            buffer.append(contentsOf: chunk.prefix(Int(count)))
            if let end = buffer.range(of: headerEnd, in: start..<buffer.count) {
                guard end.upperBound <= maximumHeaderBytes,
                      let request = HTTPRequest.parse(buffer.prefix(end.lowerBound)) else { break }
                return .request(request)
            }
        }
        return .invalid
    }

    @discardableResult
    static func write(_ fd: UInt, _ data: Data) -> Bool {
        let deadline = DispatchTime.now() + .seconds(5)
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var sent = 0
            while sent < data.count {
                let timeout = remaining(deadline)
                guard timeout > 0 else { return false }
                let size = min(65_536, data.count - sent)
                let count = pacer_send(fd, base.advanced(by: sent), Int32(size), timeout)
                guard count > 0 else { return false }
                sent += Int(count)
            }
            return true
        }
    }
}
