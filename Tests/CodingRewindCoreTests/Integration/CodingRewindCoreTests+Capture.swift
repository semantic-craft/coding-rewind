// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("Quick capture preserves pasted bytes and reopens a standalone web link after restart")
    @MainActor
    func quickCaptureOffline() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let environment = [StoragePaths.qaEnvironmentKey: "1"]
        let capturer = StubCapturer(selection: CapturedSelection(text: "Unexpected selection", bundleIdentifier: "fixture", appName: "Fixture"))
        let coordinator = try AppCoordinator(paths: paths, environment: environment, capturer: capturer)
        let code = "    let value = \"原文\"  \n\n        print(value)\n"
        let link = "https://example.org/documentation#retry"
        #expect(await coordinator.captureQuickClip("  \n") == .failed(.emptySelection))
        guard case .queuedOffline(let codeID) = await coordinator.captureQuickClip(code),
              case .queuedOffline(let linkID) = await coordinator.captureQuickClip(link) else {
            Issue.record("Expected text and URL in the offline queue")
            return
        }
        let reopened = try AppCoordinator(paths: paths, environment: environment, capturer: capturer)
        let persisted = reopened.outbox.loadEntries()
        #expect(persisted.count == 2)
        let codeEntry = try #require(persisted.first { $0.clientClipId == codeID })
        #expect(codeEntry.memoContent.hasPrefix("#rewind/pending #source/macos\n"))
        #expect(codeEntry.memoContent.hasSuffix("\n\n" + code))
        #expect(codeEntry.commentContent == nil)
        let linkEntry = try #require(persisted.first { $0.clientClipId == linkID })
        let card = try #require(MemosWireFormat.parseMemo(
            id: linkID, rawContent: linkEntry.memoContent, createdAt: linkEntry.createdAt, now: Date(), isOfflinePending: true
        ))
        #expect(card.sourceTitle == "example.org")
        #expect(card.sourceURL == link)
        #expect(linkEntry.memoContent.hasSuffix("\n\n" + link))
        #expect(linkEntry.commentContent == nil)
    }

    @Test("Original retry reads exact bytes without uploading again")
    func originalSurvivesInterruptedDelivery() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queueURL = dir.appendingPathComponent("outbox.jsonl")
        let outbox = OfflineOutbox(fileURL: queueURL)
        let original = try ClipOriginal(filename: ".example.png", data: Data([0xff, 0xd8, 0, 0xff, 0xd9]))
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let clipID = "rw-original-test"
        let content = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "## Extracted text\n\nretry worker", sourcePlatform: "macos",
            sourceTitle: original.filename, sourceURL: nil, capturedAt: now, hasContext: false, hasOriginal: true
        )
        try outbox.enqueue(OutboxEntry(clientClipId: clipID, memoContent: content, commentContent: nil, createdAt: now, original: original))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let fixture = OriginalMemosFixture(clipID: clipID, original: original, content: content)
        MockMemosURLProtocol.register(suiteID: suiteID) { request, body in
            await fixture.respond(to: request, body: body)
        }
        let client = MemosClient(session: makeMockSession())
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))

        let first = try await outbox.flush(using: client, baseURL: baseURL, token: "fixture-token")
        #expect(first.flushed.isEmpty)
        #expect(first.remaining.first?.originalUploadAttempted == true)
        #expect(first.remaining.first?.original == original)
        let restarted = OfflineOutbox(fileURL: queueURL)
        let second = try await restarted.flush(using: client, baseURL: baseURL, token: "fixture-token")
        #expect(second.flushed.map(\.clientClipId) == [clipID])
        #expect(second.remaining.isEmpty)
        #expect(await fixture.attachmentWrites == 1)
        #expect(try await client.downloadOriginal(clipID: clipID, baseURL: baseURL, token: "fixture-token") == original)

        let updated = MemosWireFormat.updatingSnippetMetadata(rawContent: content, title: "New", archived: true)
        let record = try #require(MemosWireFormat.parseSnippetRecord(id: clipID, rawContent: updated, createdAt: now, dataOrigin: .remote))
        #expect(record.hasOriginal)
        #expect(record.verbatimText == "## Extracted text\n\nretry worker")
    }

    @Test("Delete and replay cannot overlap for a pending original")
    func originalLeaseBlocksConcurrentDeletion() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let queue = OfflineOutbox(fileURL: paths.outboxFileURL)
        let clipID = "rw-original-race"
        let original = try ClipOriginal(filename: "evidence.log", data: Data([0, 1, 2]))
        try queue.enqueue(OutboxEntry(clientClipId: clipID, memoContent: "queued original", commentContent: nil, original: original))
        let repository = SnippetRepository(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"])
        do {
            let lease = try queue.beginOriginalOperation(clipID: clipID)
            defer { lease.release() }
            await #expect(throws: RewindError.originalBusy) {
                try await repository.deleteSnippet(id: clipID)
            }
            #expect(queue.loadEntries().first?.original == original)
        }
        let snapshot = try #require(queue.loadEntries().first)
        #expect(try await repository.deleteSnippet(id: clipID).deleted)
        let metadataEdit = OutboxEntry(
            clientClipId: clipID, memoContent: "updated title", commentContent: nil,
            createdAt: snapshot.createdAt, original: original
        )
        #expect(throws: RewindError.snippetNotFound(clipID)) {
            try queue.replaceEntry(snapshot, with: metadataEdit)
        }
        #expect(queue.loadEntries().isEmpty)
    }

    @Test("OriginalOperationLease release deterministically unlocks and is idempotent across fd reuse")
    func originalLeaseReleaseIsDeterministicAndIdempotent() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let queue = OfflineOutbox(fileURL: paths.outboxFileURL)
        let clipID = "rw-original-lease-idempotent"

        let first = try queue.beginOriginalOperation(clipID: clipID)
        try withExtendedLifetime(first) {
            #expect(throws: RewindError.originalBusy) {
                _ = try queue.beginOriginalOperation(clipID: clipID)
            }

            first.release()

            let second = try queue.beginOriginalOperation(clipID: clipID)
            defer { second.release() }

            first.release()

            #expect(throws: RewindError.originalBusy) {
                _ = try queue.beginOriginalOperation(clipID: clipID)
            }

            second.release()

            let third = try queue.beginOriginalOperation(clipID: clipID)
            third.release()
        }
    }

    @Test("Overlapping capture requests create one offline clip")
    @MainActor
    func captureReentrancy() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let capturer = GatedCapturer()
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: capturer)
        let first = Task { await coordinator.captureSelection() }
        await capturer.waitUntilStarted()
        let busyOutcome = await coordinator.captureSelection()
        #expect(busyOutcome == .ignoredBusy)
        #expect(await coordinator.captureQuickClip("Concurrent manual draft") == .ignoredBusy)
        await capturer.finish()
        let firstOutcome = await first.value
        if case .queuedOffline = firstOutcome {} else { Issue.record("Expected .queuedOffline, got \(firstOutcome)") }
        #expect(await capturer.calls == 1)
        #expect(coordinator.outbox.loadEntries().count == 1)
        #expect(!coordinator.isCapturingSelection)
    }

    @Test("captureSelection rolls back optimistic card from memory and cache when outbox enqueue throws", arguments: [false, true])
    @MainActor
    func outboxEnqueueFailureRollsBackProvisionalCard(configuredRemoteFails: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let existing = try #require(MemosWireFormat.parseMemo(
            id: "existing-card",
            rawContent: "#rewind/ready #source/macos\n\nExisting persisted card",
            createdAt: Date()
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([existing])

        if configuredRemoteFails {
            MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (-1, Data()) }
        }
        let env: [String: String] = configuredRemoteFails
            ? [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "fixture-token",
                StoragePaths.qaEnvironmentKey: "1"
            ]
            : [StoragePaths.qaEnvironmentKey: "1"]

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Unpersisted phantom candidate",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity"
            ))
        )
        coordinator.focusAndCheckCard(id: existing.id)

        let lockCollisionDir = paths.outboxFileURL.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lockCollisionDir, withIntermediateDirectories: true)

        let outcome = await coordinator.captureSelection()
        if case .failed = outcome {} else {
            Issue.record("Expected .failed when outbox.enqueue throws, got \(outcome)")
        }

        #expect(coordinator.cards.map(\.id) == [existing.id])
        #expect(coordinator.checkedCardIDs == Set([existing.id]))
        #expect(coordinator.focusedCardID == existing.id)
        #expect(coordinator.hotCache.loadCards().map(\.id) == [existing.id])
        #expect(coordinator.isErrorBanner)
    }

    @Test("captureSelection returns structured saved, queuedOffline, and failed outcomes")
    @MainActor
    func captureSelectionReturnsStructuredOutcomes() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "memoId" })?.value ?? "srv-1"
            let parsed = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let content = (parsed["content"] as? String) ?? "#rewind/pending #source/antigravity\n\nsaved"
            let payload: [String: Any] = [
                "name": "memos/\(memoID)",
                "content": content,
                "createTime": "2026-11-14T05:00:00Z"
            ]
            return (200, try! JSONSerialization.data(withJSONObject: payload))
        }

        let onlineCoordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Saved highlight",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity"
            ))
        )
        let savedOutcome = await onlineCoordinator.captureSelection()
        if case .saved(let cardID, let sourceTitle) = savedOutcome {
            #expect(cardID.hasPrefix("rw-"))
            #expect(sourceTitle == "Antigravity")
        } else {
            Issue.record("Expected .saved outcome, got \(savedOutcome)")
        }

        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (-1, Data()) }
        let offlineOutcome = await onlineCoordinator.captureSelection()
        if case .queuedOffline(let cardID) = offlineOutcome {
            #expect(cardID.hasPrefix("rw-"))
        } else {
            Issue.record("Expected .queuedOffline outcome, got \(offlineOutcome)")
        }

        let emptyCoordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(
                text: "   ",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity"
            ))
        )
        #expect(await emptyCoordinator.captureSelection() == .failed(.emptySelection))
    }

    @Test("captureSelection(optimisticRemoteSync: true) returns immediately after durable outbox write and flushes idempotently in background")
    @MainActor
    func optimisticFastCapturePersistsOutboxAndSyncsInBackground() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let gate = MemosResponseGate()
        let receivedMemoIDs = LockedBox<[String]>([])
        let nowISO = MemosWireFormat.formatISO8601UTC(Date())
        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                let comps = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
                let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "srv-opt"
                receivedMemoIDs.withValue { $0.append(memoID) }
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await gate.response()
                let dto: [String: Any] = [
                    "name": "memos/\(memoID)",
                    "content": content,
                    "createTime": nowISO
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-opt-fast",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Optimistic fast popup selection",
                bundleIdentifier: "com.openai.codex",
                appName: "ChatGPT"
            ))
        )

        // Returns immediately while remote POST is still blocked by `gate`!
        let outcome = await coord.captureSelection(optimisticRemoteSync: true)
        guard case .queuedOffline(let localID) = outcome else {
            Issue.record("Expected immediate .queuedOffline outcome, got \(outcome)")
            return
        }
        #expect(coord.cards.first?.id == localID)
        #expect(coord.cards.first?.isOfflinePending == true)
        #expect(coord.outbox.loadEntries().map(\.clientClipId) == [localID])
        #expect(coord.hotCache.loadCards().contains(where: { $0.id == localID }))

        // Background task reaches the server with the exact idempotent clientClipId.
        await gate.waitForRequests(1)
        #expect(receivedMemoIDs.withValue { $0 } == [localID])

        // Release server response -> background flush completes, drains outbox, and clears isOfflinePending.
        await gate.release(0, status: 200)
        for _ in 0..<100 where coord.outbox.loadEntries().isEmpty == false || coord.cards.first?.isOfflinePending == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coord.outbox.loadEntries().isEmpty)
        #expect(coord.cards.first?.id == localID)
        #expect(coord.cards.first?.isOfflinePending == false)
        #expect(coord.checkedCardIDs.contains(localID))
    }
}
