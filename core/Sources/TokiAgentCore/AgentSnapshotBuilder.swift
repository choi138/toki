import Foundation
import TokiSyncProtocol
import TokiUsageCore
import TokiUsageReaders

protocol AgentSnapshotBuilding {
    func build(configuration: AgentConfiguration, now: Date) async throws -> RemoteUsageSnapshot
    func contentDigest(_ snapshot: RemoteUsageSnapshot) throws -> String
    func prepareForSync() async throws
    func validateSourceMounts() throws
    func resetCaches() async throws
    func sourceSignature(configuration: AgentConfiguration, now: Date) async throws -> String?
}

extension AgentSnapshotBuilding {
    func prepareForSync() async throws {}

    func validateSourceMounts() throws {}

    func resetCaches() async throws {}

    func sourceSignature(configuration _: AgentConfiguration, now _: Date) async throws -> String? {
        nil
    }
}

struct AgentSnapshotBuilder: AgentSnapshotBuilding {
    private let homeDirectory: URL
    private let environment: [String: String]
    private let rolloutUsageCache: CodexRolloutUsageCache
    private let claudeUsageCache: ClaudeUsageCache
    private let readerDescriptors: [LocalUsageReaderDescriptor]
    private let eventLimits: AgentSnapshotEventLimits
    private let snapshotLimits: AgentSnapshotBuildLimits
    private let deferredEventRecheck: AgentDeferredEventRecheck
    private let retentionTimeZone: TimeZone
    private let agentHermesLedgerURL: URL
    private let sourceMountMonitor: AgentSourceMountMonitor

    init(
        home: URL = homeDir(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        rolloutUsageCache: CodexRolloutUsageCache? = nil,
        claudeUsageCache: ClaudeUsageCache? = nil,
        readerDescriptors: [LocalUsageReaderDescriptor]? = nil,
        eventLimits: AgentSnapshotEventLimits = .protocolMaximum,
        snapshotLimits: AgentSnapshotBuildLimits = .default,
        deferredEventRecheck: AgentDeferredEventRecheck = AgentDeferredEventRecheck(),
        retentionTimeZone: TimeZone = TimeZone(secondsFromGMT: 0) ?? .current,
        sourceMountInfoProvider: @escaping AgentSourceMountMonitor.MountInfoProvider =
            AgentSourceMountMonitor.currentProcessMountInfo) {
        let paths = LocalUsageReaderPaths(homeDirectory: home, environment: environment)
        let resolvedRolloutUsageCache = rolloutUsageCache
            ?? CodexRolloutUsageCache(
                cacheURL: paths.agentCacheDirectory.appendingPathComponent("codex-rollout-cache.json"))
        let resolvedClaudeUsageCache = claudeUsageCache
            ?? ClaudeUsageCache(cacheURL: claudeUsageCacheURL(paths: paths, scope: .agent))
        let agentLedgerURL = hermesUsageLedgerURL(paths: paths, scope: .agent)
        let resolvedHermesUsageLedger = HermesUsageLedger(fileURL: agentLedgerURL)

        homeDirectory = home
        self.environment = environment
        self.rolloutUsageCache = resolvedRolloutUsageCache
        self.claudeUsageCache = resolvedClaudeUsageCache
        self.snapshotLimits = snapshotLimits
        self.retentionTimeZone = retentionTimeZone
        agentHermesLedgerURL = agentLedgerURL
        let resolvedReaderDescriptors: [LocalUsageReaderDescriptor] = if let readerDescriptors {
            readerDescriptors
        } else {
            LocalUsageReaderRegistry.agentDescriptors(
                home: home,
                environment: environment,
                codexRolloutUsageCache: resolvedRolloutUsageCache,
                claudeUsageCache: resolvedClaudeUsageCache,
                hermesUsageLedger: resolvedHermesUsageLedger)
        }
        self.readerDescriptors = resolvedReaderDescriptors
        self.eventLimits = eventLimits
        self.deferredEventRecheck = deferredEventRecheck
        sourceMountMonitor = AgentSourceMountMonitor(
            sourceLocations: resolvedReaderDescriptors.flatMap(\.sourceLocations),
            mountInfoProvider: sourceMountInfoProvider)
    }

    func build(configuration: AgentConfiguration, now: Date = Date()) async throws -> RemoteUsageSnapshot {
        let window = try retentionWindow(configuration: configuration, now: now)
        let coveredFrom = window.start
        let coveredTo = window.end
        let readerUsages = try await readUsages(from: coveredFrom, to: coveredTo)
        let assembly = try AgentSnapshotAssembler(limits: snapshotLimits).snapshot(
            from: readerUsages,
            configuration: configuration,
            generatedAt: now,
            coveredFrom: coveredFrom,
            coveredTo: coveredTo)
        let assembledSnapshot = assembly.snapshot
        let allTokenEvents = assembledSnapshot.tokenEvents
        let allCostEvents = assembledSnapshot.costEvents ?? []
        let allActivityEvents = assembledSnapshot.activityEvents
        let tokenEvents = allTokenEvents
        let costEvents = allCostEvents
        let activityEvents = allActivityEvents

        let snapshot = try AgentSnapshotEventBounder(limits: eventLimits).snapshot(
            device: assembledSnapshot.device,
            generatedAt: now,
            coveredFrom: assembledSnapshot.coveredFrom,
            coveredTo: coveredTo,
            tokenEvents: tokenEvents,
            costEvents: costEvents,
            activityEvents: activityEvents,
            encryptionKey: configuration.encryptionKey)
        deferredEventRecheck.replaceEarliestTimestamp(assembly.earliestDeferredTimestamp)
        return snapshot
    }

    func prepareForSync() async throws {
        try validateSourceMounts()
        _ = try HermesUsageLedgerMigrator.migrate(
            fileURL: agentHermesLedgerURL,
            mode: .apply)
    }

    func validateSourceMounts() throws {
        try sourceMountMonitor.validate(sourceLocations: readerDescriptors.flatMap { try $0.resolvedSourceLocations() })
    }

    func resetCaches() async throws {
        do {
            try await rolloutUsageCache.reset()
            try await claudeUsageCache.reset()
        } catch {
            throw AgentSnapshotBuilderError.cacheResetFailed
        }
    }

    func sourceSignature(configuration: AgentConfiguration, now: Date) async throws -> String? {
        try Task.checkCancellation()
        let window = try retentionWindow(configuration: configuration, now: now)
        // A single fresh discovery feeds both mount validation and this signature. Resolver
        // failures propagate; an unreadable selection must never masquerade as empty usage.
        let selections = try readerDescriptors.map { try ($0, $0.resolvedSourceLocations()) }
        try sourceMountMonitor.validate(sourceLocations: selections.flatMap(\.1))
        var sources: [AgentSourceSignature.Source] = []
        for (descriptor, locations) in selections {
            try Task.checkCancellation()
            let records: [String] = switch descriptor.sourceSignatureStrategy {
            case .standard:
                try standardSourceRecords(
                    locations: locations,
                    modifiedOnOrAfter: window.start)
            case .allFiles:
                try standardSourceRecords(
                    locations: locations,
                    modifiedOnOrAfter: .distantPast)
            case let .boundedAllFiles(maximumFileCount, maximumEntryCount):
                try standardSourceRecords(
                    locations: locations,
                    modifiedOnOrAfter: .distantPast,
                    maximumFileCount: maximumFileCount,
                    maximumEntryCount: maximumEntryCount)
            case .codexRollouts:
                try codexSourceRecords(window: window)
            }
            sources.append(AgentSourceSignature.Source(
                reader: descriptor.name,
                records: records.sorted(),
                collectorRevision: descriptor.collectorRevision))
        }
        sources.sort { $0.reader < $1.reader }

        try Task.checkCancellation()
        let document = AgentSourceSignature(
            coveredFrom: window.start,
            coveredTo: window.end,
            deferredEventRecheck: deferredEventRecheck.signature(now: now),
            sources: sources)
        return try SnapshotCipher.digest(TokiSyncCoding.makeEncoder().encode(document))
    }
}

private extension AgentSnapshotBuilder {
    private func readUsages(from startDate: Date, to endDate: Date) async throws -> [AgentReaderUsage] {
        let readers = LocalUsageReaderRegistry.readersForBatch(readerDescriptors.map(\.reader))
        return try await withThrowingTaskGroup(of: AgentReaderUsage.self) { group in
            for (index, reader) in readers.enumerated() {
                group.addTask {
                    do {
                        let usage = try await reader.readUsage(from: startDate, to: endDate)
                        return AgentReaderUsage(index: index, name: reader.name, usage: usage)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw AgentSnapshotBuilderError.readerFailed(
                            reader.name,
                            detail: AgentReaderFailureDetail.describe(error))
                    }
                }
            }
            var results: [AgentReaderUsage] = []
            for try await result in group {
                results.append(result)
            }
            return results.sorted { $0.index < $1.index }
        }
    }

    private func retentionWindow(configuration: AgentConfiguration, now: Date) throws -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = retentionTimeZone
        let today = calendar.startOfDay(for: now)
        guard let coveredTo = calendar.date(byAdding: .day, value: 1, to: today),
              let coveredFrom = calendar.date(
                  byAdding: .day,
                  value: 1 - configuration.retentionDays,
                  to: today) else {
            throw AgentSnapshotBuilderError.invalidDateRange
        }
        return DateInterval(start: coveredFrom, end: coveredTo)
    }

    private func standardSourceRecords(
        locations: [LocalUsageSourceLocation],
        modifiedOnOrAfter minimumDate: Date,
        maximumFileCount: Int? = nil, maximumEntryCount: Int? = nil) throws -> [String] {
        guard maximumFileCount.map({ $0 >= 0 }) ?? true,
              maximumEntryCount.map({ $0 >= 0 }) ?? true else {
            throw AgentSnapshotBuilderError.sourceLimitExceeded
        }
        var records: [String] = []
        var discoveredFileCount = 0
        var visitedEntryCount = 0
        for location in locations {
            try Task.checkCancellation()
            switch location {
            case let .file(url, includesSQLiteSidecars, selectionIdentity):
                try records.append(fileSignatureRecord(url))
                if let selectionIdentity {
                    records.append("selection:\(SnapshotCipher.digest(selectionIdentity))")
                }
                if includesSQLiteSidecars {
                    try records.append(fileSignatureRecord(URL(fileURLWithPath: url.path + "-wal")))
                    try records.append(fileSignatureRecord(URL(fileURLWithPath: url.path + "-shm")))
                }
            case let .directoryPresence(url):
                try records.append(directoryPresenceRecord(url))
            case let .hermesDelegateDirectory(url):
                try records.append(directoryPresenceRecord(url))
                try records.append(contentsOf: hermesDelegateSignatureFiles(
                    in: url, maximumFileCount: maximumFileCount ?? 50000,
                    maximumEntryCount: maximumEntryCount ?? 500_000).map(fileSignatureRecord))
            case let .directory(url, extensions, selectionIdentity):
                try records.append(directoryPresenceRecord(url))
                if let selectionIdentity {
                    records.append("selection:\(SnapshotCipher.digest(selectionIdentity))")
                }
                try records.append(contentsOf: retainedFiles(
                    in: url,
                    extensions: extensions,
                    modifiedOnOrAfter: minimumDate,
                    discoveredFileCount: &discoveredFileCount,
                    maximumFileCount: maximumFileCount,
                    visitedEntryCount: &visitedEntryCount,
                    maximumEntryCount: maximumEntryCount)
                    .map(fileSignatureRecord))
            }
        }
        try Task.checkCancellation()
        return records
    }

    private func codexSourceRecords(window: DateInterval) throws -> [String] {
        let paths = LocalUsageReaderPaths(homeDirectory: homeDirectory, environment: environment)
        let databaseURL = paths.codexDatabase
        var sourceURLs: Set<URL> = [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm"),
        ]

        let reader = CodexReader(dbPath: databaseURL.path, rolloutUsageCache: rolloutUsageCache)
        sourceURLs.formUnion(reader.databaseRolloutPaths(from: window.start, to: window.end).map {
            URL(fileURLWithPath: $0).standardizedFileURL
        })
        for directory in retainedSessionDirectories(window: window) {
            sourceURLs.insert(directory)
            try sourceURLs.formUnion(jsonlFiles(in: directory))
        }
        try sourceURLs.formUnion(jsonlFiles(in: paths.codexArchivedSessions, modifiedOnOrAfter: window.start))
        return try sourceURLs.map(fileSignatureRecord) + standardSourceRecords(
            locations: [.hermesDelegateDirectory(paths.hermesDelegateState)],
            modifiedOnOrAfter: .distantPast, maximumFileCount: 50000, maximumEntryCount: 500_000)
    }

    private func retainedSessionDirectories(window: DateInterval) -> [URL] {
        let calendar = Calendar.autoupdatingCurrent
        let startDay = calendar.startOfDay(for: window.start)
        let endDay = calendar.startOfDay(for: window.end)
        let retainedDayCount = calendar.dateComponents([.day], from: startDay, to: endDay).day ?? 0
        return (Array(-3..<0) + Array(0...max(0, retainedDayCount))).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: startDay) else { return nil }
            let components = calendar.dateComponents([.year, .month, .day], from: day)
            return LocalUsageReaderPaths(homeDirectory: homeDirectory, environment: environment).codexSessions
                .appendingPathComponent(String(format: "%04d", components.year ?? 0))
                .appendingPathComponent(String(format: "%02d", components.month ?? 0))
                .appendingPathComponent(String(format: "%02d", components.day ?? 0))
        }
    }

    private func retainedFiles(
        in directory: URL,
        extensions: Set<String>,
        modifiedOnOrAfter minimumDate: Date,
        discoveredFileCount: inout Int,
        maximumFileCount: Int?,
        visitedEntryCount: inout Int,
        maximumEntryCount: Int?) throws -> Set<URL> {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }

        var inspectionFailed = false
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [
                .contentModificationDateKey,
                .isHiddenKey,
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
            ],
            options: [],
            errorHandler: { _, _ in
                inspectionFailed = true
                return false
            }) else {
            throw AgentSnapshotBuilderError.sourceInspectionFailed
        }

        var files: Set<URL> = []
        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()
            let (nextEntryCount, entryCountOverflow) = visitedEntryCount.addingReportingOverflow(1)
            guard !entryCountOverflow,
                  maximumEntryCount.map({ nextEntryCount <= $0 }) ?? true else {
                throw AgentSnapshotBuilderError.sourceLimitExceeded
            }
            visitedEntryCount = nextEntryCount
            let values: URLResourceValues
            do {
                values = try fileURL.resourceValues(forKeys: [
                    .contentModificationDateKey,
                    .isHiddenKey,
                    .isDirectoryKey,
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                ])
            } catch {
                throw AgentSnapshotBuilderError.sourceInspectionFailed
            }
            if values.isHidden == true || fileURL.lastPathComponent.hasPrefix(".") {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            if values.isSymbolicLink == true {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true,
                  extensions.contains(fileURL.pathExtension.lowercased()),
                  values.contentModificationDate.map({ $0 >= minimumDate }) == true else {
                continue
            }
            if let maximumFileCount,
               discoveredFileCount >= maximumFileCount {
                throw AgentSnapshotBuilderError.sourceLimitExceeded
            }
            let (nextCount, overflow) = discoveredFileCount.addingReportingOverflow(1)
            guard !overflow else {
                throw AgentSnapshotBuilderError.sourceLimitExceeded
            }
            discoveredFileCount = nextCount
            files.insert(fileURL.standardizedFileURL)
        }
        guard !inspectionFailed else {
            throw AgentSnapshotBuilderError.sourceInspectionFailed
        }
        try Task.checkCancellation()
        return files
    }

    private func jsonlFiles(in directory: URL, modifiedOnOrAfter minimumDate: Date? = nil) throws -> Set<URL> {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .contentModificationDateKey,
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                ],
                options: [.skipsHiddenFiles])
        } catch {
            throw AgentSnapshotBuilderError.sourceInspectionFailed
        }
        return try Set(files.compactMap { fileURL in
            guard fileURL.pathExtension == "jsonl" else { return nil }
            let values = try fileURL.resourceValues(forKeys: [
                .contentModificationDateKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
            ])
            let isRecentEnough = minimumDate.map { minimumDate in
                values.contentModificationDate.map { $0 >= minimumDate } == true
            } ?? true
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  isRecentEnough else {
                return nil
            }
            return fileURL.standardizedFileURL
        })
    }

    private func directoryPresenceRecord(_ url: URL) throws -> String {
        try Task.checkCancellation()
        let normalizedURL = url.standardizedFileURL
        let pathDigest = SnapshotCipher.digest(normalizedURL.path)
        guard FileManager.default.fileExists(atPath: normalizedURL.path) else {
            return "\(pathDigest):missing"
        }
        let values: URLResourceValues
        do {
            values = try normalizedURL.resourceValues(forKeys: [.isDirectoryKey])
        } catch {
            throw AgentSnapshotBuilderError.sourceInspectionFailed
        }
        guard values.isDirectory == true else {
            throw AgentSnapshotBuilderError.sourceInspectionFailed
        }
        return "\(pathDigest):directory"
    }

    private func fileSignatureRecord(_ url: URL) throws -> String {
        try Task.checkCancellation()
        let normalizedURL = url.standardizedFileURL
        let pathDigest = SnapshotCipher.digest(normalizedURL.path)
        guard FileManager.default.fileExists(atPath: normalizedURL.path) else {
            return "\(pathDigest):missing"
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: normalizedURL.path)
        } catch {
            throw AgentSnapshotBuilderError.sourceInspectionFailed
        }
        let type = (attributes[.type] as? FileAttributeType)?.rawValue ?? "unknown"
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern ?? 0
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(pathDigest):\(type):\(size):\(modified):\(fileNumber)"
    }

    private func tokenEventSort(_ lhs: RemoteTokenEvent, _ rhs: RemoteTokenEvent) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        if lhs.source != rhs.source { return lhs.source < rhs.source }
        if lhs.model != rhs.model { return (lhs.model ?? "") < (rhs.model ?? "") }
        if lhs.provider != rhs.provider { return (lhs.provider ?? "") < (rhs.provider ?? "") }
        if lhs.serviceTier != rhs.serviceTier { return (lhs.serviceTier ?? "") < (rhs.serviceTier ?? "") }
        if lhs.inputTokens != rhs.inputTokens { return lhs.inputTokens < rhs.inputTokens }
        if lhs.outputTokens != rhs.outputTokens { return lhs.outputTokens < rhs.outputTokens }
        if lhs.cacheReadTokens != rhs.cacheReadTokens { return lhs.cacheReadTokens < rhs.cacheReadTokens }
        if lhs.cacheWriteTokens != rhs.cacheWriteTokens { return lhs.cacheWriteTokens < rhs.cacheWriteTokens }
        if lhs.reasoningTokens != rhs.reasoningTokens { return lhs.reasoningTokens < rhs.reasoningTokens }
        if lhs.cost != rhs.cost { return (lhs.cost ?? -1) < (rhs.cost ?? -1) }
        return (lhs.costIsKnown.map { $0 ? 2 : 1 } ?? 0)
            < (rhs.costIsKnown.map { $0 ? 2 : 1 } ?? 0)
    }

    private func costEventSort(_ lhs: RemoteCostEvent, _ rhs: RemoteCostEvent) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        if lhs.source != rhs.source { return lhs.source < rhs.source }
        if lhs.model != rhs.model { return (lhs.model ?? "") < (rhs.model ?? "") }
        return lhs.cost < rhs.cost
    }

    private func activityEventSort(_ lhs: RemoteActivityEvent, _ rhs: RemoteActivityEvent) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        if lhs.source != rhs.source { return lhs.source < rhs.source }
        if lhs.model != rhs.model { return (lhs.model ?? "") < (rhs.model ?? "") }
        if lhs.streamID != rhs.streamID { return lhs.streamID < rhs.streamID }
        return lhs.agentKind.rawValue < rhs.agentKind.rawValue
    }

    private func remoteModel(_ model: String?) -> String? {
        guard let model,
              model != UsageModelGrouping.mixedOrUnattributedKey,
              TokiSyncValidation.isSafeDisplayText(
                  model,
                  maximumLength: RemoteUsageSnapshotValidator.maximumModelLength) else {
            return nil
        }
        return model
    }

    private func remoteTokenEvent(_ event: TokenUsageEvent) -> RemoteTokenEvent? {
        let counts = [
            event.inputTokens,
            event.outputTokens,
            event.cacheReadTokens,
            event.cacheWriteTokens,
            event.reasoningTokens,
        ]
        let validRange = 0...RemoteUsageSnapshotValidator.maximumTokenCountPerBucket
        let validCostRange = 0...RemoteUsageSnapshotValidator.maximumCostPerEvent
        guard counts.allSatisfy(validRange.contains),
              event.cost.isFinite,
              validCostRange.contains(event.cost),
              counts.contains(where: { $0 > 0 }) else {
            return nil
        }
        return RemoteTokenEvent(
            timestamp: event.timestamp,
            source: event.source,
            model: remoteModel(event.model),
            provider: remoteProvider(event.provider),
            serviceTier: remoteServiceTier(event.serviceTier),
            inputTokens: event.inputTokens,
            outputTokens: event.outputTokens,
            cacheReadTokens: event.cacheReadTokens,
            cacheWriteTokens: event.cacheWriteTokens,
            reasoningTokens: event.reasoningTokens,
            cost: event.costIsKnown == false
                ? 0
                : (event.costIsKnown == true ? event.cost : event.cost > 0 ? event.cost : nil),
            costIsKnown: event.costIsKnown)
    }

    private func remoteProvider(_ provider: String?) -> String? {
        let normalized = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.flatMap { Self.remoteProviderIdentifiers.contains($0) ? $0 : nil }
    }

    private func remoteServiceTier(_ serviceTier: String?) -> String? {
        guard let normalized = serviceTier?.trimmingCharacters(in: .whitespacesAndNewlines),
              TokiSyncValidation.isSafeDisplayText(normalized, maximumLength: 32) else { return nil }
        return normalized
    }

    private static let remoteProviderIdentifiers = Set([
        "anthropic", "aws-bedrock", "azure", "bedrock", "cerebras",
        "deepseek", "fireworks", "github", "google", "groq", "kimchi-dev",
        "mistral", "moonshot", "ollama", "openai", "openrouter",
        "qwen", "together", "vertex-ai", "xai", "zai",
    ])

    private func remoteCostEvent(_ event: TokenUsageEvent) -> RemoteCostEvent? {
        let counts = [
            event.inputTokens,
            event.outputTokens,
            event.cacheReadTokens,
            event.cacheWriteTokens,
            event.reasoningTokens,
        ]
        let validCostRange = 0...RemoteUsageSnapshotValidator.maximumCostPerEvent
        guard counts.allSatisfy({ $0 == 0 }),
              event.cost.isFinite,
              event.cost > 0,
              event.costIsKnown != false,
              validCostRange.contains(event.cost) else {
            return nil
        }
        return RemoteCostEvent(
            timestamp: event.timestamp,
            source: event.source,
            model: remoteModel(event.model),
            cost: event.cost)
    }

    private var platformName: String {
        #if os(Linux)
            "linux"
        #elseif os(macOS)
            "macos"
        #else
            "unknown"
        #endif
    }
}

struct AgentReaderUsage {
    let index: Int
    let name: String
    let usage: RawTokenUsage
}
