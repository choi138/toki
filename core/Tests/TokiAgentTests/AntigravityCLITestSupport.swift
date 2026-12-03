import Foundation
import XCTest

#if os(Linux)
    import CSQLite
#else
    import SQLite3
#endif

/// Synthetic fixtures, never personal sessions. Table layout matches a local `agy` 1.5.22
/// conversation database; protobuf field numbers follow
/// junhoyeo/tokscale@255ef3364331ac6e18278f41de56f33f9b70f1ea
/// crates/tokscale-core/src/sessions/antigravity_cli.rs (MIT notice in AntigravityCLIReader.swift).
final class AntigravityCLIFixture {
    static let date = Date(timeIntervalSince1970: 1_787_227_200) // 2026-08-20 12:00 UTC

    struct Generation {
        var index: Int64?
        var responseID: String?
        var model: String? = "gemini-4-hydrogen"
        var label: String? = "Gemini 4 Hydrogen (High)"
        var input = 1000
        var totalOutput: Int?
        var cacheWrite = 0
        var cacheRead = 4000
        var thinking = 50
        var response: Int? = 200
        var stampedAt: Date?
    }

    struct Step {
        var date: Date
        var responseID: String?
        var generationIndex: Int64?
    }

    let home: URL

    var conversationsRoot: URL {
        home.appendingPathComponent(".gemini/antigravity-cli/conversations")
    }

    init() throws {
        home = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("toki-antigravity-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: conversationsRoot, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: home)
    }

    @discardableResult
    func writeConversation(
        id: String = "conversation-1",
        workspace: String? = "/synthetic/project",
        createdAt: Date? = AntigravityCLIFixture.date,
        generations: [Generation] = [],
        steps: [Step] = [],
        rawGenerationBlobs: [[UInt8]] = [],
        includesGenerationTable: Bool = true) throws -> URL {
        let url = conversationsRoot.appendingPathComponent("\(id).db")
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            throw NSError(domain: "AntigravityCLIFixture.open", code: 1)
        }
        defer { sqlite3_close(db) }
        var schema = """
        CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, metadata blob);
        CREATE TABLE trajectory_metadata_blob (id text DEFAULT "main" PRIMARY KEY, data blob);
        """
        if includesGenerationTable {
            schema += "CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0);"
        }
        try execute(db, schema)

        var trajectory: [UInt8] = []
        if let workspace {
            trajectory += AntigravityProto.bytes(1, AntigravityProto.string(1, "file://" + workspace))
        }
        if let createdAt {
            trajectory += AntigravityProto.bytes(2, AntigravityProto.timestamp(createdAt))
        }
        try insert(db, "INSERT INTO trajectory_metadata_blob (id, data) VALUES ('main', ?)", [trajectory])

        for (offset, step) in steps.enumerated() {
            var metadata = AntigravityProto.bytes(1, AntigravityProto.timestamp(step.date))
            if let responseID = step.responseID {
                metadata += AntigravityProto.bytes(9, AntigravityProto.string(11, responseID))
            }
            if let index = step.generationIndex {
                metadata += AntigravityProto.bytes(20, AntigravityProto.varint(3, UInt64(index)))
            }
            try insert(
                db,
                "INSERT INTO steps (idx, step_type, metadata) VALUES (\(offset), 15, ?)",
                [metadata])
        }

        let blobs = generations.map(Self.blob) + rawGenerationBlobs
        for (offset, blob) in blobs.enumerated() {
            let index = offset < generations.count ? generations[offset].index ?? Int64(offset) : Int64(offset)
            try insert(db, "INSERT INTO gen_metadata (idx, data) VALUES (\(index), ?)", [blob])
        }
        return url
    }

    func setModificationDate(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    static func blob(_ generation: Generation) -> [UInt8] {
        var usage = AntigravityProto.varint(1, 1669) + AntigravityProto.varint(2, UInt64(generation.input))
        if let totalOutput = generation.totalOutput {
            usage += AntigravityProto.varint(3, UInt64(totalOutput))
        }
        usage += AntigravityProto.varint(4, UInt64(generation.cacheWrite))
        usage += AntigravityProto.varint(5, UInt64(generation.cacheRead))
        usage += AntigravityProto.varint(9, UInt64(generation.thinking))
        if let response = generation.response {
            usage += AntigravityProto.varint(10, UInt64(response))
        }
        if let responseID = generation.responseID {
            usage += AntigravityProto.string(11, responseID)
        }
        var chatModel = AntigravityProto.bytes(4, usage)
        if let stampedAt = generation.stampedAt {
            chatModel += AntigravityProto.bytes(9, AntigravityProto.bytes(4, AntigravityProto.timestamp(stampedAt)))
        }
        if let model = generation.model {
            chatModel += AntigravityProto.string(19, model)
        }
        if let label = generation.label {
            chatModel += AntigravityProto.string(21, label)
        }
        return AntigravityProto.bytes(1, chatModel)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "AntigravityCLIFixture.execute", code: Int(sqlite3_errcode(db)))
        }
    }

    private func insert(_ db: OpaquePointer, _ sql: String, _ blobs: [[UInt8]]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: "AntigravityCLIFixture.prepare", code: Int(sqlite3_errcode(db)))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, blob) in blobs.enumerated() {
            _ = blob.withUnsafeBytes {
                sqlite3_bind_blob(statement, Int32(offset + 1), $0.baseAddress, Int32(blob.count), transient)
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw NSError(domain: "AntigravityCLIFixture.step", code: Int(sqlite3_errcode(db)))
        }
    }
}

enum AntigravityProto {
    static func varint(_ field: UInt64, _ value: UInt64) -> [UInt8] {
        encode(field << 3) + encode(value)
    }

    static func bytes(_ field: UInt64, _ payload: [UInt8]) -> [UInt8] {
        encode(field << 3 | 2) + encode(UInt64(payload.count)) + payload
    }

    static func string(_ field: UInt64, _ value: String) -> [UInt8] {
        bytes(field, Array(value.utf8))
    }

    static func timestamp(_ date: Date) -> [UInt8] {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        let nanos = (date.timeIntervalSince1970 - seconds) * 1_000_000_000
        return varint(1, UInt64(seconds)) + varint(2, UInt64(nanos.rounded()))
    }

    static func encode(_ value: UInt64) -> [UInt8] {
        var remaining = value
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 {
                byte |= 0x80
            }
            bytes.append(byte)
        } while remaining != 0
        return bytes
    }
}
