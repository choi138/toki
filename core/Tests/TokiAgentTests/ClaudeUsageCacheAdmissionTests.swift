import Dispatch
import Foundation
import XCTest
@testable import TokiUsageReaders

final class ClaudeUsageCacheAdmissionTests: XCTestCase {
    func test_sortedSecondPassParsesOnlyOverflow() async throws {
        let root = try makeCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try ["aa.jsonl", "bb.jsonl", "cc.jsonl"].map { try makeCacheTestFile($0, in: root) }
        let probeURL = root.appendingPathComponent("probe.json")
        let probe = ClaudeUsageCache(cacheURL: probeURL)
        for file in files.dropLast() {
            await probe.store(records: [sampleRecord], for: file)
        }
        // Admission counts a trailing comma for every entry, including the last.
        let maximumBytes = try Data(contentsOf: probeURL).count + 1
        let cache = ClaudeUsageCache(cacheURL: root.appendingPathComponent("cache.json"), maximumBytes: maximumBytes)
        let attempts = ParseAttempts()

        for _ in 0..<2 {
            for file in files {
                let fileRecords = try await cache.records(for: file) { attempts.parse(file) }
                XCTAssertEqual(fileRecords.records.map(\.output), [sampleRecord.output])
            }
        }

        XCTAssertEqual(attempts.fileNames, ["aa.jsonl", "bb.jsonl", "cc.jsonl", "cc.jsonl"])
    }

    func test_concurrentMissesShareOneParseEvenWhenNotAdmitted() async throws {
        let root = try makeCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeCacheTestFile("aa.jsonl", in: root)
        let cache = ClaudeUsageCache(cacheURL: root.appendingPathComponent("cache.json"), maximumBytes: 0)
        let attempts = ParseAttempts()
        let started = XCTestExpectation(description: "First parser started")
        let release = DispatchSemaphore(value: 0)
        let first = Task {
            try await cache.records(for: file) {
                started.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw ParseError.notReleased }
                return attempts.parse(file)
            }
        }
        await fulfillment(of: [started], timeout: 5)

        let secondRecords = try await joinParse(on: cache, file: file, release: release) { attempts.parse(file) }
        let firstRecords = try await first.value

        XCTAssertEqual(attempts.fileNames, ["aa.jsonl"])
        XCTAssertEqual(firstRecords.records.map(\.output), [sampleRecord.output])
        XCTAssertEqual(secondRecords.records.map(\.output), firstRecords.records.map(\.output))
    }

    func test_failedParseCanBeRetried() async throws {
        let root = try makeCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeCacheTestFile("aa.jsonl", in: root)
        let cache = ClaudeUsageCache(cacheURL: root.appendingPathComponent("cache.json"))

        do {
            _ = try await cache.records(for: file) { throw ParseError.fixtureFailure }
            XCTFail("Expected the parse error")
        } catch ParseError.fixtureFailure {}

        let fileRecords = try await cache.records(for: file) { [sampleRecord] }
        XCTAssertEqual(fileRecords.records.map(\.output), [sampleRecord.output])
    }

    func test_fileRecordsRangeMatchesHalfOpenReadWindow() {
        let fileRecords = ClaudeUsageFileRecords(records: [sampleRecord])
        let timestamp = Date(timeIntervalSince1970: sampleRecord.timestamp)

        XCTAssertTrue(fileRecords.mayContainRecords(from: timestamp, to: timestamp.addingTimeInterval(1)))
        XCTAssertFalse(fileRecords.mayContainRecords(from: timestamp.addingTimeInterval(-1), to: timestamp))
        XCTAssertFalse(fileRecords.mayContainRecords(from: timestamp.addingTimeInterval(0.001), to: .distantFuture))
        XCTAssertFalse(ClaudeUsageFileRecords(records: []).mayContainRecords(from: .distantPast, to: .distantFuture))
    }
}

private func joinParse(
    on cache: isolated ClaudeUsageCache,
    file: URL,
    release: DispatchSemaphore,
    parsing parse: @escaping @Sendable () throws -> [ClaudeCachedUsageRecord]) async throws
    -> ClaudeUsageFileRecords {
    // Release on the same actor only after the joining cache call suspends.
    Task { releaseParser(release, on: cache) }
    return try await cache.records(for: file, parsing: parse)
}

private func releaseParser(_ release: DispatchSemaphore, on _: isolated ClaudeUsageCache) {
    release.signal()
}

private func makeCacheTestDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func makeCacheTestFile(_ name: String, in root: URL) throws -> URL {
    let file = root.appendingPathComponent(name)
    try Data("{}\n".utf8).write(to: file)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_750_000_000)],
        ofItemAtPath: file.path)
    return file
}

private final class ParseAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []

    var fileNames: [String] {
        lock.withLock { names }
    }

    func parse(_ file: URL) -> [ClaudeCachedUsageRecord] {
        lock.withLock { names.append(file.lastPathComponent) }
        return [sampleRecord]
    }
}

private enum ParseError: Error {
    case notReleased
    case fixtureFailure
}

private let sampleRecord = ClaudeCachedUsageRecord(
    lineIndex: 0,
    timestamp: 1_750_000_000,
    requestId: "sample-request",
    messageID: "sample-message",
    model: "claude-sonnet-4-6",
    input: 10,
    output: 2,
    cacheRead: 0,
    cacheWrite: 0)
