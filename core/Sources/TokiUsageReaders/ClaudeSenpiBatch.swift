import Foundation
import TokiUsageCore

public extension LocalUsageReaderRegistry {
    /// Use once per aggregation. A disabled or failed Claude reader cannot claim Senpi responses.
    static func readersForBatch(
        _ readers: [any TokenReader],
        enabled: [String: Bool] = [:]) -> [any TokenReader] {
        guard let claude = readers.first(where: { $0 is ClaudeCodeReader }) as? ClaudeCodeReader,
              let senpi = readers.first(where: { $0 is SenpiReader }) as? SenpiReader,
              enabled[claude.name] != false, enabled[senpi.name] != false else { return readers }

        let batch = ClaudeSenpiBatch(claude: claude)
        return readers.map { reader in
            if reader is ClaudeCodeReader { return BatchReader(name: reader.name, batch: batch, senpi: nil) }
            if reader is SenpiReader { return BatchReader(name: reader.name, batch: batch, senpi: senpi) }
            return reader
        }
    }
}

private struct BatchReader: TokenReader {
    let name: String
    let batch: ClaudeSenpiBatch
    let senpi: SenpiReader?

    func readUsage(from start: Date, to end: Date) async throws -> RawTokenUsage {
        try await read(from: start, to: end, outputOnly: false)
    }

    func readOutputTokens(from start: Date, to end: Date) async throws -> Int {
        try await read(from: start, to: end, outputOnly: true).outputTokens
    }

    private func read(from start: Date, to end: Date, outputOnly: Bool) async throws -> RawTokenUsage {
        guard let senpi else {
            return try await batch.result(from: start, to: end, outputOnly: outputOnly).usage
        }
        return try await senpi.readUsage(from: start, to: end) {
            do {
                return try await batch.result(from: start, to: end, outputOnly: outputOnly).ids
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Claude reports its own failure. Keep the independent Senpi data.
                return []
            }
        }
    }
}

/// Share the same successful Claude scan with Senpi even when the readers finish out of order.
/// IDs never enter exported events or the sync protocol.
private actor ClaudeSenpiBatch {
    struct Read {
        var usage = RawTokenUsage()
        var ids = Set<String>()
    }

    private let claude: ClaudeCodeReader
    private struct Pending {
        let start: Date
        let end: Date
        let outputOnly: Bool
        let task: Task<Read, Error>
    }

    private var current: Pending?

    init(claude: ClaudeCodeReader) {
        self.claude = claude
    }

    func result(from start: Date, to end: Date, outputOnly: Bool) async throws -> Read {
        try Task.checkCancellation()
        let task: Task<Read, Error>
        if let current, current.start == start, current.end == end, current.outputOnly == outputOnly {
            task = current.task
        } else {
            task = Task { [claude] in
                var read = Read()
                if outputOnly {
                    read.usage.outputTokens = try await claude.readOutputTokens(from: start, to: end) {
                        read.ids.insert($0)
                    }
                } else {
                    read.usage = try await claude.readUsage(from: start, to: end, maintainsCache: true) {
                        read.ids.insert($0)
                    }
                }
                return read
            }
            current = Pending(start: start, end: end, outputOnly: outputOnly, task: task)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
