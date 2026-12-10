import Foundation
import TokiUsageCore
import XCTest
@testable import TokiUsageReaders

final class ClaudeOutputTokenParityTests: XCTestCase {
    func testOutputTokensMatchFullReadAcrossDuplicatesIdlessRecordsRangesAndTranscripts() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-output-parity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent(".claude/projects")
        let transcripts = home.appendingPathComponent(".claude/transcripts")
        try writeLines([
            assistantLine(session: "alpha", requestID: "shared", output: 5, at: "2026-04-10T01:00:00Z"),
            assistantLine(session: "alpha", requestID: "shared", output: 9, at: "2026-04-10T01:00:01Z"),
            assistantLine(session: "alpha", requestID: nil, output: 3, at: "2026-04-10T01:00:02Z"),
            assistantLine(session: "alpha", requestID: "outside", output: 100, at: "2026-04-20T01:00:00Z"),
        ], to: projects.appendingPathComponent("-alpha/alpha.jsonl"))
        try writeLines([
            assistantLine(session: "beta", requestID: "shared", output: 7, at: "2026-04-10T02:00:00Z"),
            assistantLine(session: "beta", requestID: "beta-only", output: 4, at: "2026-04-10T02:00:01Z"),
            assistantLine(session: "beta", requestID: "empty", input: 0, output: 0, at: "2026-04-10T02:00:02Z"),
        ], to: projects.appendingPathComponent("-beta/beta.jsonl"))
        try writeLines([
            assistantLine(session: "gamma", requestID: "transcript", output: 2, at: "2026-04-10T03:00:00Z"),
        ], to: transcripts.appendingPathComponent("gamma.jsonl"))
        let reader = ClaudeCodeReader(
            projectsURLOverride: projects,
            usageCache: ClaudeUsageCache(cacheURL: home.appendingPathComponent("cache.json")),
            fileIndex: UsageFileTreeIndex(),
            transcriptsURLOverride: transcripts,
            attributionHomeDirectory: home)
        let start = try XCTUnwrap(DateParser.parse("2026-04-10T00:00:00Z"))
        let end = try XCTUnwrap(DateParser.parse("2026-04-12T00:00:00Z"))

        let fullUsage = try await reader.readUsage(from: start, to: end)
        let outputTokens = try await reader.readOutputTokens(from: start, to: end)
        let scan = try await reader.scanSessions(from: start, to: end, maintainsCache: false)
        let totals = ClaudeCodeReader.outputTokenTotals(
            fromSessions: scan.sessions,
            from: start,
            to: end,
            attributionHomeDirectory: home,
            transcriptStreamIDs: scan.transcriptStreamIDs,
            excludingSessionIDs: scan.completedSessionIDs)

        XCTAssertEqual(fullUsage.outputTokens, 18)
        XCTAssertEqual(outputTokens, fullUsage.outputTokens)
        XCTAssertEqual(fullUsage.tokenEvents.count, 4)
        XCTAssertEqual(totals.eventCount, fullUsage.tokenEvents.count)
    }

    private func assistantLine(
        session: String,
        requestID: String?,
        input: Int = 1,
        output: Int,
        at timestamp: String) -> [String: Any] {
        var message: [String: Any] = [
            "model": "claude-sonnet-4-6",
            "usage": ["input_tokens": input, "output_tokens": output],
        ]
        var line: [String: Any] = ["type": "assistant", "timestamp": timestamp, "sessionId": session]
        if let requestID {
            message["id"] = "message-\(requestID)"
            line["requestId"] = requestID
        }
        line["message"] = message
        return line
    }

    private func writeLines(_ lines: [[String: Any]], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        for line in lines {
            try data.append(JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]))
            data.append(0x0A)
        }
        try data.write(to: file)
    }
}
