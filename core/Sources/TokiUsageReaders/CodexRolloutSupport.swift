import Foundation
import TokiDurableStorage
import TokiUsageCore

public let maximumCodexRolloutUsageCacheBytes = 256 * 1024 * 1024

public actor CodexRolloutUsageCache {
    public static let shared = CodexRolloutUsageCache()

    let cacheURL: URL
    private let updatesURL: URL
    private let maximumBytes: Int
    private let maximumUpdatesBytes: Int
    private var isLoaded = false
    private var entries: [String: CodexRolloutUsageCacheEntry] = [:]
    private var entryByteCounts: [String: Int] = [:]
    private var totalEntryBytes = 0
    private var activeBatches: [UUID: Set<String>] = [:]
    private var persistenceBatches: Set<UUID> = []
    private var hasValidBaseline = false
    private var hasPendingChanges = false
    private var dirtyPaths: Set<String> = []
    private var persistedChanges: [String: CodexRolloutUsageCacheChange] = [:]

    public init(
        cacheURL: URL = codexRolloutUsageCacheURL(),
        maximumBytes: Int = maximumCodexRolloutUsageCacheBytes) {
        precondition(maximumBytes >= 0)
        self.cacheURL = cacheURL
        updatesURL = cacheURL.appendingPathExtension("updates")
        self.maximumBytes = maximumBytes
        maximumUpdatesBytes = min(maximumBytes, 8 * 1024 * 1024)
    }

    func beginBatch(retaining paths: [String]) -> UUID {
        loadIfNeeded()
        let token = UUID()
        activeBatches[token] = Set(paths)
        return token
    }

    func endBatch(_ token: UUID) {
        loadIfNeeded()
        guard activeBatches.removeValue(forKey: token) != nil else { return }
        persistIfNeeded(allowActiveBatches: true)
    }

    /// Groups reader checkpoints across a bounded refresh without changing file retention.
    public func beginPersistenceBatch() -> UUID {
        let token = UUID()
        persistenceBatches.insert(token)
        return token
    }

    /// Closes a refresh group and flushes changes after the final group finishes.
    public func endPersistenceBatch(_ token: UUID) {
        guard persistenceBatches.remove(token) != nil else { return }
        persistIfNeeded(allowActiveBatches: true)
    }

    func dailyUsage(for url: URL) -> [String: CodexCachedDailyUsage]? {
        guard let cached = cachedEntry(for: url) else {
            return nil
        }

        return cached.dailyUsage
    }

    func dailyActivityTimestamps(for url: URL) -> [String: [TimeInterval]]? {
        guard let cached = cachedEntry(for: url) else {
            return nil
        }

        if cached.dailyActivityTimestamps.isEmpty,
           cached.dailyUsage.values.contains(where: { $0.totalTokens > 0 }) {
            return nil
        }

        return cached.dailyActivityTimestamps
    }

    func dailyTokenUsageEvents(for url: URL) -> [String: [CodexCachedTokenUsageEvent]]? {
        guard let cached = cachedEntry(for: url) else {
            return nil
        }

        if cached.dailyTokenUsageEvents.isEmpty,
           cached.dailyUsage.values.contains(where: { $0.totalTokens > 0 }) {
            return nil
        }

        return cached.dailyTokenUsageEvents
    }

    func cachedFileSize(for url: URL) -> Int? {
        loadIfNeeded()
        return entries[url.path]?.fileSize
    }

    func store(
        dailyUsage: [String: CodexCachedDailyUsage],
        dailyActivityTimestamps: [String: [TimeInterval]],
        dailyTokenUsageEvents: [String: [CodexCachedTokenUsageEvent]] = [:],
        processingState: CodexRolloutProcessingState? = nil,
        fileSignature: CodexFileSignature? = nil,
        for url: URL) {
        loadIfNeeded()

        guard let fileSignature = fileSignature ?? codexFileSignature(for: url) else { return }

        let entry = CodexRolloutUsageCacheEntry(
            fileSize: fileSignature.fileSize,
            modifiedAt: fileSignature.modifiedAt,
            timeZoneIdentifier: codexCacheTimeZoneIdentifier(),
            dailyUsage: dailyUsage,
            dailyActivityTimestamps: dailyActivityTimestamps,
            dailyTokenUsageEvents: dailyTokenUsageEvents,
            processingState: processingState)
        let path = url.path
        if admit(entry, for: path) {
            hasPendingChanges = true
            dirtyPaths.insert(path)
        } else {
            removeEntry(path: path)
        }
        persistIfNeeded()
    }
}

private extension CodexRolloutUsageCache {
    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true

        var loadedEntries: [String: CodexRolloutUsageCacheEntry] = [:]
        let cachePath = cacheURL.path
        if FileManager.default.fileExists(atPath: cachePath)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: cachePath)) != nil {
            // Read fresh metadata in case another cache instance replaced the snapshot.
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: cachePath),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let fileSize = attributes[.size] as? NSNumber,
                  fileSize.uint64Value <= UInt64(maximumBytes),
                  let data = try? Data(contentsOf: cacheURL),
                  data.count <= maximumBytes,
                  let decoded = try? JSONDecoder().decode(CodexRolloutUsageCacheFile.self, from: data) else {
                hasPendingChanges = true
                persistIfNeeded()
                return
            }
            hasValidBaseline = true
            loadedEntries = decoded.entries
        }

        if let updatesData = try? DurableFileIO.readPrivate(
            from: updatesURL,
            maximumByteCount: maximumUpdatesBytes),
            let updates = try? JSONDecoder().decode(
                CodexRolloutUsageCacheUpdates.self,
                from: updatesData) {
            persistedChanges = updates.changes
            for (path, change) in updates.changes {
                if let entry = change.entry {
                    loadedEntries[path] = entry
                } else {
                    loadedEntries[path] = nil
                }
            }
        }

        for path in loadedEntries.keys.sorted() {
            guard let entry = loadedEntries[path], admit(entry, for: path) else {
                hasPendingChanges = true
                dirtyPaths.insert(path)
                continue
            }
        }
    }

    private func cachedEntry(for url: URL) -> CodexRolloutUsageCacheEntry? {
        loadIfNeeded()

        guard let fileSignature = codexFileSignature(for: url),
              let cached = entries[url.path] else {
            return nil
        }
        guard cached.isCurrentSchema,
              cached.fileSize == fileSignature.fileSize,
              cached.modifiedAt == fileSignature.modifiedAt,
              cached.timeZoneIdentifier == codexCacheTimeZoneIdentifier() else {
            removeEntry(path: url.path)
            persistIfNeeded()
            return nil
        }

        return cached
    }

    /// Writes pending changes when persistence groups permit it, preserving reader checkpoints.
    private func persistIfNeeded(allowActiveBatches: Bool = false) {
        guard hasPendingChanges, persistenceBatches.isEmpty,
              allowActiveBatches || activeBatches.isEmpty else { return }

        do {
            if entries.isEmpty {
                hasValidBaseline = false
                try DurableFileIO.removeIfPresent(cacheURL)
                try DurableFileIO.removeIfPresent(updatesURL)
                persistedChanges.removeAll()
            } else {
                try persistEntries()
            }
            hasPendingChanges = false
            dirtyPaths.removeAll()
        } catch {
            // Pending changes stay dirty and are retried on the next persist.
        }
    }

    private func persistEntries() throws {
        for path in dirtyPaths {
            persistedChanges[path] = CodexRolloutUsageCacheChange(entry: entries[path])
        }

        if hasValidBaseline,
           FileManager.default.fileExists(atPath: cacheURL.path),
           let updatesData = encodedUpdates(),
           updatesData.count <= maximumUpdatesBytes {
            try DurableFileIO.writePrivate(updatesData, to: updatesURL)
            return
        }

        hasValidBaseline = false
        try writeCodexRolloutUsageCache(encodedCacheFile(), to: cacheURL, maximumBytes: maximumBytes)
        try DurableFileIO.removeIfPresent(updatesURL)
        hasValidBaseline = true
        persistedChanges.removeAll()
    }

    /// Uses the same budget for admission and persistence. Singleton encodings
    /// each include the JSON wrapper, so their sum bounds the combined snapshot.
    private func admit(_ entry: CodexRolloutUsageCacheEntry, for path: String) -> Bool {
        let retainedBytes = totalEntryBytes - (entryByteCounts[path] ?? 0)
        guard let byteCount = encodedByteCount(path: path, entry: entry),
              byteCount <= maximumBytes - retainedBytes else { return false }

        entries[path] = entry
        entryByteCounts[path] = byteCount
        totalEntryBytes = retainedBytes + byteCount
        return true
    }

    private func removeEntry(path: String) {
        guard entries.removeValue(forKey: path) != nil else { return }
        totalEntryBytes -= entryByteCounts.removeValue(forKey: path) ?? 0
        hasPendingChanges = true
        dirtyPaths.insert(path)
    }

    private func encodedByteCount(path: String, entry: CodexRolloutUsageCacheEntry) -> Int? {
        #if canImport(ObjectiveC)
            return autoreleasepool {
                try? JSONEncoder().encode(CodexRolloutUsageCacheFile(entries: [path: entry])).count
            }
        #else
            return try? JSONEncoder().encode(CodexRolloutUsageCacheFile(entries: [path: entry])).count
        #endif
    }

    private func encodedCacheFile() throws -> Data {
        #if canImport(ObjectiveC)
            return try autoreleasepool {
                try JSONEncoder().encode(CodexRolloutUsageCacheFile(entries: entries))
            }
        #else
            return try JSONEncoder().encode(CodexRolloutUsageCacheFile(entries: entries))
        #endif
    }

    /// Encodes bounded pending updates, releasing temporary Foundation objects before returning.
    private func encodedUpdates() -> Data? {
        // Per-entry encoded sizes include wrapper overhead, giving a conservative
        // bound before allocating the entire updates JSON representation.
        let estimatedBytes = persistedChanges.reduce(0) { total, change in
            total + (entryByteCounts[change.key] ?? change.key.utf8.count * 6 + 128)
        }
        guard estimatedBytes <= maximumUpdatesBytes else { return nil }
        #if canImport(ObjectiveC)
            return autoreleasepool {
                try? JSONEncoder().encode(CodexRolloutUsageCacheUpdates(changes: persistedChanges))
            }
        #else
            return try? JSONEncoder().encode(CodexRolloutUsageCacheUpdates(changes: persistedChanges))
        #endif
    }
}

extension CodexRolloutUsageCache {
    func dailySummary(
        for url: URL,
        includingDerivedData: Bool = true) -> CodexRolloutDailySummary {
        loadIfNeeded()

        guard let signature = codexFileSignature(for: url) else {
            return CodexRolloutDailySummary()
        }

        if let cached = entries[url.path],
           cached.isCurrentSchema,
           !includingDerivedData || cached.hasCompleteDerivedData,
           cached.fileSize == signature.fileSize,
           cached.modifiedAt == signature.modifiedAt,
           cached.processingState?.processedByteCount == cached.fileSize,
           cached.processingState?.fileIdentifier == signature.fileIdentifier,
           cached.timeZoneIdentifier == codexCacheTimeZoneIdentifier() {
            return cached.summary
        }

        if let cached = entries[url.path] {
            let preserveDerivedData = includingDerivedData || cached.hasCompleteDerivedData
            if let updated = codexRolloutDailySummaryByAppending(
                fromRolloutAt: url,
                signature: signature,
                cachedEntry: cached,
                includingDerivedData: preserveDerivedData) {
                guard !Task.isCancelled else { return cached.summary }
                store(
                    dailyUsage: updated.summary.dailyUsage,
                    dailyActivityTimestamps: updated.summary.dailyActivityTimestamps,
                    dailyTokenUsageEvents: updated.summary.dailyTokenUsageEvents,
                    processingState: updated.processingState,
                    fileSignature: signature,
                    for: url)
                return updated.summary
            }
        }

        let rebuilt = codexRolloutDailySummaryWithState(
            fromRolloutAt: url,
            signature: signature,
            includingDerivedData: true)
        guard !Task.isCancelled, rebuilt.didReadToEnd else {
            guard let cached = entries[url.path],
                  cached.isCurrentSchema,
                  cached.fileSize == signature.fileSize,
                  cached.modifiedAt == signature.modifiedAt,
                  cached.processingState?.processedByteCount == cached.fileSize,
                  cached.processingState?.fileIdentifier == signature.fileIdentifier,
                  cached.timeZoneIdentifier == codexCacheTimeZoneIdentifier() else {
                return CodexRolloutDailySummary()
            }
            return cached.summary
        }

        store(
            dailyUsage: rebuilt.summary.dailyUsage,
            dailyActivityTimestamps: rebuilt.summary.dailyActivityTimestamps,
            dailyTokenUsageEvents: rebuilt.summary.dailyTokenUsageEvents,
            processingState: rebuilt.processingState,
            fileSignature: signature,
            for: url)
        return rebuilt.summary
    }
}

public extension CodexRolloutUsageCache {
    /// Clears cached entries and batch state, then removes both persisted cache files.
    func reset() throws {
        isLoaded = true
        entries = [:]
        entryByteCounts = [:]
        totalEntryBytes = 0
        activeBatches = [:]
        persistenceBatches = []
        hasValidBaseline = false
        hasPendingChanges = false
        dirtyPaths = []
        persistedChanges = [:]

        try DurableFileIO.removeIfPresent(cacheURL)
        try DurableFileIO.removeIfPresent(updatesURL)
    }
}

struct CodexRolloutUsageCacheEntry: Codable {
    static let currentSchemaVersion = 4

    let schemaVersion: Int
    let fileSize: Int
    let modifiedAt: TimeInterval
    let timeZoneIdentifier: String
    let dailyUsage: [String: CodexCachedDailyUsage]
    let dailyActivityTimestamps: [String: [TimeInterval]]
    let dailyTokenUsageEvents: [String: [CodexCachedTokenUsageEvent]]
    let processingState: CodexRolloutProcessingState?

    var isCurrentSchema: Bool {
        schemaVersion == Self.currentSchemaVersion
    }

    init(
        fileSize: Int,
        modifiedAt: TimeInterval,
        timeZoneIdentifier: String,
        dailyUsage: [String: CodexCachedDailyUsage],
        dailyActivityTimestamps: [String: [TimeInterval]] = [:],
        dailyTokenUsageEvents: [String: [CodexCachedTokenUsageEvent]] = [:],
        processingState: CodexRolloutProcessingState? = nil) {
        schemaVersion = Self.currentSchemaVersion
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.timeZoneIdentifier = timeZoneIdentifier
        self.dailyUsage = dailyUsage
        self.dailyActivityTimestamps = dailyActivityTimestamps
        self.dailyTokenUsageEvents = dailyTokenUsageEvents
        self.processingState = processingState
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case fileSize
        case modifiedAt
        case timeZoneIdentifier
        case dailyUsage
        case dailyActivityTimestamps
        case dailyTokenUsageEvents
        case processingState
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        fileSize = try container.decode(Int.self, forKey: .fileSize)
        modifiedAt = try container.decode(TimeInterval.self, forKey: .modifiedAt)
        timeZoneIdentifier = try container.decode(String.self, forKey: .timeZoneIdentifier)
        dailyUsage = try container.decode([String: CodexCachedDailyUsage].self, forKey: .dailyUsage)
        dailyActivityTimestamps = try container.decodeIfPresent(
            [String: [TimeInterval]].self,
            forKey: .dailyActivityTimestamps) ?? [:]
        dailyTokenUsageEvents = try container.decodeIfPresent(
            [String: [CodexCachedTokenUsageEvent]].self,
            forKey: .dailyTokenUsageEvents) ?? [:]
        processingState = try container.decodeIfPresent(
            CodexRolloutProcessingState.self,
            forKey: .processingState)
    }

    var summary: CodexRolloutDailySummary {
        CodexRolloutDailySummary(
            dailyUsage: dailyUsage,
            dailyActivityTimestamps: dailyActivityTimestamps,
            dailyTokenUsageEvents: dailyTokenUsageEvents)
    }

    var hasCompleteDerivedData: Bool {
        let hasUsage = dailyUsage.values.contains { $0.totalTokens > 0 }
        return !hasUsage || (!dailyActivityTimestamps.isEmpty && !dailyTokenUsageEvents.isEmpty)
    }
}

struct CodexFileSignature {
    let fileSize: Int
    let modifiedAt: TimeInterval
    let fileIdentifier: UInt64?
}

func codexFileSignature(for url: URL) -> CodexFileSignature? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          let modifiedAt = attributes[.modificationDate] as? Date,
          let fileSize = (attributes[.size] as? NSNumber)?.intValue else {
        return nil
    }

    return CodexFileSignature(
        fileSize: fileSize,
        modifiedAt: modifiedAt.timeIntervalSince1970,
        fileIdentifier: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
}

public func codexRolloutUsageCacheURL(
    paths: LocalUsageReaderPaths = LocalUsageReaderPaths(),
    scope: LocalUsageCacheScope = .application) -> URL {
    paths.cacheDirectory(for: scope).appendingPathComponent("codex-rollout-cache.json")
}

func writeCodexRolloutUsageCache(
    _ data: Data,
    to url: URL,
    maximumBytes: Int = maximumCodexRolloutUsageCacheBytes) throws {
    guard data.count <= maximumBytes else {
        throw CodexRolloutUsageCacheError.tooLarge
    }
    let directory = url.deletingLastPathComponent()
    try DurableFileIO.preparePrivateDirectory(directory)
    try DurableFileIO.writePrivate(data, to: url)
}

enum CodexRolloutUsageCacheError: Error {
    case tooLarge
}

func codexDayKey(for date: Date, timeZone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let components = calendar.dateComponents([.year, .month, .day], from: date)
    return String(
        format: "%04d-%02d-%02d",
        components.year ?? 0,
        components.month ?? 0,
        components.day ?? 0)
}

func codexDayKey(for date: Date) -> String {
    codexDayKey(for: date, timeZone: TimeZone.autoupdatingCurrent)
}

func codexCacheTimeZoneIdentifier() -> String {
    TimeZone.autoupdatingCurrent.identifier
}

func dailyActiveSeconds(from timestamps: [Date]) -> [String: TimeInterval] {
    let groupedEvents = timestamps.reduce(into: [String: [ActivityTimeEvent<String>]]()) { result, timestamp in
        let dayKey = codexDayKey(for: timestamp)
        result[dayKey, default: []].append(
            ActivityTimeEvent(streamID: dayKey, timestamp: timestamp, key: nil))
    }

    return groupedEvents.reduce(into: [String: TimeInterval]()) { result, item in
        let (dayKey, events) = item
        let dayEnd = events
            .first
            .map { Calendar.current.startOfDay(for: $0.timestamp).addingTimeInterval(86400) }
        result[dayKey] = ActivityTimeEstimator.estimate(
            events: events,
            clippingEndDate: dayEnd).totalSeconds
    }
}

func dailyActivityTimestampValues(from timestamps: [Date]) -> [String: [TimeInterval]] {
    timestamps.reduce(into: [String: [TimeInterval]]()) { result, timestamp in
        let dayKey = codexDayKey(for: timestamp)
        result[dayKey, default: []].append(timestamp.timeIntervalSince1970)
    }
}

func dailyTokenUsageEvents(fromRolloutLines lines: [String]) -> [String: [CodexCachedTokenUsageEvent]] {
    codexRolloutDailySummary(fromSnapshots: codexRolloutSnapshots(fromRolloutLines: lines)).dailyTokenUsageEvents
}

func codexRolloutDailySummary(fromRolloutAt url: URL) -> CodexRolloutDailySummary {
    guard let signature = codexFileSignature(for: url) else {
        return CodexRolloutDailySummary()
    }
    return codexRolloutDailySummaryWithState(fromRolloutAt: url, signature: signature).summary
}

func codexRolloutDailySummary(fromSnapshots snapshots: [CodexTimedSnapshot]) -> CodexRolloutDailySummary {
    var summary = CodexRolloutDailySummary()
    _ = accumulateCodexSnapshots(snapshots, into: &summary, previousSnapshot: nil)
    recomputeCodexActiveSeconds(in: &summary)
    return summary
}
