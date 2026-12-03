import Foundation
import TokiSyncProtocol
import XCTest
@testable import TokiAgentCore
@testable import TokiUsageReaders

final class AntigravityCLISnapshotTests: XCTestCase {
    func test_readerFlowsThroughSnapshotWithoutLeakingPathsOrConversationIDs() async throws {
        let fixture = try AntigravityCLIFixture()
        defer { fixture.remove() }
        // Snapshot retention is relative to `now`, so the fixture sits just before it.
        let now = Date()
        let stamped = now.addingTimeInterval(-600)
        for index in 0..<2 {
            try fixture.writeConversation(
                id: "conversation-\(index)",
                workspace: "/synthetic/project-\(index)",
                createdAt: stamped,
                generations: [AntigravityCLIFixture.Generation(responseID: "response-\(index)")])
        }
        let descriptor = LocalUsageReaderDescriptor(
            reader: AntigravityCLIReader(conversationsURLOverride: fixture.conversationsRoot),
            sourceLocations: [.directory(fixture.conversationsRoot, extensions: ["db", "db-wal"])],
            sourceSignatureStrategy: .allFiles)

        let snapshot = try await AgentSnapshotBuilder(
            home: fixture.home,
            environment: [:],
            readerDescriptors: [descriptor])
            .build(configuration: Self.configuration(), now: now)
        let data = try TokiSyncCoding.makeEncoder().encode(snapshot)
        let decoded = try TokiSyncCoding.makeDecoder().decode(RemoteUsageSnapshot.self, from: data)

        XCTAssertEqual(decoded.tokenEvents.count, 2)
        XCTAssertEqual(decoded.tokenEvents.reduce(0) { $0 + $1.totalTokens }, 10500)
        XCTAssertTrue(decoded.tokenEvents.allSatisfy {
            $0.provider == "google" && $0.model == "gemini-4-hydrogen"
        })
        XCTAssertEqual(Set(decoded.activityEvents.map(\.streamID)).count, 2)
        XCTAssertNoThrow(try RemoteUsageSnapshotValidator.validate(decoded, now: now))
        let encoded = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(encoded.contains(fixture.home.path))
        XCTAssertFalse(encoded.contains("conversation-0"))
        XCTAssertFalse(encoded.contains("/synthetic/project-0"))
    }

    private static func configuration() throws -> AgentConfiguration {
        try AgentConfiguration(bundle: AgentPairingBundle(
            hubURL: XCTUnwrap(URL(string: "https://hub.example.test")),
            deviceID: "antigravity-fixture",
            deviceName: "synthetic",
            uploadToken: SnapshotCipher.randomToken(),
            encryptionKey: SnapshotCipher.generateKey(),
            retentionDays: 2,
            syncIntervalSeconds: 900))
    }
}
