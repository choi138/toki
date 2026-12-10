import Foundation

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Remembers the files under a directory tree so repeated discovery reopens only directories
/// whose identity or modification time changed. Creating, removing, or renaming an entry
/// updates its parent directory's modification time while appending to a file does not, so
/// the result matches `findUsageFiles` without listing every directory on each call.
public final class UsageFileTreeIndex: @unchecked Sendable {
    public static let shared = UsageFileTreeIndex()

    private struct DirectorySignature: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int
    }

    private struct DirectoryListing {
        let signature: DirectorySignature
        let entryCount: Int
        let filePaths: [String]
        let subdirectoryPaths: [String]
    }

    private let lock = NSLock()
    private var trees: [String: [String: DirectoryListing]] = [:]

    public init() {}

    /// Same filtering, limits, and errors as `findUsageFiles`. Each call returns fresh URLs so
    /// resource values callers read from them are never served from an earlier call's cache.
    public func files(
        in directory: URL,
        withExtensions extensions: Set<String>,
        maximumFileCount: Int? = nil,
        maximumEntryCount: Int? = nil,
        visitedEntryCount: inout Int) throws -> [URL] {
        try Task.checkCancellation()
        let rootPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }

        let rootStatus = try directoryStatus(atPath: rootPath)
        guard let rootStatus else {
            trees[rootPath] = nil
            return []
        }
        guard rootStatus.isDirectory else {
            throw PiCompatibleReaderError.unreadableFile(URL(fileURLWithPath: rootPath))
        }

        let previous = trees[rootPath] ?? [:]
        var current: [String: DirectoryListing] = [:]
        var paths: [String] = []
        var pending = [(path: rootPath, signature: rootStatus.signature)]
        while let next = pending.popLast() {
            try Task.checkCancellation()
            let listing: DirectoryListing = if let cached = previous[next.path], cached.signature == next.signature {
                cached
            } else {
                try list(next.path, signature: next.signature)
            }
            current[next.path] = listing

            let (nextEntryCount, overflow) = visitedEntryCount.addingReportingOverflow(listing.entryCount)
            if overflow {
                throw PiCompatibleReaderError.tooManyEntries(Int.max)
            }
            if let maximumEntryCount, nextEntryCount > maximumEntryCount {
                throw PiCompatibleReaderError.tooManyEntries(maximumEntryCount + 1)
            }
            visitedEntryCount = nextEntryCount

            paths += listing.filePaths.filter { extensions.contains(($0 as NSString).pathExtension) }
            for subdirectoryPath in listing.subdirectoryPaths {
                guard let status = try directoryStatus(atPath: subdirectoryPath), status.isDirectory else {
                    throw PiCompatibleReaderError.unreadableFile(URL(fileURLWithPath: subdirectoryPath))
                }
                pending.append((path: subdirectoryPath, signature: status.signature))
            }
        }
        trees[rootPath] = current

        if let maximumFileCount, paths.count > maximumFileCount {
            paths.removeLast(paths.count - maximumFileCount)
        }
        return paths.map { URL(fileURLWithPath: $0, isDirectory: false) }
    }

    private func list(_ path: String, signature: DirectorySignature) throws -> DirectoryListing {
        let keys: Set<URLResourceKey> = [.isHiddenKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: path, isDirectory: true),
                includingPropertiesForKeys: Array(keys),
                options: [])
        } catch {
            throw PiCompatibleReaderError.unreadableFile(URL(fileURLWithPath: path))
        }

        var filePaths: [String] = []
        var subdirectoryPaths: [String] = []
        for url in entries {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch {
                throw PiCompatibleReaderError.unreadableFile(url.standardizedFileURL)
            }
            guard values.isHidden != true,
                  !url.lastPathComponent.hasPrefix("."),
                  values.isSymbolicLink != true else {
                continue
            }
            if values.isDirectory == true {
                subdirectoryPaths.append(url.standardizedFileURL.path)
            } else if values.isRegularFile == true {
                filePaths.append(url.standardizedFileURL.path)
            }
        }
        return DirectoryListing(
            signature: signature,
            entryCount: entries.count,
            filePaths: filePaths,
            subdirectoryPaths: subdirectoryPaths)
    }

    private func directoryStatus(atPath path: String) throws -> (isDirectory: Bool, signature: DirectorySignature)? {
        var status = stat()
        guard path.withCString({ stat($0, &status) }) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw PiCompatibleReaderError.unreadableFile(URL(fileURLWithPath: path))
        }
        #if os(Linux)
            let modified = status.st_mtim
        #else
            let modified = status.st_mtimespec
        #endif
        return (
            isDirectory: (status.st_mode & S_IFMT) == S_IFDIR,
            signature: DirectorySignature(
                inode: UInt64(status.st_ino),
                seconds: Int(modified.tv_sec),
                nanoseconds: Int(modified.tv_nsec)))
    }
}
