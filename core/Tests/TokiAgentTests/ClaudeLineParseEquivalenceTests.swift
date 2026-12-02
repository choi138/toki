import Foundation
import TokiUsageCore
import XCTest
@testable import TokiUsageReaders

final class ClaudeLineParseEquivalenceTests: XCTestCase {
    func test_fileParserMatchesLegacyRecordsAndDiagnostics() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("toki-claude-equivalence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("session.jsonl")

        for fixture in Self.fixtures {
            let lines = [Self.validAssistant, "", " \t ", fixture.line, Self.validAssistant]
            try Data(lines.joined(separator: "\n").utf8).write(to: file)
            XCTAssertEqual(
                try Self.outcome { try ClaudeCodeReader.parseUsageRecords(at: file) },
                try Self.outcome { try LegacyClaudeLineParser.parseUsageRecords(at: file) },
                fixture.name)
        }
    }

    func test_inMemoryParserStillSkipsBadLinesAndUsesOriginalIndices() throws {
        let lines = [Self.validAssistant, "", " \t "] + Self.fixtures.map(\.line) + [Self.validAssistant]
        XCTAssertEqual(
            try Self.encode(ClaudeCodeReader.parseUsageRecords(from: lines)),
            try Self.encode(LegacyClaudeLineParser.parseUsageRecords(from: lines)))
    }
}

private extension ClaudeLineParseEquivalenceTests {
    enum Outcome: Equatable {
        case records(Data)
        case diagnostic(source: String, stage: String)
    }

    static let validAssistant = #"{"type":"assistant","timestamp":"2026-09-08T00:01:00Z","requestId":"r","cwd":"/tmp","#
        + #""message":{"id":"m","model":"claude-sonnet","usage":{"input_tokens":10,"output_tokens":2}}}"#

    static var fixtures: [(name: String, line: String)] {
        let prefix = #"{"type":"assistant","timestamp":"2026-09-08T00:01:00Z""#
        let nested = Array(repeating: #"{"data":[{"text":"unused transcript content"}]}"#, count: 4096)
            .joined(separator: ",")
        // JSONDecoder leaves scalar validity in skipped fields unchecked. The legacy serialization pass also
        // read those fields, so it could reject invalid escapes, control characters, or malformed/overflow numbers.
        return [
            ("valid assistant", validAssistant),
            ("missing usage", prefix + #", "message":{}}"#),
            ("null usage", prefix + #", "message":{"usage":null}}"#),
            ("null usage with invalid id", prefix + #", "message":{"id":3,"usage":null}}"#),
            ("empty usage", prefix + #", "message":{"usage":{}}}"#),
            ("string token count", prefix + #", "message":{"usage":{"input_tokens":"10"}}}"#),
            ("boolean token count", prefix + #", "message":{"usage":{"output_tokens":true}}}"#),
            ("non-object usage", prefix + #", "message":{"usage":"present"}}"#),
            ("message as string", prefix + #", "message":"not an object"}"#),
            ("message as array", prefix + #", "message":[{"usage":{}}]}"#),
            ("invalid id with usage", prefix + #", "message":{"id":3,"usage":{}}}"#),
            ("invalid request with usage", prefix + #", "requestId":3,"message":{"usage":{}}}"#),
            ("timestamp number", #"{"type":"assistant","timestamp":9,"message":{"usage":{}}}"#),
            ("timestamp number without usage", #"{"type":"assistant","timestamp":9,"message":{}}"#),
            ("timestamp missing", #"{"type":"assistant","message":{"usage":{}}}"#),
            ("timestamp unparsable", #"{"type":"assistant","timestamp":"bad","message":{"usage":{}}}"#),
            ("type number", #"{"type":1,"message":{"usage":{}}}"#),
            ("type null", #"{"type":null}"#),
            ("type missing", #"{"message":{"usage":{}}}"#),
            ("non-object JSON", #"[{"type":"assistant"}]"#),
            ("invalid JSON", #"{"type":"assistant","message":{"usage":{}}"#),
            ("snake session id", prefix + #", "session_id":"snake","message":{"usage":{}}}"#),
            ("camel session id", prefix + #", "sessionId":"camel","message":{"usage":{}}}"#),
            ("camel session id wins", prefix + #", "sessionId":"camel","session_id":"snake","message":{"usage":{}}}"#),
            ("invalid alternate session id", prefix + #", "sessionId":"camel","session_id":3,"message":{"usage":{}}}"#),
            (
                "malformed cache creation",
                prefix + #", "message":{"usage":{"output_tokens":12,"#
                    + #""cache_creation":{"ephemeral_5m_input_tokens":"3","ephemeral_1h_input_tokens":4}}}}"#),
            (
                "cache creation fallback",
                prefix + #", "message":{"usage":{"output_tokens":12,"#
                    + #""cache_creation":{"ephemeral_5m_input_tokens":3,"ephemeral_1h_input_tokens":4}}}}"#),
            ("user contents", #"{"type":"user","message":{"usage":false,"content":[\#(nested)]}}"#),
            ("system contents", #"{"type":"system","message":{"model":9,"content":[\#(nested)]}}"#),
        ]
    }

    static func outcome(_ parse: () throws -> [ClaudeCachedUsageRecord]) throws -> Outcome {
        do {
            return try .records(encode(parse()))
        } catch let LocalUsageReaderDiagnosticError.decodeFailed(source, stage) {
            return .diagnostic(source: source, stage: stage)
        }
    }

    static func encode(_ records: [ClaudeCachedUsageRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(records)
    }
}

/// Reference implementation from before the parser consolidated validation and record decoding.
private enum LegacyClaudeLineParser {
    static func parseUsageRecords(at url: URL) throws -> [ClaudeCachedUsageRecord] {
        var records: [ClaudeCachedUsageRecord] = []
        let decoder = JSONDecoder()
        try forEachBoundedJSONLLine(at: url, limits: .default) { line, index in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] is String else {
                throw LocalUsageReaderDiagnosticError.decodeFailed(source: "Claude Code", stage: "session")
            }
            if let record = parseUsageRecord(line: line, index: index, decoder: decoder) {
                guard records.count < PiCompatibleReadLimits.default.maximumEventCount else {
                    throw PiCompatibleReaderError.tooManyEvents(records.count + 1)
                }
                records.append(record)
            } else if object["type"] as? String == "assistant",
                      let message = object["message"] as? [String: Any],
                      let usage = message["usage"], !(usage is NSNull) {
                throw LocalUsageReaderDiagnosticError.decodeFailed(source: "Claude Code", stage: "session usage")
            }
        }
        return records
    }

    static func parseUsageRecords(from lines: [String]) -> [ClaudeCachedUsageRecord] {
        let decoder = JSONDecoder()
        return lines.enumerated().compactMap { item -> ClaudeCachedUsageRecord? in
            parseUsageRecord(line: item.element, index: item.offset, decoder: decoder)
        }
    }

    private static func parseUsageRecord(line: String, index: Int, decoder: JSONDecoder) -> ClaudeCachedUsageRecord? {
        guard let data = line.data(using: .utf8),
              let msg = try? decoder.decode(RawMessage.self, from: data),
              msg.type == "assistant",
              let tsStr = msg.timestamp,
              let date = DateParser.parse(tsStr),
              let usage = msg.message?.usage else { return nil }

        let cacheWrite = cacheWriteTokens(for: usage)

        return ClaudeCachedUsageRecord(
            lineIndex: index,
            timestamp: date.timeIntervalSince1970,
            requestId: msg.requestId,
            sessionID: msg.sessionID,
            cwd: msg.cwd,
            messageID: msg.message?.id,
            model: msg.message?.model,
            input: usage.inputTokens ?? 0,
            output: usage.outputTokens ?? 0,
            cacheRead: usage.cacheReadInputTokens ?? 0,
            cacheWrite: cacheWrite.total,
            cacheWriteOneHour: cacheWrite.oneHour)
    }

    private static func cacheWriteTokens(for usage: RawMessage.Message.Usage) -> (total: Int, oneHour: Int) {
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

    private struct RawMessage: Decodable {
        let type: String?
        let timestamp: String?
        let requestId: String?
        let sessionId: String?
        let sessionIdSnake: String?
        let cwd: String?
        let message: Message?

        var sessionID: String? {
            sessionId ?? sessionIdSnake
        }

        enum CodingKeys: String, CodingKey {
            case type
            case timestamp
            case requestId
            case sessionId
            case sessionIdSnake = "session_id"
            case cwd
            case message
        }

        struct Message: Decodable {
            let id: String?
            let model: String?
            let usage: Usage?

            struct Usage: Decodable {
                let inputTokens: Int?
                let outputTokens: Int?
                let cacheReadInputTokens: Int?
                let cacheCreationInputTokens: Int?
                let cacheCreation: CacheCreation?

                enum CodingKeys: String, CodingKey {
                    case inputTokens = "input_tokens"
                    case outputTokens = "output_tokens"
                    case cacheReadInputTokens = "cache_read_input_tokens"
                    case cacheCreationInputTokens = "cache_creation_input_tokens"
                    case cacheCreation = "cache_creation"
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    inputTokens = try container.decodeIfPresent(Int.self, forKey: .inputTokens)
                    outputTokens = try container.decodeIfPresent(Int.self, forKey: .outputTokens)
                    cacheReadInputTokens = try container.decodeIfPresent(Int.self, forKey: .cacheReadInputTokens)
                    cacheCreationInputTokens = try container.decodeIfPresent(
                        Int.self,
                        forKey: .cacheCreationInputTokens)
                    cacheCreation = try? container.decode(CacheCreation.self, forKey: .cacheCreation)
                }

                struct CacheCreation: Decodable {
                    let ephemeral5MinuteInputTokens: Int?
                    let ephemeral1HourInputTokens: Int?

                    enum CodingKeys: String, CodingKey {
                        case ephemeral5MinuteInputTokens = "ephemeral_5m_input_tokens"
                        case ephemeral1HourInputTokens = "ephemeral_1h_input_tokens"
                    }
                }
            }
        }
    }
}
