import Foundation
import TokiSyncProtocol

struct PiCompatibleReadLimits: Equatable {
    static let `default` = PiCompatibleReadLimits(
        maximumFileCount: 50000,
        maximumFileBytes: 256 * 1024 * 1024,
        maximumLineBytes: 4 * 1024 * 1024,
        maximumEventCount: RemoteUsageSnapshotValidator.maximumTokenEventCount,
        maximumEntryCount: 500_000)

    let maximumFileCount: Int
    let maximumFileBytes: Int
    let maximumLineBytes: Int
    let maximumEventCount: Int
    let maximumEntryCount: Int

    var maximumUnreconciledEventCount: Int {
        maximumEventCount > Int.max / 2 ? Int.max : maximumEventCount * 2
    }

    init(
        maximumFileCount: Int,
        maximumFileBytes: Int,
        maximumLineBytes: Int,
        maximumEventCount: Int,
        maximumEntryCount: Int? = nil) {
        self.maximumFileCount = maximumFileCount
        self.maximumFileBytes = maximumFileBytes
        self.maximumLineBytes = maximumLineBytes
        self.maximumEventCount = maximumEventCount
        self.maximumEntryCount = maximumEntryCount
            ?? Self.defaultEntryCount(for: maximumFileCount)
    }

    private static func defaultEntryCount(for maximumFileCount: Int) -> Int {
        let (scaled, overflow) = maximumFileCount.multipliedReportingOverflow(by: 10)
        return overflow ? Int.max : max(maximumFileCount, scaled)
    }
}

enum PiCompatibleReaderError: LocalizedError, Equatable {
    case tooManyFiles(Int)
    case fileTooLarge(URL)
    case invalidUTF8(URL, line: Int)
    case unreadableFile(URL)
    case tooManyEvents(Int)
    case tooManyEntries(Int)

    var errorDescription: String? {
        switch self {
        case let .tooManyFiles(count):
            "The session source contains too many files (\(count))."
        case let .fileTooLarge(url):
            "The session file \(url.lastPathComponent) exceeds the supported size."
        case let .invalidUTF8(url, line):
            "The session file \(url.lastPathComponent) contains invalid UTF-8 at line \(line + 1)."
        case let .unreadableFile(url):
            "The session file \(url.lastPathComponent) could not be read."
        case let .tooManyEvents(count):
            "The session source contains too many usage events (\(count))."
        case let .tooManyEntries(count):
            "The session source contains too many filesystem entries (\(count))."
        }
    }
}

/// `FileHandle.read` hands back autoreleased buffers, and a background task drains its pool only when the
/// task ends, so reading many large logs in one task would keep every chunk alive until the whole read ends.
func readChunk(from handle: FileHandle, upToCount count: Int) throws -> Data? {
    #if canImport(ObjectiveC)
        let chunk = try autoreleasepool { try handle.read(upToCount: count) }
    #else
        let chunk = try handle.read(upToCount: count)
    #endif
    return chunk
}

func forEachBoundedJSONLLine(
    at url: URL,
    limits: PiCompatibleReadLimits,
    _ body: (String, Int) throws -> Void) throws {
    try forEachBoundedJSONLRecord(at: url, limits: limits) { data, index in
        try consumeJSONLLine(data, at: url, lineIndex: index, body)
    }
}

func forEachBoundedJSONLRecord(
    at url: URL,
    limits: PiCompatibleReadLimits,
    _ body: (Data, Int) throws -> Void) throws {
    try Task.checkCancellation()
    let handle: FileHandle
    do {
        handle = try FileHandle(forReadingFrom: url)
    } catch {
        throw PiCompatibleReaderError.unreadableFile(url)
    }
    defer { try? handle.close() }
    try validateFileSizeAndRewind(handle, at: url, limits: limits)

    var scanner = UsageLineScanner(maximumBytes: limits.maximumLineBytes)
    var consumedBytes = 0

    while true {
        try Task.checkCancellation()
        let chunk: Data
        do {
            guard let data = try readChunk(from: handle, upToCount: 64 * 1024),
                  !data.isEmpty else {
                break
            }
            chunk = data
        } catch {
            throw PiCompatibleReaderError.unreadableFile(url)
        }

        let (nextConsumedBytes, overflow) = consumedBytes.addingReportingOverflow(chunk.count)
        guard !overflow, nextConsumedBytes <= limits.maximumFileBytes else {
            throw PiCompatibleReaderError.fileTooLarge(url)
        }
        consumedBytes = nextConsumedBytes
        try scanner.append(chunk, body)
    }

    do {
        guard try handle.seekToEnd() <= UInt64(limits.maximumFileBytes) else {
            throw PiCompatibleReaderError.fileTooLarge(url)
        }
    } catch let error as PiCompatibleReaderError {
        throw error
    } catch {
        throw PiCompatibleReaderError.unreadableFile(url)
    }

    try Task.checkCancellation()
    try scanner.finish(body)
}

/// A tool result can span many chunks. Discard its remaining bytes through the newline
/// while keeping physical line numbers stable for diagnostics and id-less usage records.
struct UsageLineScanner {
    let maximumBytes: Int
    private(set) var nextLineIndex: Int
    private var pending = Data()
    private var discarding = false

    init(maximumBytes: Int, initialLineIndex: Int = 0) {
        self.maximumBytes = maximumBytes
        nextLineIndex = initialLineIndex
    }

    mutating func append(_ chunk: Data, _ body: (Data, Int) throws -> Void) throws {
        var start = chunk.startIndex
        while start < chunk.endIndex {
            let end = chunk[start...].firstIndex(of: 0x0A) ?? chunk.endIndex
            if !discarding, start < end {
                // A final CR may be followed by LF in the next chunk. Further content
                // counts that CR against the limit via pending.count.
                let contentBytes = end - start - (chunk[end - 1] == 0x0D ? 1 : 0)
                if contentBytes > maximumBytes - pending.count {
                    pending.removeAll(keepingCapacity: true)
                    discarding = true
                } else {
                    pending.append(chunk[start..<end])
                }
            }
            guard end < chunk.endIndex else { return }
            try finishLine(body)
            start = chunk.index(after: end)
        }
    }

    mutating func finish(_ body: (Data, Int) throws -> Void) throws {
        if discarding || !pending.isEmpty { try finishLine(body) }
    }

    private mutating func finishLine(_ body: (Data, Int) throws -> Void) throws {
        if !discarding { try body(pending, nextLineIndex) }
        nextLineIndex += 1
        pending.removeAll(keepingCapacity: true)
        discarding = false
    }
}

private func validateFileSizeAndRewind(
    _ handle: FileHandle,
    at url: URL,
    limits: PiCompatibleReadLimits) throws {
    do {
        guard try handle.seekToEnd() <= UInt64(limits.maximumFileBytes) else {
            throw PiCompatibleReaderError.fileTooLarge(url)
        }
        try handle.seek(toOffset: 0)
    } catch let error as PiCompatibleReaderError {
        throw error
    } catch {
        throw PiCompatibleReaderError.unreadableFile(url)
    }
}

/// Validates and trims a bounded UTF-8 line, then releases transient JSON objects after its callback.
func consumeJSONLLine(
    _ rawData: Data,
    at url: URL,
    lineIndex: Int,
    _ body: (String, Int) throws -> Void) throws {
    var data = rawData
    if data.last == 0x0D {
        data.removeLast()
    }
    guard !data.isEmpty else { return }
    guard let line = String(data: data, encoding: .utf8) else {
        throw PiCompatibleReaderError.invalidUTF8(url, line: lineIndex)
    }
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return }
    #if canImport(ObjectiveC)
        try autoreleasepool { try body(trimmed, lineIndex) }
    #else
        try body(trimmed, lineIndex)
    #endif
}

func boundedUsageTokenCount(_ value: Int?) -> Int {
    min(
        max(0, value ?? 0),
        RemoteUsageSnapshotValidator.maximumTokenCountPerBucket)
}

func boundedUsageCost(_ value: Double?) -> Double {
    guard let value, value.isFinite else { return 0 }
    return min(max(0, value), RemoteUsageSnapshotValidator.maximumCostPerEvent)
}

func boundedRecordedUsageCost(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value >= 0 else { return nil }
    return min(value, RemoteUsageSnapshotValidator.maximumCostPerEvent)
}
