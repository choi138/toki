import Foundation
import TokiUsageCore

public extension ClaudeCodeReader {
    /// Velocity samples run every few seconds, so this skips cache pruning and leaves the full
    /// cache rewrite to the next `readUsage`.
    func readOutputTokens(from startDate: Date, to endDate: Date) async throws -> Int {
        let scan = try await scanSessions(from: startDate, to: endDate, maintainsCache: false)
        let native = Self.outputTokenTotals(
            fromSessions: scan.sessions,
            from: startDate,
            to: endDate,
            attributionHomeDirectory: attributionHomeDirectory,
            transcriptStreamIDs: scan.transcriptStreamIDs,
            excludingSessionIDs: scan.completedSessionIDs)
        let delegated = scan.delegatedUsage(from: startDate, to: endDate)
        var result = RawTokenUsage()
        result.outputTokens = native.outputTokens
        result += delegated
        try Task.checkCancellation()
        let eventCount = native.entryCount + delegated.tokenEvents.count
        guard eventCount <= PiCompatibleReadLimits.default.maximumEventCount else {
            throw PiCompatibleReaderError.tooManyEvents(eventCount)
        }
        return result.outputTokens
    }
}
