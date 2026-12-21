// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

private struct UnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.missingCredentials
    }
}

struct BackendConsolidationW2ATests {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".test-data/w2a-" + UUID().uuidString, isDirectory: true)

    @Test func missingCanQueueButInvalidDeveloperCredentialsCannot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        let repo = SnippetRepository(paths: paths, environment: [
            StoragePaths.memosURLEnvironmentKey: "https://example.invalid",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ])
        _ = try await repo.createSnippet(SnippetCreateInput(text: "local"))
        let queue = OfflineOutbox(fileURL: paths.outboxFileURL)
        #expect(queue.loadEntries().count == 1)
        try AtomicFile.writeUTF8("invalid", to: paths.developerCredentialsFileURL)
        await #expect(throws: DeveloperCredentialsResolver.Failure.invalidConfiguration) {
            _ = try await repo.createSnippet(SnippetCreateInput(text: "blocked"))
        }
        #expect(queue.loadEntries().count == 1)
    }

    @Test func guiAndQASkipDeveloperLookup() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        try AtomicFile.writeUTF8("invalid", to: paths.developerCredentialsFileURL)
        var environment = [
            StoragePaths.memosURLEnvironmentKey: "https://example.invalid",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let provider = MemosCredentialProvider(paths: paths, environment: environment)
        #expect(provider.request()?.resolution == .developerCredentialsFailed(.invalidConfiguration))
        #expect(provider.guiRequest()?.resolution == .missing)
        environment[StoragePaths.qaEnvironmentKey] = "1"
        let qa = MemosCredentialProvider(paths: paths, environment: environment)
        #expect(qa.request()?.resolution == .missing)
        #expect(qa.fingerprint == "qa:keychain")
    }

    @Test func concurrentPendingWritersPreserveOtherIDs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask { try PendingRemoteDeleteStore(paths: paths).record(String(index)) }
            }
            try await group.waitForAll()
        }
        let store = PendingRemoteDeleteStore(paths: paths)
        #expect(try store.load() == Set((0..<24).map(String.init)))
    }

    @Test func cacheRejectsLinkedSnapshot() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        let target = root.appendingPathComponent("target")
        try AtomicFile.writeUTF8("[]", to: target)
        try FileManager.default.createSymbolicLink(at: paths.hotCacheFileURL, withDestinationURL: target)
        let cache = HotCache(fileURL: paths.hotCacheFileURL)
        #expect(cache.loadSnapshot().rawData == nil)
        #expect(throws: (any Error).self) { _ = try cache.mergeSnapshot([], replacing: cache.loadSnapshot()) }
    }

    @Test func linkedSidecarsCannotBeReadAsEmptyDuringUpdates() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        let target = root.appendingPathComponent("target")
        try AtomicFile.writeUTF8("[]", to: target)
        for url in [paths.outboxFileURL, paths.placesCacheFileURL, paths.localNotesFileURL] {
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        }
        #expect(throws: (any Error).self) {
            _ = try OfflineOutbox(fileURL: paths.outboxFileURL).removeEntry(clientClipId: "clip")
        }
        #expect(throws: (any Error).self) {
            try PlacesCache(fileURL: paths.placesCacheFileURL).saveSnapshot([], replacing: nil)
        }
        #expect(throws: (any Error).self) {
            _ = try LocalNotesStore(fileURL: paths.localNotesFileURL).removeNotes(for: "clip")
        }
    }

    @Test @MainActor func hostMigrationAndSelectionRespectLock() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        let url = root.appendingPathComponent("conversation-host.json")
        let lock = url.appendingPathExtension("lock")
        let fm = FileManager.default
        try AtomicFile.writeUTF8(#""codex""#, to: url)
        try fm.createSymbolicLink(at: lock, withDestinationURL: url)
        func start() throws -> AppCoordinator {
            try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: UnusedCapturer())
        }
        #expect(throws: (any Error).self) { _ = try start() }
        try fm.removeItem(at: lock)
        let coordinator = try start()
        #expect(coordinator.conversationHost == .dsh)
        try fm.removeItem(at: lock)
        try fm.createSymbolicLink(at: lock, withDestinationURL: url)
        coordinator.conversationHost = .antigravity
        #expect(try String(contentsOf: url, encoding: .utf8) == #""dsh""#)
    }

    @Test func boundedReadAndExclusiveLock() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data.json")
        try AtomicFile.writeUTF8("123", to: url)
        #expect(try SidecarFile.read(at: url, maxBytes: 3) == Data("123".utf8))
        #expect(throws: (any Error).self) { _ = try SidecarFile.read(at: url, maxBytes: 2) }
        #expect(throws: (any Error).self) { _ = try SidecarFile.read(at: root) }
        try SidecarFileLock.withFileLock(at: url) {
            let fd = open(url.appendingPathExtension("lock").path, O_RDWR)
            defer { close(fd) }
            #expect(flock(fd, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK)
        }
    }

    @Test func pendingTransactionsMergeAndRejectUnsafeInputs() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        let first = PendingRemoteDeleteStore(paths: paths)
        let second = PendingRemoteDeleteStore(paths: paths)
        let url = root.appendingPathComponent("pending-remote-deletes.json")
        try first.record("b")
        try second.record("a")
        #expect(try String(contentsOf: url, encoding: .utf8) == #"["a","b"]"#)
        try first.clear("b")
        #expect(try second.load() == ["a"])
        let fm = FileManager.default
        let lock = url.appendingPathExtension("lock")
        try fm.removeItem(at: lock)
        try fm.createSymbolicLink(at: lock, withDestinationURL: url)
        #expect(throws: (any Error).self) { _ = try first.load() }
        #expect(throws: (any Error).self) { try first.clear("a") }
        try fm.removeItem(at: lock)
        let target = root.appendingPathComponent("original")
        try fm.moveItem(at: url, to: target)
        try fm.createSymbolicLink(at: url, withDestinationURL: target)
        #expect(throws: (any Error).self) { try first.record("c") }
        #expect(try String(contentsOf: target, encoding: .utf8) == #"["a"]"#)
        try fm.removeItem(at: url)
        try AtomicFile.writeUTF8("invalid", to: url)
        #expect(throws: (any Error).self) { try second.record("c") }
        #expect(try String(contentsOf: url, encoding: .utf8) == "invalid")
    }
}
