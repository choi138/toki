import Foundation
import TokiUsageCore

#if os(Linux)
    import CSQLite
#else
    import SQLite3
#endif

// Conversation-database field semantics: junhoyeo/tokscale@255ef3364331ac6e18278f41de56f33f9b70f1ea,
// MIT licensed; the upstream notice is retained in AntigravityCLIReader.swift.

enum AntigravityCLIReaderError: LocalizedError, Equatable {
    case sqlite(operation: String, code: Int32)
    case changedDuringImmutableRead

    var errorDescription: String? {
        switch self {
        case let .sqlite(operation, code):
            "Antigravity CLI conversation database \(operation) failed (SQLite \(code))"
        case .changedDuringImmutableRead:
            "Antigravity CLI conversation database changed while it was read without its WAL"
        }
    }
}

/// Bounds what conversation reads copy into memory: blob rows across every database, and blob
/// bytes within one database. Both are checked per row, before the row's blob is copied.
struct AntigravityReadBudget {
    let maximumRows: Int
    let maximumBytesPerDatabase: Int
    private var rowCount = 0
    private var databaseBytes = 0

    init(maximumRows: Int, maximumBytesPerDatabase: Int) {
        self.maximumRows = maximumRows
        self.maximumBytesPerDatabase = maximumBytesPerDatabase
    }

    mutating func beginDatabase() {
        databaseBytes = 0
    }

    mutating func consumeRow(bytes: Int, database: URL) throws {
        let (rows, rowOverflow) = rowCount.addingReportingOverflow(1)
        guard !rowOverflow, rows <= maximumRows else {
            throw PiCompatibleReaderError.tooManyEvents(rowOverflow ? Int.max : rows)
        }
        let (total, byteOverflow) = databaseBytes.addingReportingOverflow(bytes)
        guard !byteOverflow, total <= maximumBytesPerDatabase else {
            throw PiCompatibleReaderError.fileTooLarge(database)
        }
        rowCount = rows
        databaseBytes = total
    }
}

enum AntigravityConversationStore {
    static func read(
        at url: URL,
        fallbackDate: Date,
        budget: inout AntigravityReadBudget) throws -> AntigravityConversation {
        let (db, immutableSnapshot) = try open(url)
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN DEFERRED TRANSACTION", nil, nil, nil) == SQLITE_OK else {
            throw AntigravityCLIReaderError.sqlite(operation: "begin", code: sqlite3_errcode(db))
        }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        budget.beginDatabase()

        let tables = try Set(rows(db, "SELECT name FROM sqlite_master WHERE type = 'table'") { statement in
            sqlite3_column_text(statement, 0).map { String(cString: $0) }
        })
        guard tables.contains("gen_metadata") else {
            return AntigravityConversation(workspacePath: nil, generations: [])
        }
        let trajectory = tables.contains("trajectory_metadata_blob")
            ? try rows(db, "SELECT data FROM trajectory_metadata_blob LIMIT 1") {
                try blob($0, column: 0, from: url, budget: &budget)
            }.first
            : nil
        // step_type 15 is a planner (model) turn; `#1` stamps it, `#9.#11` and `#20.#3` join it
        // to its generation by response ID and generation index.
        let steps = tables.contains("steps")
            ? try rows(db, "SELECT metadata FROM steps WHERE step_type = 15 AND metadata IS NOT NULL") {
                try blob($0, column: 0, from: url, budget: &budget)
            }
            : []
        let generationRows = try rows(db, "SELECT idx, data FROM gen_metadata ORDER BY idx") { statement in
            let index: Int64? = sqlite3_column_type(statement, 0) == SQLITE_NULL
                ? nil : sqlite3_column_int64(statement, 0)
            return try blob(statement, column: 1, from: url, budget: &budget).map { (index: index, data: $0) }
        }
        if let immutableSnapshot, !immutableSnapshot.isCurrent() {
            throw AntigravityCLIReaderError.changedDuringImmutableRead
        }

        var stepDatesByResponseID: [String: Date] = [:]
        var stepDatesByGenerationIndex: [Int64: Date] = [:]
        for step in steps {
            guard let date = ProtobufWire.message(1, in: step[...]).flatMap(ProtobufWire.timestamp) else { continue }
            if let responseID = ProtobufWire.message(9, in: step[...]).flatMap({ ProtobufWire.string(11, in: $0) }) {
                stepDatesByResponseID[responseID] = date
            }
            if let index = ProtobufWire.message(20, in: step[...]).flatMap({ ProtobufWire.varint(3, in: $0) }),
               let generationIndex = Int64(exactly: index) {
                stepDatesByGenerationIndex[generationIndex] = date
            }
        }
        let context = AntigravityGenerationParser.Context(
            stepDatesByResponseID: stepDatesByResponseID,
            stepDatesByGenerationIndex: stepDatesByGenerationIndex,
            sessionDate: trajectory
                .flatMap { ProtobufWire.message(2, in: $0[...]) }
                .flatMap(ProtobufWire.timestamp) ?? fallbackDate,
            sessionModels: AntigravitySessionModels(
                chatModels: generationRows.compactMap { ProtobufWire.message(1, in: $0.data[...]) }))
        return AntigravityConversation(
            workspacePath: trajectory.flatMap(workspacePath),
            generations: generationRows.compactMap {
                AntigravityGenerationParser.generation(from: $0.data[...], index: $0.index, context: context)
            })
    }

    /// `trajectory_metadata_blob.#1.#1` is the workspace folder as a `file://` URI.
    private static func workspacePath(_ trajectory: [UInt8]) -> String? {
        guard let uri = ProtobufWire.message(1, in: trajectory[...]).flatMap({ ProtobufWire.string(1, in: $0) }),
              let url = URL(string: uri), url.isFileURL else { return nil }
        return url.path.trimmedNonEmpty
    }

    private static func blob(
        _ statement: OpaquePointer?,
        column: Int32,
        from database: URL,
        budget: inout AntigravityReadBudget) throws -> [UInt8]? {
        let count = Int(sqlite3_column_bytes(statement, column))
        try budget.consumeRow(bytes: count, database: database)
        guard count > 0, let pointer = sqlite3_column_blob(statement, column) else { return nil }
        return Array(UnsafeRawBufferPointer(start: pointer, count: count))
    }

    private static func rows<Row>(
        _ db: OpaquePointer,
        _ sql: String,
        _ decode: (OpaquePointer?) throws -> Row?) throws -> [Row] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw AntigravityCLIReaderError.sqlite(operation: "prepare", code: sqlite3_errcode(db))
        }
        defer { sqlite3_finalize(statement) }
        var result: [Row] = []
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else {
                throw AntigravityCLIReaderError.sqlite(operation: "step", code: status)
            }
            if let row = try decode(statement) {
                result.append(row)
            }
        }
    }

    private static func open(_ url: URL) throws -> (OpaquePointer, SQLiteSourceSnapshot?) {
        do {
            return try (openProbed(path: url.path, flags: SQLITE_OPEN_READONLY), nil)
        } catch let AntigravityCLIReaderError.sqlite(_, code) {
            guard sqliteShouldRetryImmutableFallback(after: code),
                  let snapshot = SQLiteSourceSnapshot.captureForImmutableFallback(databaseURL: url) else {
                throw AntigravityCLIReaderError.sqlite(operation: "open", code: code)
            }
            let db = try openProbed(
                path: sqliteImmutableDatabaseURI(for: url),
                flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
            return (db, snapshot)
        }
    }

    private static func openProbed(path: String, flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw AntigravityCLIReaderError.sqlite(operation: "open", code: status)
        }
        sqlite3_busy_timeout(handle, 2000)
        // A WAL database whose -shm is gone opens fine and fails only once a statement runs.
        var statement: OpaquePointer?
        var probeStatus = sqlite3_prepare_v2(handle, "PRAGMA schema_version", -1, &statement, nil)
        if probeStatus == SQLITE_OK {
            probeStatus = sqlite3_step(statement)
        }
        sqlite3_finalize(statement)
        guard probeStatus == SQLITE_ROW || probeStatus == SQLITE_DONE else {
            sqlite3_close(handle)
            throw AntigravityCLIReaderError.sqlite(operation: "open", code: probeStatus)
        }
        return handle
    }
}

// MARK: - Protobuf wire format

/// Reads only the scalar and length-delimited fields this reader needs, without a schema.
/// Malformed input ends the scan rather than throwing, so a damaged blob reads as absent fields.
enum ProtobufWire {
    private enum Value {
        case varint(UInt64)
        case bytes(ArraySlice<UInt8>)
        case fixed
    }

    static func message(_ field: UInt64, in buffer: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        firstValue(field, in: buffer) { value in
            if case let .bytes(bytes) = value { return bytes }
            return nil
        }
    }

    static func varint(_ field: UInt64, in buffer: ArraySlice<UInt8>) -> UInt64? {
        firstValue(field, in: buffer) { value in
            if case let .varint(number) = value { return number }
            return nil
        }
    }

    /// A token count clamped into `Int`, so an oversized varint cannot wrap negative.
    static func count(_ field: UInt64, in buffer: ArraySlice<UInt8>) -> Int {
        varint(field, in: buffer).map { Int(clamping: $0) } ?? 0
    }

    static func string(_ field: UInt64, in buffer: ArraySlice<UInt8>) -> String? {
        message(field, in: buffer)
            .flatMap { String(bytes: $0, encoding: .utf8) }?
            .trimmedNonEmpty
    }

    /// `google.protobuf.Timestamp` (`#1` seconds, `#2` nanos); non-positive or malformed is absent.
    static func timestamp(_ buffer: ArraySlice<UInt8>) -> Date? {
        guard let rawSeconds = varint(1, in: buffer) else { return nil }
        let seconds = Int64(bitPattern: rawSeconds)
        let nanos = varint(2, in: buffer) ?? 0
        guard seconds > 0, nanos < 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    private static func firstValue<T>(
        _ field: UInt64,
        in buffer: ArraySlice<UInt8>,
        _ match: (Value) -> T?) -> T? {
        var position = buffer.startIndex
        while position < buffer.endIndex {
            guard let tag = readVarint(buffer, &position) else { return nil }
            let value: Value
            switch tag & 0x7 {
            case 0:
                guard let number = readVarint(buffer, &position) else { return nil }
                value = .varint(number)
            case 1, 5:
                let width = tag & 0x7 == 1 ? 8 : 4
                guard buffer.endIndex - position >= width else { return nil }
                position += width
                value = .fixed
            case 2:
                guard let rawLength = readVarint(buffer, &position),
                      let length = Int(exactly: rawLength),
                      buffer.endIndex - position >= length else { return nil }
                value = .bytes(buffer[position..<(position + length)])
                position += length
            default:
                return nil
            }
            if tag >> 3 == field, let matched = match(value) {
                return matched
            }
        }
        return nil
    }

    private static func readVarint(_ buffer: ArraySlice<UInt8>, _ position: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while position < buffer.endIndex, shift < 64 {
            let byte = buffer[position]
            position += 1
            // The tenth byte may carry only bit 63; anything larger overflows UInt64.
            if shift == 63, byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }
}
