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
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date) ?? Date.distantPast
        let created = attributes?[.creationDate] as? Date
        let identity = String((attributes?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        return PlatformFileMetadata(identity: identity, size: size, modified: modified, created: created,
                                    isRegularFile: !isDirectory.boolValue, isDirectory: isDirectory.boolValue)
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

    public func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        guard let before = metadata(url), before.isRegularFile else { throw CocoaError(.fileReadUnknown) }
        guard maximumBytes >= 0, before.size <= UInt64(maximumBytes), before.size < UInt64(Int.max) else {
            throw CocoaError(.fileReadTooLarge)
        }
        let data = try read(url, offset: 0, maximumBytes: Int(before.size) + 1)
        guard data.count == Int(before.size), let after = metadata(url), after == before else {
            throw CocoaError(.fileReadUnknown)
        }
        return data
    }

    public func regularTail(_ url: URL, stamp: PlatformFileMetadata, limit: Int) throws -> Data {
        guard stamp.isRegularFile else { throw CocoaError(.fileReadUnknown) }
        let count = Int(min(stamp.size, UInt64(max(0, limit))))
        let data = try read(url, offset: stamp.size - UInt64(count), maximumBytes: count)
        guard data.count == count, metadata(url) == stamp else { throw CocoaError(.fileReadUnknown) }
        return data
    }

    public func replace(_ url: URL, with data: Data) -> Bool {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent("." + url.lastPathComponent + "-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
    }
}
