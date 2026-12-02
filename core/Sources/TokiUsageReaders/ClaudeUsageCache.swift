import Foundation
import TokiDurableStorage

// Reparse older entries through the bounded reader and its recording diagnostics.
private let claudeUsageCacheParserVersion = 4
public let maximumClaudeUsageCacheBytes = 256 * 1024 * 1024
// `{"entries":{}}` around the persisted entries.
private let claudeUsageCachePayloadEnvelopeBytes = 14

public actor ClaudeUsageCache {
    public static let shared = ClaudeUsageCache(cacheURL: claudeUsageCacheURL())

    private let cacheURL: URL
    private let maximumBytes: Int
    private var isLoaded = false
    private var entries: [String: ClaudeUsageCacheEntry] = [:]
    private var entryByteCounts: [String: Int] = [:]
    private var totalPayloadBytes = 0
    private var fileRecords: [String: ClaudeUsageFileRecords] = [:]
    /// Session, cwd, and model values repeat across thousands of records; share one copy each.
    private var internedStrings = Set<String>()
    private var inFlight: [String: Task<[ClaudeCachedUsageRecord], Error>] = [:]
    private var batchDepth = 0
    private var hasPendingChanges = false
    private var hasPersistRequest = false

    public init(
        cacheURL: URL,
        maximumBytes: Int = maximumClaudeUsageCacheBytes) {
        precondition(maximumBytes >= 0)
        self.cacheURL = cacheURL
        self.maximumBytes = maximumBytes
    }

    func beginBatch() async {
        loadIfNeeded()
        batchDepth += 1
    }

    func endBatch(persisting: Bool = true) async {
        loadIfNeeded()
        batchDepth = max(0, batchDepth - 1)
        // A persisting batch may finish while a non-persisting one is still open; honor it when the last ends.
        hasPersistRequest = hasPersistRequest || persisting
        guard batchDepth == 0, hasPersistRequest else { return }
        hasPersistRequest = false
        persistIfNeeded()
    }

    func records(for url: URL) -> ClaudeUsageFileRecords? {
        loadIfNeeded()

        guard let fileSignature = claudeFileSignature(for: url),
              let cached = entries[url.path],
              cached.parserVersion == claudeUsageCacheParserVersion,
              cached.fileSize == fileSignature.fileSize,
              cached.modifiedAt == fileSignature.modifiedAt else {
            removeEntry(path: url.path)
            return nil
        }

        return fileRecords[url.path]
    }

    func records(
        for url: URL,
        parsing parse: @escaping @Sendable () throws -> [ClaudeCachedUsageRecord]) async throws
        -> ClaudeUsageFileRecords {
        if let cached = records(for: url) { return cached }

        let path = url.path
        if let task = inFlight[path] {
            let parsed = try await task.value
            return fileRecords[path] ?? ClaudeUsageFileRecords(records: parsed)
        }

        let task = Task.detached { try parse() }
        inFlight[path] = task
        defer { inFlight[path] = nil }
        let parsed = try await task.value
        store(records: parsed, for: url)
        return fileRecords[path] ?? ClaudeUsageFileRecords(records: parsed)
    }

    func retainFiles(_ urls: Set<URL>) async {
        loadIfNeeded()
        let retainedPaths = Set(urls.map(\.path))
        for path in entries.keys where !retainedPaths.contains(path) {
            removeEntry(path: path)
        }
        persistIfNeeded()
    }

    func store(records: [ClaudeCachedUsageRecord], for url: URL) {
        loadIfNeeded()

        guard let fileSignature = claudeFileSignature(for: url) else { return }

        let entry = ClaudeUsageCacheEntry(
            parserVersion: claudeUsageCacheParserVersion,
            fileSize: fileSignature.fileSize,
            modifiedAt: fileSignature.modifiedAt,
            records: records)
        if admit(entry, at: url.path) {
            hasPendingChanges = true
        }
        persistIfNeeded()
    }

    public func reset() throws {
        entries = [:]
        fileRecords = [:]
        entryByteCounts = [:]
        totalPayloadBytes = 0
        batchDepth = 0
        hasPendingChanges = false
        hasPersistRequest = false
        isLoaded = true

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: cacheURL.path)
            || (try? fileManager.destinationOfSymbolicLink(atPath: cacheURL.path)) != nil else {
            return
        }
        let values = try cacheURL.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory != true else {
            throw ClaudeUsageCacheError.invalidCacheFile
        }
        try fileManager.removeItem(at: cacheURL)
    }

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true

        let data: Data?
        do {
            data = try DurableFileIO.readPrivate(
                from: cacheURL,
                maximumByteCount: maximumBytes)
        } catch {
            replaceInvalidCache()
            return
        }
        guard let data else { return }
        guard let decoded = try? JSONDecoder().decode(ClaudeUsageCacheFile.self, from: data) else {
            replaceInvalidCache()
            return
        }

        for path in decoded.entries.keys.sorted() {
            if let entry = decoded.entries[path], !admit(entry, at: path) {
                hasPendingChanges = true
            }
        }
        persistIfNeeded()
    }

    private func persistIfNeeded() {
        guard hasPendingChanges, batchDepth == 0 else { return }

        guard let data = encodedPayloadWithinLimit() else { return }
        do {
            try DurableFileIO.writePrivate(data, to: cacheURL)
        } catch {
            return
        }
        hasPendingChanges = false
    }

    private func encodedPayloadWithinLimit() -> Data? {
        while true {
            guard let data = try? JSONEncoder().encode(ClaudeUsageCacheFile(entries: entries)) else {
                return nil
            }
            if data.count <= maximumBytes { return data }
            // totalPayloadBytes is an upper bound on this size, so evicting here is
            // only a safety net; without it an oversized cache would never persist.
            guard let path = entries.keys.max() else { return nil }
            removeEntry(path: path)
        }
    }

    /// Bytes `"path":<entry>,` adds to the persisted object. `[path]` yields the
    /// key exactly as JSONEncoder escapes it; its brackets stand in for the
    /// colon and comma.
    private func payloadByteCount(path: String, entry: ClaudeUsageCacheEntry) -> Int? {
        let encoder = JSONEncoder()
        guard let entryData = try? encoder.encode(entry),
              let keyData = try? encoder.encode([path]) else {
            return nil
        }
        return entryData.count + keyData.count
    }

    private func replaceInvalidCache() {
        entries = [:]
        hasPendingChanges = true
        persistIfNeeded()
    }

    private func admit(_ entry: ClaudeUsageCacheEntry, at path: String) -> Bool {
        let retainedPayloadBytes = totalPayloadBytes - (entryByteCounts[path] ?? 0)
        guard let byteCount = payloadByteCount(path: path, entry: entry),
              claudeUsageCachePayloadEnvelopeBytes + retainedPayloadBytes + byteCount <= maximumBytes else {
            // Keep the admitted set stable when readers revisit paths in sorted order.
            return false
        }

        let records = entry.records.map { record in
            ClaudeCachedUsageRecord(
                lineIndex: record.lineIndex,
                timestamp: record.timestamp,
                requestId: record.requestId,
                sessionID: interned(record.sessionID),
                cwd: interned(record.cwd),
                messageID: record.messageID,
                model: interned(record.model),
                input: record.input,
                output: record.output,
                cacheRead: record.cacheRead,
                cacheWrite: record.cacheWrite,
                cacheWriteOneHour: record.cacheWriteOneHour)
        }
        entries[path] = ClaudeUsageCacheEntry(
            parserVersion: entry.parserVersion,
            fileSize: entry.fileSize,
            modifiedAt: entry.modifiedAt,
            records: records)
        fileRecords[path] = ClaudeUsageFileRecords(records: records)
        entryByteCounts[path] = byteCount
        totalPayloadBytes = retainedPayloadBytes + byteCount
        return true
    }

    private func interned(_ value: String?) -> String? {
        value.map { internedStrings.insert($0).memberAfterInsert }
    }

    private func removeEntry(path: String) {
        guard entries.removeValue(forKey: path) != nil else { return }
        fileRecords[path] = nil
        totalPayloadBytes -= entryByteCounts.removeValue(forKey: path) ?? 0
        hasPendingChanges = true
    }
}

/// One transcript's usage records plus what readers need to skip it without scanning them.
struct ClaudeUsageFileRecords {
    let records: [ClaudeCachedUsageRecord]
    let timestampBounds: ClosedRange<TimeInterval>?
    let sessionIDs: Set<String>
    /// Records without a session ID fall back to the path-derived session ID.
    let hasRecordWithoutSessionID: Bool

    init(records: [ClaudeCachedUsageRecord]) {
        self.records = records
        var bounds: ClosedRange<TimeInterval>?
        var sessionIDs = Set<String>()
        var hasRecordWithoutSessionID = false
        for record in records {
            let timestamp = record.timestamp
            bounds = bounds.map { min($0.lowerBound, timestamp)...max($0.upperBound, timestamp) }
                ?? timestamp...timestamp
            if let sessionID = record.sessionID {
                sessionIDs.insert(sessionID)
            } else {
                hasRecordWithoutSessionID = true
            }
        }
        timestampBounds = bounds
        self.sessionIDs = sessionIDs
        self.hasRecordWithoutSessionID = hasRecordWithoutSessionID
    }

    /// False only when no record can fall in `[startDate, endDate)`.
    func mayContainRecords(from startDate: Date, to endDate: Date) -> Bool {
        guard let timestampBounds else { return false }
        return Date(timeIntervalSince1970: timestampBounds.upperBound) >= startDate
            && Date(timeIntervalSince1970: timestampBounds.lowerBound) < endDate
    }
}

private struct ClaudeUsageCacheFile: Codable {
    let entries: [String: ClaudeUsageCacheEntry]
}

private struct ClaudeUsageCacheEntry: Codable {
    let parserVersion: Int?
    let fileSize: Int
    let modifiedAt: TimeInterval
    let records: [ClaudeCachedUsageRecord]

    init(
        parserVersion: Int? = nil,
        fileSize: Int,
        modifiedAt: TimeInterval,
        records: [ClaudeCachedUsageRecord]) {
        self.parserVersion = parserVersion
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.records = records
    }
}

struct ClaudeCachedUsageRecord: Codable {
    let lineIndex: Int
    let timestamp: TimeInterval
    let requestId: String?
    let sessionID: String?
    let cwd: String?
    let messageID: String?
    let model: String?
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite: Int
    let cacheWriteOneHour: Int

    init(
        lineIndex: Int,
        timestamp: TimeInterval,
        requestId: String?,
        sessionID: String? = nil,
        cwd: String? = nil,
        messageID: String?,
        model: String?,
        input: Int,
        output: Int,
        cacheRead: Int,
        cacheWrite: Int,
        cacheWriteOneHour: Int = 0) {
        self.lineIndex = lineIndex
        self.timestamp = timestamp
        self.requestId = requestId
        self.sessionID = sessionID
        self.cwd = cwd
        self.messageID = messageID
        self.model = model
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.cacheWriteOneHour = cacheWriteOneHour
    }
}

private struct ClaudeFileSignature {
    let fileSize: Int
    let modifiedAt: TimeInterval
}

private func claudeFileSignature(for url: URL) -> ClaudeFileSignature? {
    guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
          let modifiedAt = values.contentModificationDate,
          let fileSize = values.fileSize else {
        return nil
    }

    return ClaudeFileSignature(
        fileSize: fileSize,
        modifiedAt: modifiedAt.timeIntervalSince1970)
}

private enum ClaudeUsageCacheError: Error {
    case invalidCacheFile
}

public func claudeUsageCacheURL(
    paths: LocalUsageReaderPaths = LocalUsageReaderPaths(),
    scope: LocalUsageCacheScope = .application) -> URL {
    paths.cacheDirectory(for: scope).appendingPathComponent("claude-usage-cache.json")
}
