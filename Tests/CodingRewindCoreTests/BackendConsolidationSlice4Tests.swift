// SPDX-License-Identifier: MIT

import CodingRewindCore
import Darwin
import Foundation
import Testing

@Suite
struct BackendConsolidationSlice4Tests {
    @Test
    func handoffStoresAcceptSymlinkedAncestors() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("private/var", isDirectory: true)
        let data = target.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("var", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let linkedPath = alias.appendingPathComponent("data", isDirectory: true)

        let directories = [
            try ConversationHandoffStore(dataDirectoryURL: linkedPath).directory,
            try AntigravityActionStore(dataDirectoryURL: linkedPath).directory,
            try DSHActionStore(dataDirectoryURL: linkedPath).directory,
            try DSHCaptureBridgeStore(dataDirectoryURL: linkedPath).directory
        ]
        for directory in directories {
            #expect(directory.deletingLastPathComponent().resolvingSymlinksInPath().path == data.resolvingSymlinksInPath().path)
            var info = stat()
            #expect(lstat(directory.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700)
        }
    }

    @Test
    func queueRejectsUnsafeFilesAndAtomicallyReplacesReceipts() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ConversationHandoffStore(dataDirectoryURL: root)
        let id = UUID()
        let original = ConversationReceipt(requestId: id, state: .dispatching)
        let replacement = ConversationReceipt(requestId: id, state: .succeeded)
        let receipts = store.directory.appendingPathComponent("receipts", isDirectory: true)
        let file = receipts.appendingPathComponent(id.uuidString + ".json")

        try store.saveReceipt(original)
        let previous = try FileHandle(forReadingFrom: file)
        defer { try? previous.close() }
        try store.saveReceipt(replacement)
        #expect(try store.receipt(for: id) == replacement)
        let oldBytes = try #require(try previous.readToEnd())
        #expect(try JSONDecoder().decode(ConversationReceipt.self, from: oldBytes) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: receipts.path) == [file.lastPathComponent])

        var info = stat()
        #expect(lstat(file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        try #require(chmod(file.path, 0o640) == 0)
        #expect(throws: RewindError.self) { try store.receipt(for: id) }
        try #require(chmod(file.path, 0o600) == 0)
        let victim = root.appendingPathComponent("victim.json")
        try FileManager.default.linkItem(at: file, to: victim)
        #expect(throws: RewindError.self) { try store.receipt(for: id) }
        #expect(throws: RewindError.self) { try store.saveReceipt(original) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: victim)
        #expect(throws: RewindError.self) { try store.receipt(for: id) }
        #expect(throws: RewindError.self) { try store.saveReceipt(original) }
        #expect(try JSONDecoder().decode(ConversationReceipt.self, from: Data(contentsOf: victim)) == replacement)
        try #require(chmod(receipts.path, 0o750) == 0)
        #expect(throws: RewindError.self) { try ConversationHandoffStore(dataDirectoryURL: root) }
    }

    @Test
    func wireHeaderRoundTripPreservesVerbatimBytes() throws {
        let body = "\r\n\t e\u{301}  \r\n> **Title:** original quote\n```swift\nlet text = \"#rewind/pending\"\r\n```\n  "
        let header = "#rewind/ready #rewind/original #source/web #color/amber\r\n \t\r\n"
        let raw = header
            + "> **Title:** Original\r\n> **Session:** Session\r\n> **Context:** Context\r\n> **Keywords:** one, two\r\n"
            + "> **Source:** [Source](https://example.test/clip)\r\n\r\n"
            + body
        let updated = MemosWireFormat.updatingSnippetMetadata(rawContent: raw, title: "Updated", addTags: ["project/demo"])
        let before = try #require(MemosWireFormat.parseSnippetRecord(id: "clip", rawContent: raw, createdAt: Date(), dataOrigin: .remote))
        let after = try #require(MemosWireFormat.parseSnippetRecord(id: "clip", rawContent: updated, createdAt: Date(), dataOrigin: .remote))
        #expect(Array(before.verbatimText.utf8) == Array(body.utf8))
        #expect(Array(after.verbatimText.utf8) == Array(body.utf8))
        #expect(after.title == "Updated")
        #expect(after.sessionTopic == "Session")
        #expect(after.contextSummary == "Context")
        #expect(after.keywords == ["one", "two"])
        #expect(after.sourceURL == before.sourceURL)
        #expect(after.hasOriginal)
        #expect(after.tags.contains("project/demo"))

        let rawPending = "#rewind/pending #source/web\n\n" + body
        let ready = MemosWireFormat.updatingSnippetMetadata(rawContent: rawPending, title: "Added")
        let record = try #require(MemosWireFormat.parseSnippetRecord(id: "pending", rawContent: ready, createdAt: Date(), dataOrigin: .remote))
        #expect(record.status == .ready)
        #expect(Array(record.verbatimText.utf8) == Array(body.utf8))
    }

    private func fixtureDirectory() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/slice4-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
