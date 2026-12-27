import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif canImport(WinSDK)
import WinSDK
#endif

enum SocketSupport {
    static func startup() {
        #if os(Windows)
        var data = WSADATA()
        _ = WSAStartup(0x0202, &data)
        #endif
    }

    static func closeSocket(_ fd: Int32) {
        #if os(Windows)
        closesocket(SOCKET(fd))
        #elseif canImport(Darwin)
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        _ = Glibc.close(fd)
        #endif
    }

    static func listen(host: String, port: Int) throws -> Int32 {
        startup()
        #if os(Windows)
        let fd = socket(Int32(AF_INET), Int32(SOCK_STREAM), Int32(IPPROTO_TCP.rawValue))
        guard fd != INVALID_SOCKET else { throw ServerError.bindFailed }
        var reuse: Int32 = 1
        withUnsafePointer(to: &reuse) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<Int32>.size) { value in
                _ = setsockopt(fd, Int32(SOL_SOCKET), Int32(SO_REUSEADDR), value, Int32(MemoryLayout<Int32>.size))
            }
        }
        var addr = sockaddr_in()
        addr.sin_family = ADDRESS_FAMILY(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr()
        if host == "0.0.0.0" {
            addr.sin_addr.S_un.S_addr = 0
        } else {
            _ = host.withCString { inet_pton(Int32(AF_INET), $0, &addr.sin_addr) }
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, WinSDK.listen(fd, 16) == 0 else { throw ServerError.bindFailed }
        return Int32(fd)
        #else
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw ServerError.bindFailed }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if os(macOS)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        if host == "0.0.0.0" {
            addr.sin_addr = in_addr(s_addr: 0)
        } else if inet_pton(AF_INET, host, &addr.sin_addr) != 1 {
            throw ServerError.bindFailed
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #if canImport(Darwin)
        let listening = Darwin.listen(fd, 16) == 0
        #else
        let listening = Glibc.listen(fd, 16) == 0
        #endif
        guard bindResult == 0, listening else { throw ServerError.bindFailed }
        return fd
        #endif
    }

    static func accept(_ server: Int32) -> Int32? {
        #if os(Windows)
        let client = WinSDK.accept(SOCKET(server), nil, nil)
        return client == INVALID_SOCKET ? nil : Int32(client)
        #else
        #if canImport(Darwin)
        let client = Darwin.accept(server, nil, nil)
        #else
        let client = Glibc.accept(server, nil, nil)
        #endif
        return client >= 0 ? client : nil
        #endif
    }

    static func read(_ fd: Int32, max: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: max)
        #if os(Windows)
        let n = recv(SOCKET(fd), &buffer, Int32(max), 0)
        #else
        #if canImport(Darwin)
        let n = Darwin.recv(fd, &buffer, max, 0)
        #else
        let n = Glibc.recv(fd, &buffer, max, 0)
        #endif
        #endif
        if n <= 0 { return nil }
        return Data(buffer.prefix(Int(n)))
    }

    static func write(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < data.count {
                #if os(Windows)
                let n = send(SOCKET(fd), base + sent, Int32(data.count - sent), 0)
                #else
                #if canImport(Darwin)
                let n = Darwin.send(fd, base + sent, data.count - sent, 0)
                #else
                let n = Glibc.send(fd, base + sent, data.count - sent, 0)
                #endif
                #endif
                if n <= 0 { break }
                sent += Int(n)
            }
        }
    }

    static func boundPort(_ fd: Int32) -> Int {
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if os(Windows)
                getsockname(SOCKET(fd), $0, &length)
                #elseif canImport(Darwin)
                Darwin.getsockname(fd, $0, &length)
                #else
                Glibc.getsockname(fd, $0, &length)
                #endif
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

#if canImport(Glibc)
private let sockStream = Int32(SOCK_STREAM.rawValue)
#elseif canImport(Darwin)
private let sockStream = SOCK_STREAM
#endif

enum ServerError: Error {
    case bindFailed
}
