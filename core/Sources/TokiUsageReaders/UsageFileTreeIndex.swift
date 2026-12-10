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
    /// `skipsUnreadableDirectories` drops directories that cannot be listed instead of failing,
    /// for best-effort probes; skipped directories are not cached, so strict callers still fail.
    public func files(
        in directory: URL,
        withExtensions extensions: Set<String>,
        maximumFileCount: Int? = nil,
        maximumEntryCount: Int? = nil,
        visitedEntryCount: inout Int,
        skipsUnreadableDirectories: Bool = false) throws -> [URL] {
        try Task.checkCancellation()
        let rootPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }

        guard try directoryStatus(atPath: rootPath) != nil else {
            trees[rootPath] = nil
            return []
        }

        let previous = trees[rootPath] ?? [:]
        var current: [String: DirectoryListing] = [:]
        var paths: [String] = []
        var pending = [rootPath]
        while let path = pending.popLast() {
            try Task.checkCancellation()
            guard let listing = try directoryListing(
                at: path,
                previous: previous,
                visitedEntryCount: visitedEntryCount,
                maximumEntryCount: maximumEntryCount,
                skipsUnreadableDirectories: skipsUnreadableDirectories && path != rootPath) else {
                continue
            }
            current[path] = listing

            let (nextEntryCount, overflow) = visitedEntryCount.addingReportingOverflow(listing.entryCount)
            if overflow {
                throw PiCompatibleReaderError.tooManyEntries(Int.max)
            }
            if let maximumEntryCount, nextEntryCount > maximumEntryCount {
                throw PiCompatibleReaderError.tooManyEntries(maximumEntryCount + 1)
            }
            visitedEntryCount = nextEntryCount

            paths += listing.filePaths.filter { extensions.contains(($0 as NSString).pathExtension) }
            pending += listing.subdirectoryPaths
        }
        trees[rootPath] = current

        if let maximumFileCount, paths.count > maximumFileCount {
            paths.removeLast(paths.count - maximumFileCount)
        }
        return paths.map { URL(fileURLWithPath: $0, isDirectory: false) }
    }

    private func directoryListing(
        at path: String,
        previous: [String: DirectoryListing],
        visitedEntryCount: Int,
        maximumEntryCount: Int?,
        skipsUnreadableDirectories: Bool) throws -> DirectoryListing? {
        do {
            guard let status = try directoryStatus(atPath: path), status.isDirectory else {
                throw PiCompatibleReaderError.unreadableFile(URL(fileURLWithPath: path))
            }
            if let cached = previous[path], cached.signature == status.signature {
                return cached
            }
            return try list(
                path,
                signature: status.signature,
                visitedEntryCount: visitedEntryCount,
                maximumEntryCount: maximumEntryCount)
        } catch PiCompatibleReaderError.unreadableFile(_) where skipsUnreadableDirectories {
            return nil
        }
    }

    private func list(
        _ path: String,
        signature: DirectorySignature,
        visitedEntryCount: Int,
        maximumEntryCount: Int?) throws -> DirectoryListing {
        let keys: Set<URLResourceKey> = [.isHiddenKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        var failedURL: URL?
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsSubdirectoryDescendants],
            errorHandler: { url, _ in
                failedURL = url
                return false
            }) else {
            throw PiCompatibleReaderError.unreadableFile(directoryURL)
        }

        var entryCount = 0
        var filePaths: [String] = []
        var subdirectoryPaths: [String] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            entryCount += 1
            let (totalEntryCount, overflow) = visitedEntryCount.addingReportingOverflow(entryCount)
            if overflow {
                throw PiCompatibleReaderError.tooManyEntries(Int.max)
            }
            if let maximumEntryCount, totalEntryCount > maximumEntryCount {
                throw PiCompatibleReaderError.tooManyEntries(maximumEntryCount + 1)
            }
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
        if let failedURL {
            throw PiCompatibleReaderError.unreadableFile(failedURL.standardizedFileURL)
        }
        return DirectoryListing(
            signature: signature,
            entryCount: entryCount,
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
