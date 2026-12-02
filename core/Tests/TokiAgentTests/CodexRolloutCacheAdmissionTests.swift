import Foundation
import XCTest
@testable import TokiUsageReaders

final class CodexRolloutCacheAdmissionTests: XCTestCase {
    func test_codexCacheMissesOnlyOverflowOnSecondSequentialPass() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("toki-codex-cache-admission-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (0..<3).map { directory.appendingPathComponent("rollout-\($0).jsonl") }
        for file in files {
            try Data("{}\n".utf8).write(to: file)
        }
        let usage = ["2026-04-10": CodexCachedDailyUsage.zero]
        let activity = ["2026-04-10": (0..<128).map { 1_775_779_200 + TimeInterval($0) }]
        let entrySizes = try files.map { file in
            let signature = try XCTUnwrap(codexFileSignature(for: file))
            let entry = CodexRolloutUsageCacheEntry(
                fileSize: signature.fileSize,
                modifiedAt: signature.modifiedAt,
                timeZoneIdentifier: codexCacheTimeZoneIdentifier(),
                dailyUsage: usage,
                dailyActivityTimestamps: activity)
            return try JSONEncoder().encode(CodexRolloutUsageCacheFile(entries: [file.path: entry])).count
        }
        // Leave room for snapshot overhead, but not a third activity summary.
        let maximumBytes = entrySizes.dropLast().reduce(0, +) + 1024
        let cacheURL = directory.appendingPathComponent("cache.json")
        let cache = CodexRolloutUsageCache(cacheURL: cacheURL, maximumBytes: maximumBytes)

        for expectedMisses in [files, Array(files.suffix(1))] {
            let batch = await cache.beginBatch(retaining: files.map(\.path))
            var misses: [URL] = []
            for file in files where await cache.dailyUsage(for: file) == nil {
                misses.append(file)
                await cache.store(dailyUsage: usage, dailyActivityTimestamps: activity, for: file)
            }
            await cache.endBatch(batch)
            XCTAssertEqual(misses, expectedMisses)
        }

        let reloaded = CodexRolloutUsageCache(cacheURL: cacheURL, maximumBytes: maximumBytes)
        var hits: [URL] = []
        for file in files where await reloaded.dailyUsage(for: file) != nil {
            hits.append(file)
        }
        XCTAssertEqual(hits, Array(files.dropLast()))
    }

    func test_codexBatchedStoreReplacesOversizedBaseline() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("toki-codex-cache-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("rollout.jsonl")
        try Data("{}\n".utf8).write(to: file)
        let usage = ["2026-04-10": CodexCachedDailyUsage.zero]
        let cacheURL = directory.appendingPathComponent("cache.json")
        let initial = CodexRolloutUsageCache(cacheURL: cacheURL)
        await initial.store(
            dailyUsage: usage,
            dailyActivityTimestamps: ["2026-04-10": (0..<512).map { 1_775_779_200 + TimeInterval($0) }],
            for: file)
        let maximumBytes = 2 * 1024
        XCTAssertGreaterThan(try Data(contentsOf: cacheURL).count, maximumBytes)

        let cache = CodexRolloutUsageCache(cacheURL: cacheURL, maximumBytes: maximumBytes)
        let batch = await cache.beginPersistenceBatch()
        await cache.store(dailyUsage: usage, dailyActivityTimestamps: [:], for: file)
        await cache.endPersistenceBatch(batch)

        let reloaded = CodexRolloutUsageCache(cacheURL: cacheURL, maximumBytes: maximumBytes)
        let persistedUsage = await reloaded.dailyUsage(for: file)
        XCTAssertEqual(persistedUsage?["2026-04-10"]?.totalTokens, 0)
    }
}
