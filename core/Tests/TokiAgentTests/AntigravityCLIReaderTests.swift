import Foundation
import TokiUsageCore
import XCTest
@testable import TokiUsageReaders

final class AntigravityCLIReaderTests: XCTestCase {
    private typealias Generation = AntigravityCLIFixture.Generation
    private typealias Step = AntigravityCLIFixture.Step

    private let start = AntigravityCLIFixture.date.addingTimeInterval(-86400)
    private let end = AntigravityCLIFixture.date.addingTimeInterval(86400)

    override func tearDown() {
        ModelPricingSupplement.install([:])
        super.tearDown()
    }

    func test_tokensKeepThinkingSeparateFromResponseOutput() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: [
            Generation(
                responseID: "r1",
                input: 120,
                totalOutput: 250,
                cacheWrite: 7,
                cacheRead: 900,
                thinking: 50,
                response: 200),
        ])

        let usage = try await read(fixture)

        // `#3` total output already contains `#9` thinking; counting it would double the output.
        XCTAssertEqual(usage.inputTokens, 120)
        XCTAssertEqual(usage.outputTokens, 200)
        XCTAssertEqual(usage.reasoningTokens, 50)
        XCTAssertEqual(usage.cacheReadTokens, 900)
        XCTAssertEqual(usage.cacheWriteTokens, 7)
        XCTAssertEqual(usage.totalTokens, 1277)
        let event = try XCTUnwrap(usage.tokenEvents.first)
        XCTAssertEqual(event.source, "Antigravity CLI")
        XCTAssertEqual(event.model, "gemini-4-hydrogen")
        XCTAssertEqual(event.provider, "google")
        XCTAssertEqual(event.attribution?.projectPath, "/synthetic/project")
        XCTAssertEqual(event.attribution?.quality, .exact)
        XCTAssertTrue(event.attribution?.sessionID?.hasPrefix("antigravitycli:") == true)
        XCTAssertFalse(event.attribution?.sessionID?.contains("conversation-1") == true)
    }

    func test_outputFallsBackToTotalMinusThinkingWithoutResponseOutput() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "r1", totalOutput: 300, thinking: 40, response: nil),
            Generation(responseID: "r2", totalOutput: 10, thinking: 40, response: nil),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.outputTokens), [260, 0])
        XCTAssertEqual(usage.reasoningTokens, 80)
    }

    func test_eachGenerationIsDatedByItsPlannerStep() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        let first = AntigravityCLIFixture.date.addingTimeInterval(600)
        let second = AntigravityCLIFixture.date.addingTimeInterval(1200)
        let explicit = AntigravityCLIFixture.date.addingTimeInterval(1800)
        try fixture.writeConversation(
            generations: [
                Generation(index: 0, responseID: "by-response"),
                Generation(index: 1, responseID: nil),
                Generation(index: 2, responseID: "explicit", stampedAt: explicit),
                Generation(index: 3, responseID: "unmatched"),
            ],
            steps: [
                Step(date: first, responseID: "by-response"),
                Step(date: second, generationIndex: 1),
                Step(date: AntigravityCLIFixture.date.addingTimeInterval(9999), responseID: "explicit"),
            ])

        let usage = try await read(fixture)

        XCTAssertEqual(
            usage.tokenEvents.map(\.timestamp),
            [AntigravityCLIFixture.date, first, second, explicit])
    }

    func test_sessionStartFallsBackToFileModificationDate() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        let url = try fixture.writeConversation(createdAt: nil, generations: [Generation(responseID: "r1")])
        let modified = AntigravityCLIFixture.date.addingTimeInterval(3600)
        try fixture.setModificationDate(modified, of: url)

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.timestamp), [modified])
        XCTAssertEqual(usage.tokenEvents.first?.attribution?.projectName, "project")
    }

    func test_duplicateResponseIDsAndEmptyOrMalformedGenerationsAreSkipped() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(
            id: "a",
            generations: [
                Generation(responseID: "shared"),
                Generation(responseID: "shared"),
                Generation(responseID: "empty", input: 0, cacheRead: 0, thinking: 0, response: 0),
            ],
            rawGenerationBlobs: [[0x0A, 0xFF, 0x01], [0xFF]])
        try fixture.writeConversation(id: "b", generations: [Generation(responseID: "shared")])

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.count, 1)
        XCTAssertEqual(usage.totalTokens, 5250)
    }

    func test_windowFiltersGenerationsAndSkipsDatabasesUnchangedSinceItsStart() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        let inside = AntigravityCLIFixture.date.addingTimeInterval(60)
        try fixture.writeConversation(
            id: "current",
            generations: [
                Generation(responseID: "early", stampedAt: AntigravityCLIFixture.date.addingTimeInterval(-7200)),
                Generation(responseID: "inside", stampedAt: inside),
            ])
        let stale = try fixture.writeConversation(
            id: "stale",
            generations: [Generation(responseID: "mislabelled", stampedAt: inside)])
        try fixture.setModificationDate(AntigravityCLIFixture.date.addingTimeInterval(-3600), of: stale)

        let usage = try await read(fixture, from: AntigravityCLIFixture.date, to: end)

        XCTAssertEqual(usage.tokenEvents.map(\.timestamp), [inside])
    }

    func test_missingDirectoryAndDatabaseWithoutGenerationsReadAsEmpty() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        let missing = AntigravityCLIReader(
            conversationsURLOverride: fixture.home.appendingPathComponent("absent"))
        let empty = try await missing.readUsage(from: start, to: end)
        XCTAssertEqual(empty.totalTokens, 0)

        try fixture.writeConversation(includesGenerationTable: false)
        let usage = try await read(fixture)
        XCTAssertEqual(usage.totalTokens, 0)
        XCTAssertTrue(usage.tokenEvents.isEmpty)
    }

    func test_bareGemini4IDIsPricedFromTheGoogleCatalogEntry() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        ModelPricingSupplement.install([
            "gemini/gemini-4-hydrogen": ModelPrice(
                inputPerMillion: 1.5, outputPerMillion: 7.5, cacheReadPerMillion: 0.075, cacheWritePerMillion: 0),
        ])
        try fixture.writeConversation(generations: [
            Generation(
                responseID: "priced",
                input: 1_000_000,
                cacheRead: 1_000_000,
                thinking: 500_000,
                response: 500_000),
            Generation(responseID: "unpriced", model: "gemini-4-unreleased", label: "Unreleased"),
        ])

        let usage = try await read(fixture)

        let priced = try XCTUnwrap(usage.tokenEvents.first { $0.model == "gemini-4-hydrogen" })
        XCTAssertEqual(priced.cost, 1.5 + 7.5 + 0.075, accuracy: 0.000001)
        XCTAssertEqual(priced.costIsKnown, true)
        let unpriced = try XCTUnwrap(usage.tokenEvents.first { $0.model == "gemini-4-unreleased" })
        XCTAssertEqual(unpriced.cost, 0)
        XCTAssertEqual(unpriced.costIsKnown, false)
        XCTAssertEqual(usage.cost, priced.cost, accuracy: 0.000001)
    }

    func test_geminiHomeOverrideSelectsConversationsDirectory() {
        let home = URL(fileURLWithPath: "/tmp/toki-antigravity-home")
        XCTAssertEqual(
            LocalUsageReaderPaths(homeDirectory: home, environment: [:]).antigravityCLIConversations.path,
            "/tmp/toki-antigravity-home/.gemini/antigravity-cli/conversations")
        XCTAssertEqual(
            LocalUsageReaderPaths(homeDirectory: home, environment: ["GEMINI_CLI_HOME": "/srv/gemini"])
                .antigravityCLIConversations.path,
            "/srv/gemini/antigravity-cli/conversations")
    }

    /// Distinct per-generation stamps keep event order equal to insertion order.
    private func inOrder(_ generations: [Generation]) -> [Generation] {
        generations.enumerated().map { offset, generation in
            var stamped = generation
            stamped.stampedAt = AntigravityCLIFixture.date.addingTimeInterval(Double(offset) * 60)
            return stamped
        }
    }

    private func read(
        _ fixture: AntigravityCLIFixture,
        from startDate: Date? = nil,
        to endDate: Date? = nil) async throws -> RawTokenUsage {
        try await AntigravityCLIReader(conversationsURLOverride: fixture.conversationsRoot)
            .readUsage(from: startDate ?? start, to: endDate ?? end)
    }
}

// MARK: - Model attribution

extension AntigravityCLIReaderTests {
    func test_missingResponseModelIsRecoveredFromSiblingDisplayLabel() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "named", model: "gemini-4-neon", label: "Gemini 4 Neon (High)"),
            Generation(responseID: "unnamed", model: nil, label: "Gemini 4 Neon (High)"),
            Generation(responseID: "unknown-label", model: nil, label: "Gemini 9 Unseen"),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.model), ["gemini-4-neon", "gemini-4-neon", nil])
    }

    func test_ambiguousDisplayLabelIsNotUsedForRecovery() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "a", model: "gemini-4-neon", label: "Shared"),
            Generation(responseID: "b", model: "gemini-4-hydrogen", label: "Shared"),
            Generation(responseID: "c", model: nil, label: "Shared"),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.model), ["gemini-4-neon", "gemini-4-hydrogen", nil])
    }

    func test_unlabelledGenerationUsesTheConversationsOnlyModel() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "a", model: "gemini-4-hydrogen", label: "Gemini 4 Hydrogen (High)"),
            Generation(responseID: "b", model: nil, label: nil),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.model), ["gemini-4-hydrogen", "gemini-4-hydrogen"])
    }

    func test_internalRoutesResolveToPublicModelIDs() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "a", model: "gemini-flash-worker-agy", label: "Gemini 4 Hydrogen (Orchestrator)"),
            Generation(responseID: "b", model: "gemini-pro-default", label: "Gemini 3.1 Pro (High)"),
            Generation(responseID: "c", model: "gemini-default", label: "Gemini 3.5 Flash (High)"),
            Generation(responseID: "d", model: "gemini-default", label: "Unmapped Router Label"),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(
            usage.tokenEvents.map(\.model),
            ["gemini-4-hydrogen", "gemini-3.1-pro", "gemini-3.5-flash", "gemini-default"])
    }

    func test_labelTiedToTwoModelsDoesNotFallBackToItsFixedMapping() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "a", model: "gemini-4-neon", label: "Gemini 3.5 Flash (High)"),
            Generation(responseID: "b", model: "gemini-4-hydrogen", label: "Gemini 3.5 Flash (High)"),
            Generation(responseID: "c", model: nil, label: "Gemini 3.5 Flash (High)"),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.model), ["gemini-4-neon", "gemini-4-hydrogen", nil])
    }

    func test_routesToOnePublicModelStillCountAsTheConversationsOnlyModel() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: inOrder([
            Generation(responseID: "a", model: "gemini-3-flash-a", label: "Gemini 3.5 Flash (High)"),
            Generation(responseID: "b", model: "gemini-3-flash-b", label: "Gemini 3.5 Flash (High)"),
            Generation(responseID: "c", model: nil, label: nil),
        ]))

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.model), Array(repeating: "gemini-3.5-flash", count: 3))
    }
}

// MARK: - Duplicates and bounds

extension AntigravityCLIReaderTests {
    func test_outOfWindowCopyDoesNotSuppressItsInWindowDuplicate() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: [
            Generation(responseID: "shared", stampedAt: AntigravityCLIFixture.date.addingTimeInterval(-2 * 86400)),
            Generation(responseID: "shared", stampedAt: AntigravityCLIFixture.date),
        ])

        let usage = try await read(fixture)

        XCTAssertEqual(usage.tokenEvents.map(\.timestamp), [AntigravityCLIFixture.date])
    }

    func test_rowBudgetStopsTheReadBeforeEveryRowIsCopied() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(
            generations: (0..<3).map { Generation(responseID: "r\($0)") },
            steps: (0..<3).map { Step(date: AntigravityCLIFixture.date, responseID: "r\($0)") })
        // Two events allow four examined rows: the trajectory row and three steps fit, the
        // first generation row does not.
        let reader = AntigravityCLIReader(
            conversationsURL: fixture.conversationsRoot,
            limits: PiCompatibleReadLimits(
                maximumFileCount: 10, maximumFileBytes: 1 << 20, maximumLineBytes: 1 << 20, maximumEventCount: 2))

        do {
            _ = try await reader.readUsage(from: start, to: end)
            XCTFail("Expected the row budget to stop the read")
        } catch let error as PiCompatibleReaderError {
            XCTAssertEqual(error, .tooManyEvents(5))
        }
    }

    func test_byteBudgetStopsAnOversizedDatabase() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        try fixture.writeConversation(generations: [Generation(responseID: "r1")])
        let reader = AntigravityCLIReader(
            conversationsURL: fixture.conversationsRoot,
            limits: PiCompatibleReadLimits(
                maximumFileCount: 10, maximumFileBytes: 8, maximumLineBytes: 1 << 20, maximumEventCount: 100))

        do {
            _ = try await reader.readUsage(from: start, to: end)
            XCTFail("Expected the byte budget to stop the read")
        } catch let PiCompatibleReaderError.fileTooLarge(url) {
            XCTAssertEqual(url.lastPathComponent, "conversation-1.db")
        }
    }

    func test_varintWiderThanUInt64IsRejected() {
        let maximum: [UInt8] = [0x08] + Array(repeating: 0xFF, count: 9) + [0x01]
        let overflowing: [UInt8] = [0x08] + Array(repeating: 0xFF, count: 9) + [0x02]

        XCTAssertEqual(ProtobufWire.varint(1, in: maximum[...]), UInt64.max)
        XCTAssertNil(ProtobufWire.varint(1, in: overflowing[...]))
    }
}
