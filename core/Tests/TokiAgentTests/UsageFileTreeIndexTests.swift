import Foundation
import XCTest
@testable import TokiUsageReaders

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

final class UsageFileTreeIndexTests: XCTestCase {
    func test_matchesFindUsageFilesAcrossTreeChanges() throws {
        let root = try makeTreeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileManager = FileManager.default
        try writeFile("project/one.jsonl", in: root)
        try writeFile("project/notes.txt", in: root)
        try writeFile("project/.draft.jsonl", in: root)
        try writeFile(".hidden/secret.jsonl", in: root)
        try writeFile("other/session/subagents/two.jsonl", in: root)
        try fileManager.createSymbolicLink(
            at: root.appendingPathComponent("linked-project"),
            withDestinationURL: root.appendingPathComponent("project"))
        try fileManager.createSymbolicLink(
            at: root.appendingPathComponent("project/linked.jsonl"),
            withDestinationURL: root.appendingPathComponent("project/one.jsonl"))
        let index = UsageFileTreeIndex()

        try assertIndex(
            index,
            matchesFullWalkOf: root,
            expecting: ["project/one.jsonl", "other/session/subagents/two.jsonl"])

        try writeFile("project/three.jsonl", in: root)
        try writeFile("new-project/four.jsonl", in: root)
        try fileManager.removeItem(at: root.appendingPathComponent("other/session"))

        try assertIndex(index, matchesFullWalkOf: root, expecting: [
            "project/one.jsonl",
            "project/three.jsonl",
            "new-project/four.jsonl",
        ])
    }

    func test_reusesListingWhileDirectoryModificationTimeIsUnchanged() throws {
        let root = try makeTreeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project", isDirectory: true)
        try writeFile("project/one.jsonl", in: root)
        let fixedDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: project.path)
        let index = UsageFileTreeIndex()
        let initial = try relativePaths(indexFiles(index, in: root), under: root)

        try writeFile("project/two.jsonl", in: root)
        try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: project.path)
        let reused = try relativePaths(indexFiles(index, in: root), under: root)
        try FileManager.default.setAttributes(
            [.modificationDate: fixedDate.addingTimeInterval(1)],
            ofItemAtPath: project.path)
        let relisted = try relativePaths(indexFiles(index, in: root), under: root)

        XCTAssertEqual(initial, ["project/one.jsonl"])
        XCTAssertEqual(reused, ["project/one.jsonl"])
        XCTAssertEqual(relisted, ["project/one.jsonl", "project/two.jsonl"])
    }

    func test_missingRootIsEmptyUntilCreated() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("toki-file-index-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = UsageFileTreeIndex()

        let missing = try indexFiles(index, in: root)
        try writeFile("project/one.jsonl", in: root)
        let created = try relativePaths(indexFiles(index, in: root), under: root)

        XCTAssertEqual(missing, [])
        XCTAssertEqual(created, ["project/one.jsonl"])
    }

    func test_bestEffortSkipsUnreadableDirectoriesWithoutCachingThem() throws {
        try XCTSkipIf(geteuid() == 0, "Directory permissions do not restrict root.")
        let root = try makeTreeRoot()
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        try writeFile("active/session.jsonl", in: root)
        try writeFile("locked/hidden.jsonl", in: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let index = UsageFileTreeIndex()

        var bestEffortEntryCount = 0
        let bestEffort = try index.files(
            in: root,
            withExtensions: ["jsonl"],
            visitedEntryCount: &bestEffortEntryCount,
            skipsUnreadableDirectories: true)
        var strictEntryCount = 0
        XCTAssertThrowsError(try index.files(
            in: root,
            withExtensions: ["jsonl"],
            visitedEntryCount: &strictEntryCount))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        let unlocked = try relativePaths(indexFiles(index, in: root), under: root)

        XCTAssertEqual(relativePaths(bestEffort, under: root), ["active/session.jsonl"])
        XCTAssertEqual(unlocked, ["active/session.jsonl", "locked/hidden.jsonl"])
    }

    func test_entryLimitThrowsLikeFindUsageFiles() throws {
        let root = try makeTreeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile("project/one.jsonl", in: root)
        try writeFile("project/two.jsonl", in: root)

        var walkedEntryCount = 0
        XCTAssertThrowsError(try findUsageFiles(
            in: root,
            withExtensions: ["jsonl"],
            maximumEntryCount: 2,
            visitedEntryCount: &walkedEntryCount)) { error in
                XCTAssertEqual(error as? PiCompatibleReaderError, .tooManyEntries(3))
            }
        var indexedEntryCount = 0
        XCTAssertThrowsError(try UsageFileTreeIndex().files(
            in: root,
            withExtensions: ["jsonl"],
            maximumEntryCount: 2,
            visitedEntryCount: &indexedEntryCount)) { error in
                XCTAssertEqual(error as? PiCompatibleReaderError, .tooManyEntries(3))
            }
    }

    private func assertIndex(
        _ index: UsageFileTreeIndex,
        matchesFullWalkOf root: URL,
        expecting expected: Set<String>,
        file: StaticString = #filePath,
        line: UInt = #line) throws {
        var walkedEntryCount = 0
        let walked = try findUsageFiles(in: root, withExtensions: ["jsonl"], visitedEntryCount: &walkedEntryCount)
        var indexedEntryCount = 0
        let indexed = try index.files(in: root, withExtensions: ["jsonl"], visitedEntryCount: &indexedEntryCount)

        XCTAssertEqual(Set(relativePaths(indexed, under: root)), expected, file: file, line: line)
        XCTAssertEqual(
            Set(indexed.map { $0.resolvingSymlinksInPath().path }),
            Set(walked.map { $0.resolvingSymlinksInPath().path }),
            file: file,
            line: line)
        XCTAssertEqual(indexedEntryCount, walkedEntryCount, file: file, line: line)
    }

    private func indexFiles(_ index: UsageFileTreeIndex, in root: URL) throws -> [URL] {
        var visitedEntryCount = 0
        return try index.files(in: root, withExtensions: ["jsonl"], visitedEntryCount: &visitedEntryCount)
    }

    private func relativePaths(_ urls: [URL], under root: URL) -> [String] {
        let prefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return urls.map { String($0.path.dropFirst(prefix.count)) }.sorted()
    }

    private func makeTreeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("toki-file-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeFile(_ relativePath: String, in root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: url)
    }
}
