import Foundation
import TokiUsageCore
import TokiUsageReaders

struct UsageAggregationRequest: Equatable {
    let dateInterval: DateInterval
    let enabledReaderNames: [String: Bool]
    let includesEmptySourceRows: Bool
    let liveContextWindow: LiveContextWindow?

    init(
        start: Date,
        end: Date,
        enabledReaderNames: [String: Bool],
        includesEmptySourceRows: Bool,
        liveContextWindow: LiveContextWindow? = nil) {
        dateInterval = DateInterval(start: start, end: end)
        self.enabledReaderNames = enabledReaderNames
        self.includesEmptySourceRows = includesEmptySourceRows
        self.liveContextWindow = liveContextWindow
    }

    var start: Date {
        dateInterval.start
    }

    var end: Date {
        dateInterval.end
    }
}

struct UsageAggregationResult: Equatable {
    let usageData: UsageData
    let modelReports: [String: UsageModelReport]
    let originReports: [UsageOriginReport]
    let readerStatuses: [ReaderStatus]
}

struct TokenTotalAggregationResult: Equatable {
    let totalTokens: Int
    let readerStatuses: [ReaderStatus]

    var hasReaderFailures: Bool {
        readerStatuses.contains(where: \.hasReadError)
    }
}

final class UsageAggregator {
    /// Shared with ActivityMonitor's readers so each transcript cache is loaded once.
    static let defaultReaders: [any TokenReader] = LocalUsageReaderRegistry.readers(
        codexRolloutUsageCache: .shared,
        claudeUsageCache: .shared) + [
        RemoteUsageReader(localAgentIdentityProvider: LocalAgentIdentityProvider()),
    ]

    private let readers: [any TokenReader]

    init(readers: [any TokenReader] = UsageAggregator.defaultReaders) {
        self.readers = readers
    }

    var readerNames: [String] {
        readers.map(\.name)
    }

    /// Runs a bounded refresh with one persistence group per unique Codex cache, flushing on return.
    func withDeferredCodexPersistence<Result>(_ operation: () async -> Result) async -> Result {
        var seen: Set<ObjectIdentifier> = []
        let caches = readers.compactMap { ($0 as? CodexReader)?.rolloutUsageCache }
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
        var batches: [(CodexRolloutUsageCache, UUID)] = []
        for cache in caches {
            await batches.append((cache, cache.beginPersistenceBatch()))
        }
        // The operation returns on cancellation too, so every opened batch is flushed.
        let result = await operation()
        for (cache, token) in batches {
            await cache.endPersistenceBatch(token)
        }
        return result
    }

    func aggregateUsage(for request: UsageAggregationRequest) async -> UsageAggregationResult {
        let summary = await fetchRange(for: request)
        return UsageAggregationResult(
            usageData: UsageReportBuilder.report(
                from: summary.usage,
                date: request.start,
                endDate: request.end,
                sourceStats: summary.sourceStats),
            modelReports: UsageReportBuilder.buildModelReports(
                from: summary.usage,
                startDate: request.start,
                endDate: request.end),
            originReports: summary.originSlices.map { slice in
                UsageOriginReport(
                    origin: slice.origin,
                    usageData: UsageReportBuilder.report(
                        from: slice.usage,
                        date: request.start,
                        endDate: request.end,
                        sourceStats: slice.sourceStats),
                    modelReports: UsageReportBuilder.buildModelReports(
                        from: slice.usage,
                        startDate: request.start,
                        endDate: request.end))
            },
            readerStatuses: summary.readerStatuses)
    }

    func aggregateTotalTokens(
        for request: UsageAggregationRequest,
        scope: UsageScope = .all,
        modelScope: UsageModelScope = .all) async -> Int {
        await aggregateTotalTokenResult(
            for: request,
            scope: scope,
            modelScope: modelScope).totalTokens
    }

    func aggregateTotalTokenResult(
        for request: UsageAggregationRequest,
        scope: UsageScope = .all,
        modelScope: UsageModelScope = .all) async -> TokenTotalAggregationResult {
        if case let .model(modelID) = modelScope {
            let result = await aggregateUsage(for: request)
            let totalTokens = switch scope {
            case .all:
                result.modelReports[modelID]?.usageData.totalTokens ?? 0
            case let .origin(originID):
                result.originReports
                    .first { $0.id == originID }?
                    .modelReports[modelID]?
                    .usageData.totalTokens ?? 0
            }
            return TokenTotalAggregationResult(
                totalTokens: totalTokens,
                readerStatuses: result.readerStatuses)
        }
        return await fetchTotalTokens(for: request, scope: scope)
    }

    func aggregateOutputTokens(for request: UsageAggregationRequest, scope: UsageScope = .all) async -> Int {
        await fetchOutputTokens(for: request, scope: scope)
    }
}

private struct UsageFetchSummary {
    var usage = RawTokenUsage()
    var readerStatuses: [ReaderStatus] = []
    var sourceStats: [SourceStat] = []
    var originSlices: [UsageOriginSlice] = []
}

private extension UsageAggregator {
    func fetchTotalTokens(
        for request: UsageAggregationRequest,
        scope: UsageScope) async -> TokenTotalAggregationResult {
        guard !Task.isCancelled else {
            return TokenTotalAggregationResult(totalTokens: 0, readerStatuses: [])
        }

        let readers = LocalUsageReaderRegistry.readersForBatch(readers, enabled: request.enabledReaderNames)
        var results: [ReaderTotalFetchResult] = readers.enumerated().compactMap { index, reader in
            guard request.enabledReaderNames[reader.name] == false else { return nil }
            return ReaderTotalFetchResult(
                index: index,
                totalTokens: 0,
                status: ReaderStatus(
                    name: reader.name,
                    state: .disabled,
                    message: nil,
                    lastReadAt: nil,
                    totalTokens: 0,
                    isOriginPartitioned: reader is any OriginPartitionedTokenReader))
        }

        await withTaskGroup(of: ReaderTotalFetchResult.self) { group in
            for (index, reader) in readers.enumerated() {
                guard request.enabledReaderNames[reader.name] ?? true else { continue }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }

                group.addTask {
                    await readerTotalFetchResult(
                        index: index,
                        reader: reader,
                        scope: scope,
                        from: request.start,
                        to: request.end)
                }
            }

            for await partial in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                results.append(partial)
            }
        }

        guard !Task.isCancelled else {
            return TokenTotalAggregationResult(totalTokens: 0, readerStatuses: [])
        }

        let sortedResults = results.sorted { $0.index < $1.index }
        return TokenTotalAggregationResult(
            totalTokens: sortedResults.reduce(0) { $0 + $1.totalTokens },
            readerStatuses: sortedResults.map(\.status))
    }

    func fetchOutputTokens(for request: UsageAggregationRequest, scope: UsageScope) async -> Int {
        guard !Task.isCancelled else { return 0 }

        let readers = LocalUsageReaderRegistry.readersForBatch(readers, enabled: request.enabledReaderNames)
        var outputTokens = 0
        await withTaskGroup(of: Int.self) { group in
            for reader in readers {
                guard request.enabledReaderNames[reader.name] ?? true else { continue }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }

                group.addTask {
                    await readerOutputTokens(
                        reader: reader,
                        scope: scope,
                        from: request.start,
                        to: request.end)
                }
            }

            for await partial in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                outputTokens += partial
            }
        }

        guard !Task.isCancelled else { return 0 }
        return outputTokens
    }

    func fetchRange(for request: UsageAggregationRequest) async -> UsageFetchSummary {
        guard !Task.isCancelled else { return UsageFetchSummary() }

        let readers = LocalUsageReaderRegistry.readersForBatch(readers, enabled: request.enabledReaderNames)
        var results: [ReaderFetchResult] = readers.enumerated().compactMap { index, reader in
            guard request.enabledReaderNames[reader.name] == false else { return nil }
            return emptyReaderFetchResult(
                index: index,
                reader: reader,
                state: .disabled)
        }

        await withTaskGroup(of: ReaderFetchResult.self) { group in
            for (index, reader) in readers.enumerated() {
                guard request.enabledReaderNames[reader.name] ?? true else { continue }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }

                group.addTask {
                    await readerFetchResult(
                        index: index,
                        reader: reader,
                        includeEmptySourceRows: request.includesEmptySourceRows,
                        liveContextWindow: request.liveContextWindow,
                        from: request.start,
                        to: request.end)
                }
            }

            for await partial in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                results.append(partial)
            }
        }

        guard !Task.isCancelled else { return UsageFetchSummary() }

        let sortedResults = results.sorted { $0.index < $1.index }
        let unmergedOriginSlices = sortedResults.flatMap(\.originSlices)
        let originSlices = mergedOriginSlices(
            unmergedOriginSlices,
            startDate: request.start,
            endDate: request.end)

        return UsageFetchSummary(
            usage: combinedUsage(
                from: unmergedOriginSlices,
                startDate: request.start,
                endDate: request.end),
            readerStatuses: sortedResults.map(\.status),
            sourceStats: mergedSourceStats(
                originSlices.flatMap(\.sourceStats)
                    + sortedResults.flatMap(\.fallbackSourceStats)),
            originSlices: originSlices)
    }
}

private func readerOutputTokens(
    reader: any TokenReader,
    scope: UsageScope,
    from startDate: Date,
    to endDate: Date) async -> Int {
    guard !Task.isCancelled else { return 0 }

    do {
        switch scope {
        case .all:
            return try await reader.readOutputTokens(from: startDate, to: endDate)
        case let .origin(originID):
            if let partitionedReader = reader as? any OriginPartitionedTokenReader {
                return try await partitionedReader
                    .readUsageByOrigin(from: startDate, to: endDate)
                    .filter { $0.origin.id == originID }
                    .reduce(0) { $0 + $1.usage.outputTokens }
            }
            guard originID == .local else { return 0 }
            return try await reader.readOutputTokens(from: startDate, to: endDate)
        }
    } catch {
        return 0
    }
}

private func readerFetchResult(
    index: Int,
    reader: any TokenReader,
    includeEmptySourceRows: Bool,
    liveContextWindow: LiveContextWindow?,
    from startDate: Date,
    to endDate: Date) async -> ReaderFetchResult {
    guard !Task.isCancelled else {
        return emptyReaderFetchResult(
            index: index,
            reader: reader,
            state: .empty)
    }

    do {
        let readAt = Date()
        let originSlices: [UsageOriginSlice]
        let usage: RawTokenUsage
        let fallbackSourceStats: [SourceStat]
        if let partitionedReader = reader as? any OriginPartitionedTokenReader {
            originSlices = try await partitionedReader.readUsageByOrigin(
                from: startDate,
                to: endDate)
            usage = combinedUsage(
                from: originSlices,
                startDate: startDate,
                endDate: endDate)
            fallbackSourceStats = if originSlices.allSatisfy(\.sourceStats.isEmpty) {
                [sourceStat(
                    from: usage,
                    source: reader.name,
                    includeEmpty: includeEmptySourceRows)].compactMap { $0 }
            } else {
                []
            }
        } else {
            if let liveContextReader = reader as? any LiveContextConfigurableTokenReader,
               let liveContextWindow {
                usage = try await liveContextReader.readUsage(
                    from: startDate,
                    to: endDate,
                    liveContextWindow: liveContextWindow)
            } else {
                usage = try await reader.readUsage(from: startDate, to: endDate)
            }
            let sourceStats = [sourceStat(
                from: usage,
                source: reader.name,
                includeEmpty: includeEmptySourceRows)].compactMap { $0 }
            originSlices = [UsageOriginSlice(
                origin: .local(lastUpdatedAt: readAt),
                usage: usage,
                sourceStats: sourceStats)]
            fallbackSourceStats = []
        }
        let message = readerPartialUsageMessage(usage)
        let statusState: ReaderStatusState = message != nil ? .partial : (usage.hasReportableData ? .loaded : .empty)
        return ReaderFetchResult(
            index: index,
            usage: usage,
            status: ReaderStatus(
                name: reader.name,
                state: statusState,
                message: message,
                lastReadAt: readAt,
                totalTokens: usage.totalTokens,
                isOriginPartitioned: reader is any OriginPartitionedTokenReader),
            originSlices: originSlices,
            fallbackSourceStats: fallbackSourceStats)
    } catch {
        return emptyReaderFetchResult(
            index: index,
            reader: reader,
            state: .failed,
            message: error.localizedDescription,
            lastReadAt: Date())
    }
}

private struct OriginSliceAggregate {
    var origin: UsageOrigin
    var usage = RawTokenUsage()
    var sourceStats: [SourceStat] = []
    var slices: [UsageOriginSlice] = []
}

private struct SourceStatAggregate {
    let source: String
    var inputTokens = 0
    var outputTokens = 0
    var cacheReadTokens = 0
    var cacheWriteTokens = 0
    var reasoningTokens = 0
    var unclassifiedTokens = 0
    var cost: Double = 0
    var activeSeconds: TimeInterval = 0
    var wallClockSeconds: TimeInterval = 0

    mutating func merge(_ stat: SourceStat) {
        inputTokens += stat.inputTokens
        outputTokens += stat.outputTokens
        cacheReadTokens += stat.cacheReadTokens
        cacheWriteTokens += stat.cacheWriteTokens
        reasoningTokens += stat.reasoningTokens
        unclassifiedTokens += stat.unclassifiedTokens
        cost += stat.cost
        activeSeconds += stat.activeSeconds
        wallClockSeconds += stat.wallClockSeconds
    }

    var sourceStat: SourceStat {
        SourceStat(
            source: source,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            reasoningTokens: reasoningTokens,
            unclassifiedTokens: unclassifiedTokens,
            cost: cost,
            activeSeconds: activeSeconds,
            wallClockSeconds: wallClockSeconds)
    }
}

private func combinedUsage(
    from slices: [UsageOriginSlice],
    startDate: Date,
    endDate: Date) -> RawTokenUsage {
    var combined = RawTokenUsage()

    for slice in slices {
        combined += slice.usage
    }

    combined.perModelBySource = mergedModelSourceUsage(
        from: slices,
        startDate: startDate,
        endDate: endDate)
    combined.recomputeMergedActiveEstimate(clippingEndDate: endDate)
    return combined
}

private func mergedOriginSlices(
    _ slices: [UsageOriginSlice],
    startDate: Date,
    endDate: Date) -> [UsageOriginSlice] {
    var aggregates: [UsageOriginID: OriginSliceAggregate] = [:]

    for slice in slices {
        var aggregate = aggregates[slice.origin.id] ?? OriginSliceAggregate(origin: slice.origin)
        aggregate.origin = preferredOriginMetadata(aggregate.origin, slice.origin)
        aggregate.usage += slice.usage
        aggregate.sourceStats.append(contentsOf: slice.sourceStats)
        aggregate.slices.append(slice)
        aggregates[slice.origin.id] = aggregate
    }

    return aggregates.values.map { aggregate in
        var usage = aggregate.usage
        usage.perModelBySource = mergedModelSourceUsage(
            from: aggregate.slices,
            startDate: startDate,
            endDate: endDate)
        usage.recomputeMergedActiveEstimate(clippingEndDate: endDate)
        return UsageOriginSlice(
            origin: aggregate.origin,
            usage: usage,
            sourceStats: mergedSourceStats(aggregate.sourceStats))
    }
    .sorted(by: originSliceSort)
}

private func mergedSourceStats(_ sourceStats: [SourceStat]) -> [SourceStat] {
    var aggregates: [String: SourceStatAggregate] = [:]
    for sourceStat in sourceStats {
        var aggregate = aggregates[sourceStat.source]
            ?? SourceStatAggregate(source: sourceStat.source)
        aggregate.merge(sourceStat)
        aggregates[sourceStat.source] = aggregate
    }
    return aggregates.values.map(\.sourceStat).sorted(by: sourceStatSort)
}

func fallbackSource(for slice: UsageOriginSlice) -> String {
    let sources = Set(slice.sourceStats.compactMap(\.source.trimmedNonEmpty))
    if sources.count == 1, let source = sources.first {
        return source
    }
    return slice.origin.name
}

private func preferredOriginMetadata(_ lhs: UsageOrigin, _ rhs: UsageOrigin) -> UsageOrigin {
    switch (lhs.lastUpdatedAt, rhs.lastUpdatedAt) {
    case let (lhsDate?, rhsDate?):
        rhsDate >= lhsDate ? rhs : lhs
    case (nil, _?):
        rhs
    default:
        lhs
    }
}

private func originSliceSort(_ lhs: UsageOriginSlice, _ rhs: UsageOriginSlice) -> Bool {
    if lhs.origin.kind != rhs.origin.kind {
        return lhs.origin.kind == .local
    }
    let nameComparison = lhs.origin.name.localizedCaseInsensitiveCompare(rhs.origin.name)
    if nameComparison != .orderedSame {
        return nameComparison == .orderedAscending
    }
    return lhs.origin.id.rawValue < rhs.origin.id.rawValue
}

private func sourceStat(from usage: RawTokenUsage, source: String, includeEmpty: Bool) -> SourceStat? {
    guard usage.hasReportableData || includeEmpty else { return nil }

    return SourceStat(
        source: source,
        inputTokens: usage.inputTokens,
        outputTokens: usage.outputTokens,
        cacheReadTokens: usage.cacheReadTokens,
        cacheWriteTokens: usage.cacheWriteTokens,
        reasoningTokens: usage.reasoningTokens,
        unclassifiedTokens: usage.unclassifiedTokens,
        cost: usage.cost,
        activeSeconds: usage.activeSeconds,
        wallClockSeconds: usage.resolvedWorkTime.wallClockSeconds)
}

private func sourceStatSort(_ lhs: SourceStat, _ rhs: SourceStat) -> Bool {
    if lhs.activeSeconds != rhs.activeSeconds {
        return lhs.activeSeconds > rhs.activeSeconds
    }
    if lhs.totalTokens != rhs.totalTokens {
        return lhs.totalTokens > rhs.totalTokens
    }
    if lhs.cost != rhs.cost {
        return lhs.cost > rhs.cost
    }
    return lhs.source < rhs.source
}
