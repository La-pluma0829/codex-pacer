import Foundation
import PacerCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif

/// Portable regular-file IO for the headless daemon. Reads do not follow the
/// final symbolic link on POSIX hosts.
public struct HeadlessFileSystem: PlatformFileSystem, RegularTailReader {
    public init() {}

    public func resolvedDirectory(_ url: URL) -> URL {
        url.resolvingSymlinksInPath()
    }

    public func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        guard url.isFileURL else { return nil }
        #if os(Windows)
        guard let path = url.withUnsafeFileSystemRepresentation({ pointer in
            pointer.map { String(cString: $0) }
        }) else { return nil }
        let flags = GetFileAttributesW(Array(path.utf16) + [0])
        guard flags != INVALID_FILE_ATTRIBUTES,
              followingSymbolicLinks || flags & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0 else { return nil }
        let isDirectory = flags & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date) ?? Date.distantPast
        let created = attributes?[.creationDate] as? Date
        let identity = String((attributes?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        return PlatformFileMetadata(identity: identity, size: size, modified: modified, created: created,
                                    isRegularFile: !isDirectory, isDirectory: isDirectory)
        #else
        var info = stat()
        let result = followingSymbolicLinks ? stat(url.path, &info) : lstat(url.path, &info)
        guard result == 0, info.st_size >= 0 else { return nil }
        #if os(macOS)
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        let created = Date(timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9)
        let change = Int64(info.st_ctimespec.tv_sec) * 10_000_000 + Int64(info.st_ctimespec.tv_nsec) / 100
        #else
        let modified = Date(timeIntervalSince1970: Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9)
        let created = Date(timeIntervalSince1970: Double(info.st_ctim.tv_sec) + Double(info.st_ctim.tv_nsec) / 1e9)
        let change = Int64(info.st_ctim.tv_sec) * 10_000_000 + Int64(info.st_ctim.tv_nsec) / 100
        #endif
        return PlatformFileMetadata(identity: "\(info.st_dev):\(info.st_ino)", size: UInt64(info.st_size),
            modified: modified, created: created,
            isRegularFile: (info.st_mode & S_IFMT) == S_IFREG, isDirectory: (info.st_mode & S_IFMT) == S_IFDIR,
            changeTicks: change)
        #endif
    }

    public func entries(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    }

    public func entries(in directory: URL, maximum: Int) throws -> [URL] {
        var failed = false
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles], errorHandler: { _, _ in failed = true; return false }) else {
            throw CocoaError(.fileReadUnknown)
        }
        var entries: [URL] = []
        for case let file as URL in enumerator {
            guard entries.count < maximum else { throw CocoaError(.fileReadTooLarge) }
            entries.append(file)
        }
        guard !failed else { throw CocoaError(.fileReadUnknown) }
        return entries
    }

    public func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: maximumBytes) ?? Data()
    }

    private func readRegular(_ url: URL, offset: UInt64, count: Int) throws -> Data {
        #if os(Windows)
        return try read(url, offset: offset, maximumBytes: count)
        #else
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
        #endif
    }

    public func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        guard let before = metadata(url), before.isRegularFile else { throw CocoaError(.fileReadUnknown) }
        guard maximumBytes >= 0, before.size <= UInt64(maximumBytes), before.size < UInt64(Int.max) else {
            throw CocoaError(.fileReadTooLarge)
        }
        let data = try readRegular(url, offset: 0, count: Int(before.size) + 1)
        guard data.count == Int(before.size), let after = metadata(url), after == before, after.changeTicks == before.changeTicks else {
            throw CocoaError(.fileReadUnknown)
        }
        return data
    }

    public func regularTail(_ url: URL, stamp: PlatformFileMetadata, limit: Int) throws -> Data {
        guard stamp.isRegularFile else { throw CocoaError(.fileReadUnknown) }
        let count = Int(min(stamp.size, UInt64(max(0, limit))))
        let data = try readRegular(url, offset: stamp.size - UInt64(count), count: count)
        guard data.count == count, metadata(url) == stamp else { throw CocoaError(.fileReadUnknown) }
        return data
    }

    // Monitoring must never persist Core state into the observed tree.
    public func replace(_ url: URL, with data: Data) -> Bool { false }
}
