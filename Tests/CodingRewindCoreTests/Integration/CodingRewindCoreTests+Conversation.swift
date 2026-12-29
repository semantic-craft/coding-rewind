// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("HUD resumes an uncertain request, never resends it, and requires explicit acknowledgment")
    @MainActor
    func uncertainConversationRecovery() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL)
        let current = try store.submit(prompt: "private prompt", cardIDs: ["memo"], markSynthesized: false)
        let capturer = StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        let coordinator = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(coordinator.checkedCardIDs == ["memo"])
        coordinator.markSynthesizedOnLaunch = true
        #expect(await coordinator.launchChecked(in: .antigravity, waitSeconds: 0) == .failed(state: .unknown))
        coordinator.endUnconfirmedConversation()
        #expect(try store.current()?.markSynthesized == false)
        #expect(try store.current()?.requestId == current.requestId)
        #expect(try store.pendingRequests().count == 1)
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .unknown))
        try store.removeRequest(current.requestId)
        #expect(await coordinator.launchChecked(in: .antigravity, waitSeconds: 0) == .failed(state: .unknown))
        #expect(coordinator.canEndUnconfirmedConversation)
        coordinator.endUnconfirmedConversation()
        #expect(try store.current() == nil)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(await coordinator.launchChecked(in: .antigravity, waitSeconds: 0) == nil)
        #expect(try store.pendingRequests().isEmpty)
    }

    @Test("Changing the selected host cannot replace an existing request or its archive intent", arguments: ConversationHost.allCases)
    @MainActor
    func persistedConversationWins(host: ConversationHost) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: host)
        let current = try store.submit(prompt: "original prompt", cardIDs: ["original-card"], markSynthesized: true)
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .unknown))
        try store.removeRequest(current.requestId)
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [:],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        let other: ConversationHost = host == .dsh ? .antigravity : .dsh
        coordinator.conversationHost = other
        coordinator.markSynthesizedOnLaunch = false
        coordinator.checkedCardIDs = ["changed-card"]
        #expect(await coordinator.launchChecked(in: other, waitSeconds: 0) == .failed(state: .unknown))
        #expect(coordinator.effectiveConversationHost == host)
        #expect(try store.current() == current)
        let otherStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: other)
        #expect(try otherStore.current() == nil)
        #expect(try store.pendingRequests().isEmpty)
        let restored = try AppCoordinator(paths: paths, environment: [:], capturer: coordinator.capturer)
        #expect(restored.conversationHost == other)
        #expect(restored.effectiveConversationHost == host)
        #expect(restored.canEndUnconfirmedConversation)
    }

    @Test("A confirmed DSH prefill clears current without explicit separate open step and allows reopen")
    @MainActor
    func confirmedDSHPrefillAndReopen() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        let current = try store.submit(prompt: "already filled", cardIDs: ["memo"], markSynthesized: false)
        let threadID = UUID().uuidString
        let reference = ConversationReference(host: .dsh, id: threadID)
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .succeeded, conversationId: threadID))
        try store.removeRequest(current.requestId)
        var opened: [ConversationReference] = []
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [:],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        coordinator.onOpenConversation = { opened.append($0); return true }
        #expect(await coordinator.launchChecked(waitSeconds: 0) == .succeeded(reference))
        #expect(!coordinator.isErrorBanner)
        #expect(coordinator.activeConversationHost == nil)
        #expect(try store.current() == nil)
        #expect(coordinator.confirmedConversation == reference)
        coordinator.reopenConfirmedConversation()
        #expect(opened == [reference])
    }

    @Test("DSH handoff receives the complete shared prompt and unknown results retain every card")
    @MainActor
    func dshSubmissionAndUnknown() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let card = try #require(MemosWireFormat.parseMemo(id: "memo", rawContent: "#rewind/ready #source/chatgpt\n\n> Title: 测试\n> Context: 上下文\n> Source: [出处](https://chatgpt.com/c/example)\n\n汉字 e\u{301}\n```swift\nlet x = 1\n\nprint(x)\n```", createdAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])
        let deliveries = DSHDeliveryRecorder()
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [:],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        coordinator.onWakeHost = { host in
            guard host == .dsh else { return }
            let dshStore = coordinator.handoffStore(for: .dsh)
            if let worker = try? ConversationSidecarWorker.acquireIfUnlocked(store: dshStore) {
                try? worker.processPending { request in
                    deliveries.record(request.prompt)
                    return (.unknown, nil)
                }
            }
        }
        coordinator.conversationHost = .dsh
        coordinator.checkedCardIDs = [card.id]
        coordinator.markSynthesizedOnLaunch = true
        #expect(await coordinator.launchChecked(waitSeconds: 0) == .failed(state: .unknown))
        coordinator.conversationHost = .antigravity
        #expect(await coordinator.launchChecked(waitSeconds: 0) == .failed(state: .unknown))
        #expect(deliveries.prompts == [ConversationPrompt.buildPrompt(for: [card])])
        #expect(coordinator.cards == [card])
        #expect(coordinator.checkedCardIDs == [card.id])
        #expect(try coordinator.handoffStore(for: .dsh).current()?.archiveCardIDs == [card.id])
        #expect(try coordinator.handoffStore(for: .antigravity).current() == nil)
        #expect(coordinator.confirmedConversation == nil)
    }

    @Test("Startup prunes stale expired and rejected handoffs while preserving unknown and succeeded recovery", arguments: [ConversationReceipt.State.expired, .rejected])
    @MainActor
    func startupPrunesTerminalFailureReceiptsAndPreservesRecoverableOnes(terminalFailure: ConversationReceipt.State) throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let capturer = StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let antigravityStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .antigravity)
        let stale = try antigravityStore.submit(prompt: "stale prompt", cardIDs: ["stale-card"], markSynthesized: true, now: baseDate)
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: stale.requestId, state: terminalFailure, updatedAt: baseDate.addingTimeInterval(10)))
        try antigravityStore.removeRequest(stale.requestId)

        let cleanCoordinator = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(cleanCoordinator.activeConversationHost == nil)
        #expect(cleanCoordinator.bannerMessage == nil)
        #expect(cleanCoordinator.checkedCardIDs.isEmpty)
        #expect(cleanCoordinator.confirmedConversation == nil)
        #expect(try cleanCoordinator.handoffStore(for: .antigravity).current() == nil)

        let staleBeforeUnknown = try antigravityStore.submit(prompt: "older stale", cardIDs: ["stale-card"], markSynthesized: false, now: baseDate)
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: staleBeforeUnknown.requestId, state: terminalFailure, updatedAt: baseDate.addingTimeInterval(5)))
        try antigravityStore.removeRequest(staleBeforeUnknown.requestId)

        let dshStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        let unknownCurrent = try dshStore.submit(prompt: "uncertain dsh", cardIDs: ["unknown-card"], markSynthesized: false, now: baseDate.addingTimeInterval(20))
        try dshStore.saveReceipt(ConversationReceipt(requestId: unknownCurrent.requestId, state: .unknown, updatedAt: baseDate.addingTimeInterval(25)))
        try dshStore.removeRequest(unknownCurrent.requestId)

        let unknownRestored = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(try unknownRestored.handoffStore(for: .antigravity).current() == nil)
        #expect(unknownRestored.activeConversationHost == .dsh)
        #expect(unknownRestored.canEndUnconfirmedConversation)
        #expect(unknownRestored.checkedCardIDs == ["unknown-card"])
        #expect(unknownRestored.bannerMessage != nil)

        try dshStore.clearCurrent(requestId: unknownCurrent.requestId)
        let staleBeforeSucceeded = try dshStore.submit(prompt: "older dsh stale", cardIDs: ["stale-dsh"], markSynthesized: false, now: baseDate)
        try dshStore.saveReceipt(ConversationReceipt(requestId: staleBeforeSucceeded.requestId, state: terminalFailure, updatedAt: baseDate.addingTimeInterval(5)))
        try dshStore.removeRequest(staleBeforeSucceeded.requestId)

        let threadID = UUID().uuidString
        let succeededCurrent = try antigravityStore.submit(prompt: "unarchived succeeded", cardIDs: ["ready-card"], markSynthesized: true, now: baseDate.addingTimeInterval(30))
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: succeededCurrent.requestId, state: .succeeded, updatedAt: baseDate.addingTimeInterval(35), conversationId: threadID))
        try antigravityStore.removeRequest(succeededCurrent.requestId)

        let succeededRestored = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(try succeededRestored.handoffStore(for: .dsh).current() == nil)
        #expect(succeededRestored.activeConversationHost == .antigravity)
        #expect(succeededRestored.confirmedConversation == ConversationReference(host: .antigravity, id: threadID))
        #expect(succeededRestored.canEndUnarchivedConversation)
        #expect(succeededRestored.checkedCardIDs == ["ready-card"])
        #expect(succeededRestored.bannerMessage != nil)
    }

    @Test("A confirmed conversation archives only successfully patched cards and retries archiving without another conversation", arguments: ConversationHost.allCases, [false, true])
    @MainActor
    func conversationArchiveFailureAndRetry(host: ConversationHost, queued: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (500, Data()) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let card = try #require(MemosWireFormat.parseMemo(
            id: "memo", rawContent: "#rewind/ready #source/macos\n\noriginal",
            createdAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)),
            isOfflinePending: queued
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])
        if queued {
            try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(
                clientClipId: card.id, memoContent: card.rawContent, commentContent: nil, createdAt: card.createdAt
            ))
        }
        var coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: host)
        coordinator.onOpenConversation = { _ in true }
        coordinator.checkedCardIDs = [card.id]
        let current = try store.submit(prompt: ConversationPrompt.buildPrompt(for: [card]), cardIDs: [card.id], markSynthesized: true)
        let conversationID = UUID().uuidString
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .succeeded, conversationId: conversationID))
        try store.removeRequest(current.requestId)
        #expect(await coordinator.launchChecked(in: host, waitSeconds: 0) == .succeeded(ConversationReference(host: host, id: conversationID)))
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.checkedCardIDs == [card.id])
        #expect(coordinator.cards == [card])
        #expect(try store.current()?.requestId == current.requestId)
        #expect(try store.pendingRequests().isEmpty)
        let freshContent = "#rewind/ready #source/macos #color/green #project/handoff\n\n> **Title:** Updated after handoff\n\noriginal"
        let freshMemo = try JSONEncoder().encode(MemoWireDTO(name: "memos/memo", content: freshContent, visibility: "PRIVATE"))
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "POST" { return (409, Data()) }
            return req.httpMethod == "GET" ? (200, freshMemo) : (204, Data())
        }
        #expect(await coordinator.launchChecked(in: host, waitSeconds: 0) == .succeeded(ConversationReference(host: host, id: conversationID)))
        let patch = try #require(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).last { $0.method == "PATCH" })
        let payload = try JSONDecoder().decode([String: String].self, from: Data(patch.body.utf8))
        let expected = "#rewind/synthesized #source/macos #color/green #project/handoff\n\n> **Title:** Updated after handoff\n\noriginal"
        #expect(payload["content"]?.utf8.elementsEqual(expected.utf8) == true)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(try store.current() == nil)
        #expect(await coordinator.launchChecked(in: host, waitSeconds: 0) == nil)
        #expect(try store.pendingRequests().isEmpty)
        try coordinator.hotCache.saveCards([card])
        coordinator = try AppCoordinator(paths: paths, environment: coordinator.environment, memosClient: coordinator.memosClient, capturer: coordinator.capturer)
        coordinator.onOpenConversation = { _ in true }
        coordinator.checkedCardIDs = [card.id, "missing-old-card"]
        let partial = try store.submit(prompt: "another confirmed conversation", cardIDs: [card.id, "missing-old-card"], markSynthesized: true)
        try store.saveReceipt(ConversationReceipt(requestId: partial.requestId, state: .succeeded, conversationId: conversationID))
        try store.removeRequest(partial.requestId)
        _ = await coordinator.launchChecked(in: host, waitSeconds: 0)
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.canEndUnarchivedConversation)
        #expect(try store.current()?.archiveCardIDs == ["missing-old-card"])
        #expect(coordinator.checkedCardIDs == ["missing-old-card"])
        _ = await coordinator.launchChecked(in: host, waitSeconds: 0)
        #expect(try store.current()?.archiveCardIDs == ["missing-old-card"])
        #expect(coordinator.isErrorBanner)
        coordinator.endUnarchivedConversation()
        #expect(try store.current() == nil)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(try store.pendingRequests().isEmpty)
    }

    @Test("AppCoordinator resumes DSH handoff across launch, tolerates external worker lock, and prunes stale terminal failures")
    @MainActor
    func dshStartupRecoveryLockContentionAndTerminalFailurePruning() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let card = try #require(MemosWireFormat.parseMemo(
            id: "c1",
            rawContent: "#rewind/ready #source/macos\n\nSnippet",
            createdAt: Date()
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])

        let crashedDSHStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        let crashedCurrent = try crashedDSHStore.submit(prompt: "crashed", cardIDs: ["c1"], markSynthesized: false)
        try crashedDSHStore.saveReceipt(ConversationReceipt(requestId: crashedCurrent.requestId, state: .dispatching))
        _ = try ConversationSidecarWorker.acquireIfUnlocked(store: crashedDSHStore)

        let relaunched = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: CapturedSelection(text: "unused", bundleIdentifier: "test", appName: "Test")),
            dshReadinessCheck: { true }
        )
        #expect(relaunched.activeConversationHost == .dsh)
        #expect(relaunched.canEndUnconfirmedConversation)
        #expect(try crashedDSHStore.receipt(for: crashedCurrent.requestId)?.state == .unknown)
        relaunched.endUnconfirmedConversation()
        #expect(try crashedDSHStore.current() == nil)

        let antigravityStore = relaunched.handoffStore(for: .antigravity)
        let earlierNow = Date().addingTimeInterval(-10)
        let staleAntigravity = try antigravityStore.submit(prompt: "expired-ag", cardIDs: ["c1"], markSynthesized: false, now: earlierNow)
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: staleAntigravity.requestId, state: .expired))

        let liveDSH = try crashedDSHStore.submit(prompt: "live-dsh", cardIDs: ["c1"], markSynthesized: false, now: Date())
        let heldWorker = try #require(try ConversationSidecarWorker.acquireIfUnlocked(store: crashedDSHStore))
        let expectedThreadID = UUID().uuidString.lowercased()

        relaunched.onWakeHost = { host in
            #expect(host == .dsh)
            #expect(relaunched.isLaunchingConversation)
            Task { @MainActor in
                do {
                    try crashedDSHStore.saveReceipt(ConversationReceipt(
                        requestId: liveDSH.requestId, state: .succeeded, conversationId: expectedThreadID
                    ))
                } catch { Issue.record(error) }
            }
        }
        defer { relaunched.onWakeHost = nil }
        let outcome = await relaunched.launchChecked(in: .dsh, waitSeconds: 3)
        withExtendedLifetime(heldWorker) {}

        #expect(outcome == .succeeded(ConversationReference(host: .dsh, id: expectedThreadID)))
        #expect(try antigravityStore.current() == nil)
        #expect(try crashedDSHStore.current() == nil)
    }

    @Test("Active conversation locks participating cards against archive and delete until cleared")
    @MainActor
    func activeConversationLocksCardsAcrossLifecycleAndRecovery() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-locks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let c1 = try #require(MemosWireFormat.parseMemo(id: "c1", rawContent: "#rewind/ready #source/macos\n\nLocked card", createdAt: now, now: now))
        let c2 = try #require(MemosWireFormat.parseMemo(id: "c2", rawContent: "#rewind/ready #source/macos\n\nFree card", createdAt: now.addingTimeInterval(-10), now: now))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([c1, c2], now: now)

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "DELETE" && req.url?.path == "/api/memos/c2" {
                return (200, Data("{}".utf8))
            }
            return (500, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-lock",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        coordinator.onWakeHost = { host in
            guard host == .dsh else { return }
            let dshStore = coordinator.handoffStore(for: .dsh)
            if let worker = try? ConversationSidecarWorker.acquireIfUnlocked(store: dshStore) {
                try? worker.processPending { _ in (.unknown, nil) }
            }
        }
        coordinator.checkedCardIDs = ["c1"]
        #expect(await coordinator.launchChecked(in: .dsh, waitSeconds: 0) == .failed(state: .unknown))
        #expect(coordinator.isCardLocked("c1"))
        #expect(!coordinator.isCardLocked("c2"))

        await coordinator.requestDeleteCards(ids: ["c1"])
        #expect(coordinator.pendingDeleteConfirmation == nil)
        #expect(coordinator.bannerMessage == L10n.banner(.cardsLockedByActiveConversation, in: .zhHans))
        #expect(coordinator.isErrorBanner)

        await coordinator.archiveCards(ids: ["c1"])
        #expect(coordinator.bannerMessage == L10n.banner(.cardsLockedByActiveConversation, in: .zhHans))
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.cards.map(\.id) == ["c1", "c2"])

        let restored = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        #expect(restored.lockedConversationCardIDs == Set(["c1"]))

        await restored.requestDeleteCards(ids: ["c2"], bypassConfirmation: true)
        #expect(restored.cards.map(\.id) == ["c1"])

        restored.endUnconfirmedConversation()
        #expect(restored.lockedConversationCardIDs.isEmpty)
        #expect(!restored.isCardLocked("c1"))

        let store = restored.handoffStore(for: .dsh)
        let pending = try store.submit(prompt: "partial", cardIDs: ["c1", "c2"], markSynthesized: true)
        try store.recordArchivedCard("c2", requestId: pending.requestId)
        try store.saveReceipt(ConversationReceipt(requestId: pending.requestId, state: .succeeded, conversationId: UUID().uuidString))
        try store.removeRequest(pending.requestId)

        let partialRestored = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        #expect(partialRestored.lockedConversationCardIDs == Set(["c1"]))
        partialRestored.endUnarchivedConversation()
        #expect(partialRestored.lockedConversationCardIDs.isEmpty)
    }
}
