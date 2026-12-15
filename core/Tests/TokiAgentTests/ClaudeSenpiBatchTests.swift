import Foundation
import TokiUsageCore
import XCTest
@testable import TokiUsageReaders

final class ClaudeSenpiBatchTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let start = Date(timeIntervalSince1970: 1_788_825_600)
    private var end: Date {
        start.addingTimeInterval(86400)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func test_sharedResponseUsesNativeUsageAcrossAllReadModes() async throws {
        let readers = try fixture()
        let batch = LocalUsageReaderRegistry.readersForBatch(readers)
        async let native = batch[0].readUsage(from: start, to: end)
        async let delegated = batch[1].readUsage(from: start, to: end)
        let (claude, senpi) = try await (native, delegated)
        XCTAssertEqual(claude.totalTokens, 12)
        XCTAssertEqual(senpi.totalTokens, 24)
        XCTAssertEqual(senpi.tokenEvents.count, 2)
        XCTAssertEqual(senpi.cost, 0.5)
        XCTAssertEqual(senpi.perModel.values.first?.totalTokens, 24)
        let total = try await batch[1].readTotalTokens(from: start, to: end)
        XCTAssertEqual(total, 24)
        let output = try await batch[1].readOutputTokens(from: start, to: end)
        let nativeOutput = try await batch[0].readOutputTokens(from: start, to: end)
        XCTAssertEqual(output + nativeOutput, 6)
    }

    func test_disabledOrOutOfRangeClaudeKeepsSenpiUsage() async throws {
        let readers = try fixture()
        let disabled = LocalUsageReaderRegistry.readersForBatch(readers, enabled: ["Claude Code": false])
        let standalone = try await disabled[1].readUsage(from: start, to: end)
        XCTAssertEqual(standalone.totalTokens, 45)
        let batch = LocalUsageReaderRegistry.readersForBatch(readers)
        let later = try await batch[1].readUsage(from: start.addingTimeInterval(90), to: end)
        XCTAssertEqual(later.totalTokens, 45)
    }

    func test_failedClaudeDoesNotSuppressSenpiOrHideError() async throws {
        let batch = try LocalUsageReaderRegistry.readersForBatch(fixture(malformed: true))
        let usage = try await batch[1].readUsage(from: start, to: end)
        XCTAssertEqual(usage.totalTokens, 45)
        do {
            _ = try await batch[0].readUsage(from: start, to: end)
            XCTFail("Claude should still report the malformed record")
        } catch {
            XCTAssertTrue(error is LocalUsageReaderDiagnosticError)
        }
    }

    private func fixture(malformed: Bool = false) throws -> [any TokenReader] {
        let projects = root.appendingPathComponent("projects")
        let sessions = root.appendingPathComponent("sessions")
        for folder in [projects, sessions] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let native = #"{"type":"assistant","requestId":"request","timestamp":"2026-09-08T00:01:00Z","#
            + #""message":{"id":"shared","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":2}}}"#
        try Data((malformed ? native + "\n{" : native).utf8).write(to: projects.appendingPathComponent("one.jsonl"))
        let rows = ["shared", "different", ""].enumerated().map { index, id in
            #"{"type":"message","id":"m\#(index)","timestamp":"2026-09-08T00:02:00Z","#
                + #""message":{"role":"assistant","model":"claude-opus-5","responseId":"\#(id)","#
                + #""usage":{"input":10,"output":\#(index == 0 ? 11 : 2),"cost":{"total":0.25}}}}"#
        }
        let header = #"{"type":"session","id":"test","timestamp":"2026-09-08T00:00:00Z"}"#
        let content = ([header] + rows).joined(separator: "\n")
        try Data(content.utf8).write(to: sessions.appendingPathComponent("two.jsonl"))
        return [
            ClaudeCodeReader(
                projectsURLOverride: projects,
                usageCache: ClaudeUsageCache(cacheURL: root.appendingPathComponent("cache.json")),
                fileIndex: UsageFileTreeIndex()),
            SenpiReader(sessionRootsOverride: [sessions]),
        ]
    }
}
