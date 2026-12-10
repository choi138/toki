public extension RawTokenUsage {
    /// Whether `recordTokenEvent` keeps an event for these counts, for readers that enforce event limits
    /// without building events.
    static func keepsTokenEvent(
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        cost: Double = 0) -> Bool {
        guard let totalTokens = checkedUsageEventTokenTotal(
            inputTokens,
            outputTokens,
            cacheReadTokens,
            cacheWriteTokens,
            reasoningTokens) else {
            return false
        }
        return totalTokens > 0 || cost > 0
    }
}
