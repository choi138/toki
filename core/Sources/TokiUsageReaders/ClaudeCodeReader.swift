import Foundation
import TokiUsageCore

/// Reads selected Claude projects and transcripts JSONL roots.
/// Deduplicates by requestId, keeps max token counts per message
public struct ClaudeCodeReader: TokenReader {
    public let name = "Claude Code"
    private let projectsURLOverride: URL?
    private let transcriptsURLOverride: URL?
    private let usageCache: ClaudeUsageCache
    private let fileIndex: UsageFileTreeIndex
    let attributionHomeDirectory: URL
    private let delegatedUsageSource: HermesDelegateUsageSource?

    public init(
        projectsURLOverride: URL? = nil,
        usageCache: ClaudeUsageCache = .shared,
        fileIndex: UsageFileTreeIndex = .shared,
        transcriptsURLOverride: URL? = nil,
        attributionHomeDirectory: URL? = nil,
        delegatedLogsURL: URL? = nil) {
        self.projectsURLOverride = projectsURLOverride
        self.transcriptsURLOverride = transcriptsURLOverride
            ?? (projectsURLOverride == nil ? homeDir().appendingPathComponent(".claude/transcripts") : nil)
        self.usageCache = usageCache
        self.fileIndex = fileIndex
        self.attributionHomeDirectory = attributionHomeDirectory
            ?? Self.resolveAttributionHomeDirectory(projectsURLOverride: projectsURLOverride)
        delegatedUsageSource = delegatedLogsURL.map { HermesDelegateUsageSource(root: $0, provider: .claude) }
    }

    private var projectsURL: URL {
        projectsURLOverride ?? homeDir().appendingPathComponent(".claude/projects")
    }

    public func readUsage(from startDate: Date, to endDate: Date) async throws -> RawTokenUsage {
        try await readUsage(from: startDate, to: endDate, maintainsCache: true)
    }

    func readUsage(
        from startDate: Date, to endDate: Date, maintainsCache: Bool,
        onResponse: (String) -> Void = { _ in }) async throws -> RawTokenUsage {
        let scan = try await scanSessions(from: startDate, to: endDate, maintainsCache: maintainsCache)
        var result = Self.usage(
            fromSessions: scan.sessions, from: startDate, to: endDate,
            source: name, attributionHomeDirectory: attributionHomeDirectory,
            transcriptStreamIDs: scan.transcriptStreamIDs, excludingSessionIDs: scan.completedSessionIDs,
            onResponse: onResponse)
        result += scan.delegatedUsage(from: startDate, to: endDate)
        try Task.checkCancellation()
        guard result.tokenEvents.count <= PiCompatibleReadLimits.default.maximumEventCount else {
            throw PiCompatibleReaderError.tooManyEvents(result.tokenEvents.count)
        }
        return result
    }

    func scanSessions(from startDate: Date, to endDate: Date, maintainsCache: Bool) async throws -> ClaudeSessionScan {
        let limits = PiCompatibleReadLimits.default
        var scan = try await ClaudeSessionScan(delegated: delegatedUsageSource?.read())
        var visitedEntryCount = 0
        var files = Set<URL>()
        var seenRoots = Set<URL>()
        let transcriptRoot = transcriptsURLOverride?.resolvingSymlinksInPath().standardizedFileURL
        for root in [projectsURL] + [transcriptsURLOverride].compactMap({ $0 }) {
            let canonical = root.resolvingSymlinksInPath().standardizedFileURL
            guard seenRoots.insert(canonical).inserted else { continue }
            do {
                let discovered = try fileIndex.files(
                    in: canonical,
                    withExtensions: ["jsonl"],
                    maximumFileCount: limits.maximumFileCount + 1,
                    maximumEntryCount: limits.maximumEntryCount,
                    visitedEntryCount: &visitedEntryCount)
                files.formUnion(discovered)
                if canonical == transcriptRoot {
                    scan.transcriptStreamIDs.formUnion(discovered.map(\.path))
                }
            } catch {
                throw ClaudeReadDiagnostic.redactingPaths(in: error)
            }
            guard files.count <= limits.maximumFileCount else {
                throw PiCompatibleReaderError.tooManyFiles(files.count)
            }
        }
        if maintainsCache {
            await usageCache.retainFiles(files)
        }
        await usageCache.beginBatch()
        var recordCount = 0
        do {
            for file in files.sorted(by: { $0.path < $1.path }) {
                try Task.checkCancellation()
                let fileRecords = try await cachedUsageRecords(at: file)
                if scan.delegated != nil {
                    scan.nativeSessionIDs.formUnion(fileRecords.sessionIDs)
                    if fileRecords.hasRecordWithoutSessionID {
                        scan.nativeSessionIDs.insert(usageSessionID(fromPath: file.path))
                    }
                }
                try recordUsageEvents(
                    fileRecords.records.count, total: &recordCount, maximum: limits.maximumUnreconciledEventCount)
                // Files with no record in range contribute nothing to accumulation.
                guard fileRecords.mayContainRecords(from: startDate, to: endDate) else { continue }
                scan.sessions.append((streamID: file.path, records: fileRecords.records))
            }
            try Task.checkCancellation()
        } catch {
            await usageCache.endBatch(persisting: maintainsCache)
            throw ClaudeReadDiagnostic.redactingPaths(in: error)
        }

        await usageCache.endBatch(persisting: maintainsCache)
        return scan
    }
}

extension ClaudeCodeReader {
    static func usage(
        fromJSONLLines lines: [String],
        streamID: String,
        from startDate: Date,
        to endDate: Date,
        attributionHomeDirectory: URL = homeDir()) -> RawTokenUsage {
        usage(
            fromJSONLSessions: [(streamID: streamID, lines: lines)],
            from: startDate,
            to: endDate,
            attributionHomeDirectory: attributionHomeDirectory)
    }

    static func usage(
        fromJSONLSessions sessions: [(streamID: String, lines: [String])],
        from startDate: Date,
        to endDate: Date,
        attributionHomeDirectory: URL = homeDir()) -> RawTokenUsage {
        usage(
            fromSessions: sessions.map { session in
                (streamID: session.streamID, records: parseUsageRecords(from: session.lines))
            },
            from: startDate,
            to: endDate,
            source: "Claude Code",
            attributionHomeDirectory: attributionHomeDirectory)
    }

    private func cachedUsageRecords(at url: URL) async throws -> ClaudeUsageFileRecords {
        try await usageCache.records(for: url) { try Self.parseUsageRecords(at: url) }
    }

    private static func accumulate(
        records: [ClaudeCachedUsageRecord],
        streamID: String,
        from startDate: Date,
        to endDate: Date,
        dedup: inout [String: Entry],
        activityByKey: inout [String: ActivitySeries],
        attributionHomeDirectory: URL,
        inferProjectFromStream: Bool) {
        for record in records {
            let date = Date(timeIntervalSince1970: record.timestamp)
            guard date >= startDate, date < endDate else { continue }

            let key = record.requestId
                ?? record.messageID
                ?? "\(streamID)#\(record.lineIndex)"

            let entry = Entry(
                messageID: record.messageID,
                timestamp: date,
                model: record.model,
                input: record.input,
                output: record.output,
                cacheRead: record.cacheRead,
                cacheWrite: record.cacheWrite,
                cacheWriteOneHour: record.cacheWriteOneHour,
                attribution: attribution(
                    for: record,
                    streamID: streamID,
                    homeDirectory: attributionHomeDirectory,
                    inferProjectFromStream: inferProjectFromStream))

            if let existing = dedup[key] {
                dedup[key] = existing.mergedMax(with: entry)
            } else {
                dedup[key] = entry
            }

            let activityStreamID = record.requestId ?? record.messageID ?? streamID
            let modelKey = normalizedModelID(record.model)
            if var existing = activityByKey[key] {
                existing.record(timestamp: date, sourceStreamID: streamID, modelKey: modelKey)
                activityByKey[key] = existing
            } else {
                activityByKey[key] = ActivitySeries(
                    activityStreamID: activityStreamID,
                    modelKey: modelKey,
                    timestampsBySource: [streamID: [date]])
            }
        }
    }

    private static func usage(
        fromSessions sessions: [(streamID: String, records: [ClaudeCachedUsageRecord])],
        from startDate: Date,
        to endDate: Date,
        source: String,
        attributionHomeDirectory: URL,
        transcriptStreamIDs: Set<String> = [],
        excludingSessionIDs: Set<String> = [],
        onResponse: (String) -> Void = { _ in }) -> RawTokenUsage {
        var dedup: [String: Entry] = [:]
        var activityByKey: [String: ActivitySeries] = [:]

        for session in sessions {
            accumulate(
                records: session.records,
                streamID: session.streamID,
                from: startDate,
                to: endDate,
                dedup: &dedup,
                activityByKey: &activityByKey,
                attributionHomeDirectory: attributionHomeDirectory,
                inferProjectFromStream: !transcriptStreamIDs.contains(session.streamID))
        }

        let kept = dedup.filter { !excludingSessionIDs.contains($0.value.attribution?.sessionID ?? "") }
        for entry in kept.values {
            entry.reportResponse(to: onResponse)
        }
        return usage(
            fromDedupedEntries: kept,
            activityEvents: activityByKey.values.flatMap(\.events),
            source: source,
            clippingEndDate: endDate)
    }

    /// Matches `usage(fromSessions:...).outputTokens` and its deduplicated entry count without pricing,
    /// attribution, or activity-time work; attribution is resolved only when delegated sessions need excluding.
    static func outputTokenTotals(
        fromSessions sessions: [(streamID: String, records: [ClaudeCachedUsageRecord])],
        from startDate: Date,
        to endDate: Date,
        attributionHomeDirectory: URL,
        transcriptStreamIDs: Set<String>,
        excludingSessionIDs: Set<String>,
        onResponse: (String) -> Void = { _ in }) -> (outputTokens: Int, eventCount: Int) {
        var entriesByKey: [String: Entry] = [:]
        for session in sessions {
            let inferProjectFromStream = !transcriptStreamIDs.contains(session.streamID)
            for record in session.records {
                let date = Date(timeIntervalSince1970: record.timestamp)
                guard date >= startDate, date < endDate else { continue }
                let key = record.requestId ?? record.messageID ?? "\(session.streamID)#\(record.lineIndex)"
                let recordAttribution = excludingSessionIDs.isEmpty ? nil : attribution(
                    for: record,
                    streamID: session.streamID,
                    homeDirectory: attributionHomeDirectory,
                    inferProjectFromStream: inferProjectFromStream)
                let entry = Entry(
                    messageID: record.messageID,
                    timestamp: date,
                    model: record.model,
                    input: record.input,
                    output: record.output,
                    cacheRead: record.cacheRead,
                    cacheWrite: record.cacheWrite,
                    cacheWriteOneHour: record.cacheWriteOneHour,
                    attribution: recordAttribution)
                entriesByKey[key] = entriesByKey[key].map { $0.mergedMax(with: entry) } ?? entry
            }
        }
        let kept = entriesByKey.values.filter { !excludingSessionIDs.contains($0.attribution?.sessionID ?? "") }
        let eventCount = kept.filter { $0.reportResponse(to: onResponse) }.count
        return (kept.reduce(0) { $0 + $1.output }, eventCount)
    }

    private static func usage(
        fromDedupedEntries dedup: [String: Entry],
        activityEvents: [ActivityTimeEvent<String>],
        source: String,
        clippingEndDate: Date) -> RawTokenUsage {
        var result = RawTokenUsage()

        for entry in dedup.values {
            result.inputTokens += entry.input
            result.outputTokens += entry.output
            result.cacheReadTokens += entry.cacheRead
            result.cacheWriteTokens += entry.cacheWrite

            let modelKey = normalizedModelID(entry.model)
            let entryCost: Double
            if let priceLookupKey = modelKey ?? entry.model,
               let price = modelPrice(for: priceLookupKey, at: entry.timestamp) {
                entryCost = price.cost(
                    input: entry.input,
                    output: entry.output,
                    cacheRead: entry.cacheRead,
                    cacheWrite: entry.cacheWrite - entry.cacheWriteOneHour,
                    cacheWriteOneHour: entry.cacheWriteOneHour)
                result.cost += entryCost
            } else {
                entryCost = 0
            }

            result.accumulatePerModelUsage(
                model: modelKey,
                source: source,
                totalTokens: entry.input + entry.output + entry.cacheRead + entry.cacheWrite,
                cost: entryCost)

            result.recordTokenEvent(
                timestamp: entry.timestamp,
                source: source,
                model: modelKey,
                inputTokens: entry.input,
                outputTokens: entry.output,
                cacheReadTokens: entry.cacheRead,
                cacheWriteTokens: entry.cacheWrite,
                cost: entryCost,
                attribution: entry.attribution)
        }

        result.mergeActivityEvents(
            activityEvents,
            source: source,
            clippingEndDate: clippingEndDate)

        return result
    }

    static func parseUsageRecords(at url: URL) throws -> [ClaudeCachedUsageRecord] {
        var records: [ClaudeCachedUsageRecord] = []
        let decoder = JSONDecoder()
        try forEachBoundedJSONLLine(at: url, limits: .default) { line, index in
            // The cache's line indices must remain file-relative for id-less records.
            if let record = try parseUsageRecord(line: line, index: index, decoder: decoder) {
                guard records.count < PiCompatibleReadLimits.default.maximumEventCount else {
                    throw PiCompatibleReaderError.tooManyEvents(records.count + 1)
                }
                records.append(record)
            }
        }
        return records
    }

    static func parseUsageRecords(from lines: [String]) -> [ClaudeCachedUsageRecord] {
        let decoder = JSONDecoder()
        return lines.enumerated().compactMap { item in
            try? parseUsageRecord(line: item.element, index: item.offset, decoder: decoder)
        }
    }

    private static func parseUsageRecord(
        line: String,
        index: Int,
        decoder: JSONDecoder) throws -> ClaudeCachedUsageRecord? {
        let raw: ClaudeRawMessage
        do {
            raw = try decoder.decode(ClaudeRawMessage.self, from: Data(line.utf8))
        } catch {
            throw LocalUsageReaderDiagnosticError.decodeFailed(source: "Claude Code", stage: "session")
        }
        guard case let .assistantWithUsage(assistant) = raw else { return nil }
        guard let msg = assistant, let timestamp = msg.timestamp, let date = DateParser.parse(timestamp) else {
            throw LocalUsageReaderDiagnosticError.decodeFailed(source: "Claude Code", stage: "session usage")
        }
        let usage = msg.message.usage

        let cacheWrite = cacheWriteTokens(for: usage)

        return ClaudeCachedUsageRecord(
            lineIndex: index,
            timestamp: date.timeIntervalSince1970,
            requestId: msg.requestId,
            sessionID: msg.sessionID,
            cwd: msg.cwd,
            messageID: msg.message.id,
            model: msg.message.model,
            input: usage.inputTokens ?? 0,
            output: usage.outputTokens ?? 0,
            cacheRead: usage.cacheReadInputTokens ?? 0,
            cacheWrite: cacheWrite.total,
            cacheWriteOneHour: cacheWrite.oneHour)
    }

    private static func cacheWriteTokens(for usage: ClaudeRawMessage.Message.Usage) -> (total: Int, oneHour: Int) {
        let oneHour = max(usage.cacheCreation?.ephemeral1HourInputTokens ?? 0, 0)
        if let aggregate = usage.cacheCreationInputTokens, aggregate >= 0 {
            return (aggregate, min(aggregate, oneHour))
        }

        let fiveMinutes = max(usage.cacheCreation?.ephemeral5MinuteInputTokens ?? 0, 0)
        let sum = fiveMinutes.addingReportingOverflow(oneHour)
        guard !sum.overflow else {
            return (0, 0)
        }
        return (sum.partialValue, oneHour)
    }

    private static func resolveAttributionHomeDirectory(projectsURLOverride: URL?) -> URL {
        guard let projectsURLOverride,
              projectsURLOverride.lastPathComponent == "projects" else {
            return homeDir()
        }
        let claudeDirectory = projectsURLOverride.deletingLastPathComponent()
        guard claudeDirectory.lastPathComponent == ".claude" else {
            return homeDir()
        }
        return claudeDirectory.deletingLastPathComponent()
    }
}

// MARK: - Private Types

private struct ClaudeReadDiagnostic: LocalizedError {
    let errorDescription: String?

    static func redactingPaths(in error: Error) -> Error {
        guard let sourceError = error as? PiCompatibleReaderError else { return error }
        let description: String
        switch sourceError {
        case .unreadableFile:
            description = "Claude Code source could not be read."
        case .fileTooLarge:
            description = "Claude Code source exceeds the supported size."
        case let .invalidUTF8(_, line):
            description = "Claude Code source contains invalid UTF-8 at line \(line + 1)."
        case .tooManyFiles, .tooManyEvents, .tooManyEntries:
            return error
        }
        return Self(errorDescription: description)
    }
}

private struct Entry {
    let messageID: String?
    let timestamp: Date
    let model: String?
    let input, output, cacheRead, cacheWrite, cacheWriteOneHour: Int
    let attribution: UsageAttribution?

    @discardableResult
    func reportResponse(to collect: (String) -> Void) -> Bool {
        guard RawTokenUsage.keepsTokenEvent(
            inputTokens: input, outputTokens: output,
            cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite) else { return false }
        if let id = messageID?.trimmedNonEmpty { collect(id) }
        return true
    }

    func mergedMax(with other: Entry) -> Entry {
        Entry(
            messageID: messageID ?? other.messageID,
            timestamp: max(timestamp, other.timestamp),
            model: model ?? other.model,
            input: max(input, other.input),
            output: max(output, other.output),
            cacheRead: max(cacheRead, other.cacheRead),
            cacheWrite: max(cacheWrite, other.cacheWrite),
            cacheWriteOneHour: max(cacheWriteOneHour, other.cacheWriteOneHour),
            attribution: bestUsageAttribution(attribution, other.attribution))
    }
}

private struct ActivitySeries {
    let activityStreamID: String
    var modelKey: String?
    var timestampsBySource: [String: [Date]]

    mutating func record(timestamp: Date, sourceStreamID: String, modelKey: String?) {
        timestampsBySource[sourceStreamID, default: []].append(timestamp)
        self.modelKey = self.modelKey ?? modelKey
    }

    var events: [ActivityTimeEvent<String>] {
        bestTimestamps.map { timestamp in
            ActivityTimeEvent(
                streamID: activityStreamID,
                timestamp: timestamp,
                key: UsageModelGrouping.groupingKey(for: modelKey))
        }
    }

    private var bestTimestamps: [Date] {
        timestampsBySource.values
            .map { timestamps in
                Array(Set(timestamps)).sorted()
            }
            .max { lhs, rhs in
                if lhs.count != rhs.count {
                    return lhs.count < rhs.count
                }

                let lhsDuration = duration(of: lhs)
                let rhsDuration = duration(of: rhs)
                if lhsDuration != rhsDuration {
                    return lhsDuration < rhsDuration
                }

                return (lhs.first ?? .distantFuture) > (rhs.first ?? .distantFuture)
            } ?? []
    }

    private func duration(of timestamps: [Date]) -> TimeInterval {
        guard let first = timestamps.first, let last = timestamps.last else { return 0 }
        return last.timeIntervalSince(first)
    }
}

private func attribution(
    for record: ClaudeCachedUsageRecord,
    streamID: String,
    homeDirectory: URL,
    inferProjectFromStream: Bool) -> UsageAttribution {
    let sessionID = record.sessionID
        ?? usageSessionID(fromPath: streamID).trimmedNonEmpty
        ?? record.requestId

    if let cwd = record.cwd?.trimmedNonEmpty {
        return UsageAttribution(
            projectPath: cwd,
            sessionID: sessionID,
            quality: .exact)
    }

    if inferProjectFromStream, let attribution = inferredAttributionFromClaudeStreamID(
        streamID,
        sessionID: sessionID,
        homeDirectory: homeDirectory) {
        return attribution
    }

    return UsageAttribution(
        sessionID: sessionID,
        quality: .unknown)
}

private func inferredAttributionFromClaudeStreamID(
    _ streamID: String,
    sessionID: String?,
    homeDirectory: URL) -> UsageAttribution? {
    guard streamID.contains("/") else {
        guard let projectName = streamID.trimmedNonEmpty else { return nil }
        return UsageAttribution(
            projectName: projectName,
            sessionID: sessionID,
            quality: .inferred)
    }

    let url = URL(fileURLWithPath: streamID)
    let parentName = url.deletingLastPathComponent().lastPathComponent.trimmedNonEmpty
    guard let parentName, parentName != "." else {
        return nil
    }

    if parentName.hasPrefix("-") {
        guard let projectName = projectNameFromClaudeEncodedFolder(
            parentName,
            homeDirectory: homeDirectory) else {
            return nil
        }
        return UsageAttribution(
            projectName: projectName,
            sessionID: sessionID,
            quality: .inferred)
    }

    guard let projectPath = url.deletingLastPathComponent().path.trimmedNonEmpty else { return nil }
    return UsageAttribution(
        projectPath: projectPath,
        sessionID: sessionID,
        quality: .inferred)
}

private func projectNameFromClaudeEncodedFolder(
    _ parentName: String,
    homeDirectory: URL) -> String? {
    let encodedHomePath = homeDirectory.path.replacingOccurrences(of: "/", with: "-")
    if parentName.hasPrefix(encodedHomePath) {
        let suffix = parentName.dropFirst(encodedHomePath.count)
        if let projectName = String(suffix).trimmingLeadingHyphens.trimmedNonEmpty {
            return projectName
        }
    }

    return parentName.trimmingLeadingHyphens.trimmedNonEmpty
}

private extension String {
    var trimmingLeadingHyphens: String {
        String(drop { $0 == "-" })
    }
}
