// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("MenuStatusSnapshot models connection host+port, outbox badge, recent card truncation, and focusAndCheckCard")
    @MainActor
    func menuStatusSnapshotAndFocusCardBehavior() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let configDir = dir.appendingPathComponent("GeminiConfig", isDirectory: true)
        let dshHomeDir = dir.appendingPathComponent("DSHHome", isDirectory: true)
        let paths = try StoragePaths(
            dataDirectoryURL: dataDir,
            antigravityConfigDirectoryURL: configDir,
            dshHomeDirectoryURL: dshHomeDir
        )

        let selection = CapturedSelection(
            text: "First   line\n\nSecond\tline with extra spaces that exceeds thirty-six characters easily",
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Gemini Thread",
            documentURL: "https://gemini.google.com/app/123"
        )
        var coord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: selection),
            dshBinaryURLProvider: { nil }
        )

        let initialSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false)
        #expect(initialSnap.connection == .unconfigured)
        #expect(initialSnap.hotCardCount == 0)
        #expect(initialSnap.checkedCardCount == 0)
        #expect(initialSnap.pendingOutboxCount == 0)
        #expect(initialSnap.isPluginReady == false)
        #expect(initialSnap.isDSHPluginReady == false)
        #expect(initialSnap.isAccessibilityTrusted == false)
        #expect(initialSnap.recentCards.isEmpty)
        #expect(initialSnap.headerTitle == "Coding Rewind · 0 条片段")
        #expect(initialSnap.headerSubtitle == "仅保存在本机（未配置 Memos）")
        #expect(initialSnap.toggleHUDTitle == "显示片段浮窗")
        #expect(initialSnap.attentionIssues == [.accessibilityPermission, .activeHostPlugin(.antigravity)])
        #expect(initialSnap.attentionTitle == "需要处理：辅助功能权限与 Antigravity 插件…")

        await coord.captureSelection()
        let pendingSnap = coord.menuStatusSnapshot(isHUDVisible: true, isAccessibilityTrusted: true)
        #expect(pendingSnap.hotCardCount == 1)
        #expect(pendingSnap.checkedCardCount == 1)
        #expect(pendingSnap.pendingOutboxCount == 1)
        #expect(pendingSnap.isAccessibilityTrusted == true)
        #expect(pendingSnap.headerTitle == "Coding Rewind · 1 条片段（待同步 1 条）")
        #expect(pendingSnap.headerSubtitle == "仅保存在本机（未配置 Memos）")
        #expect(pendingSnap.toggleHUDTitle == "隐藏片段浮窗")
        #expect(pendingSnap.attentionIssues == [.activeHostPlugin(.antigravity)])
        #expect(pendingSnap.attentionTitle == "需要处理：Antigravity 插件待安装或修复…")
        #expect(pendingSnap.recentCards.count == 1)
        #expect(pendingSnap.recentCards[0].sourcePlatform == "gemini")
        #expect(pendingSnap.recentCards[0].isChecked == true)
        #expect(pendingSnap.recentCards[0].titlePreview == "First line Second line with extra sp…")

        try paths.saveMemosURLString("https://memos.example.com:443/api/memos/")
        let defaultPortSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
        #expect(
            defaultPortSnap.connection == .configured(
                hostSummary: "memos.example.com",
                baseURL: try #require(URL(string: "https://memos.example.com:443"))
            )
        )
        #expect(defaultPortSnap.headerSubtitle == "Memos 已配置（memos.example.com）")

        try paths.saveMemosURLString("http://localhost:5230")
        let fakeSidecar = dir.appendingPathComponent("coding-rewind-sidecar")
        let fakeCLI = dir.appendingPathComponent("coding-rewind")
        try AtomicFile.writeUTF8("#!/bin/sh\necho '{}'\n", to: fakeSidecar, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeCLI, permissions: 0o755)
        coord.installOrRepairPlugin(sourceCLIBinaryURL: fakeCLI, sourceSidecarURL: fakeSidecar)

        let now = Date()
        coord.checkedCardIDs.removeAll()
        let menuCards = (1...6).map { idx in
            RewindCard(
                id: "c-\(idx)",
                rawContent: "#rewind/ready #source/claude\n\n> **Title:** \(idx == 1 ? "Multi line Card One" : "Card \(idx)")\n> **Source:** [Claude](https://claude.ai)\n\nBody \(idx)",
                status: .ready,
                sourcePlatform: "claude",
                title: idx == 1 ? "  Multi\n  line\tCard One  " : "Card \(idx)",
                sourceTitle: "Claude",
                verbatimText: "Body \(idx)",
                createdAt: now.addingTimeInterval(Double(-idx))
            )
        }
        try coord.hotCache.saveCards(menuCards)
        try FileManager.default.removeItem(at: paths.outboxFileURL)
        coord = try AppCoordinator(
            paths: paths,
            environment: coord.environment,
            memosClient: coord.memosClient,
            capturer: coord.capturer,
            dshBinaryURLProvider: { nil }
        )
        coord.focusAndCheckCard(id: "nonexistent-id")
        #expect(coord.checkedCardIDs.isEmpty)

        coord.focusAndCheckCard(id: "c-3")
        #expect(coord.focusedCardID == "c-3")
        #expect(coord.checkedCardIDs == Set(["c-3"]))

        let customPortSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
        #expect(
            customPortSnap.connection == .configured(
                hostSummary: "localhost:5230",
                baseURL: try #require(URL(string: "http://localhost:5230"))
            )
        )
        #expect(customPortSnap.isPluginReady == true)
        #expect(customPortSnap.isDSHPluginReady == false)
        #expect(customPortSnap.headerSubtitle == "Memos 已配置（localhost:5230）")
        #expect(customPortSnap.attentionIssues.isEmpty)
        #expect(customPortSnap.attentionTitle == nil)
        #expect(customPortSnap.recentCards.count == 5)
        #expect(customPortSnap.recentCards[0].titlePreview == "Multi line Card One")
        #expect(customPortSnap.recentCards[2].id == "c-3")
        #expect(customPortSnap.recentCards[2].isChecked == true)

        let axOnlySnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false)
        #expect(axOnlySnap.attentionIssues == [.accessibilityPermission])
        #expect(axOnlySnap.attentionTitle == "需要处理：辅助功能权限未授权…")

        coord.conversationHost = .dsh
        let dshPluginOnlySnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
        #expect(dshPluginOnlySnap.conversationHost == .dsh)
        #expect(dshPluginOnlySnap.attentionIssues == [.activeHostPlugin(.dsh)])
        #expect(dshPluginOnlySnap.attentionTitle == "需要处理：DSH 插件待安装或修复…")

        let dshBothIssuesSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false)
        #expect(dshBothIssuesSnap.attentionIssues == [.accessibilityPermission, .activeHostPlugin(.dsh)])
        #expect(dshBothIssuesSnap.attentionTitle == "需要处理：辅助功能权限与 DSH 插件…")
    }

    @Test("AppCoordinator.archiveCards handles single, batch, isOfflinePending, partial failure, unconfigured blocking, and focus shifting")
    @MainActor
    func coordinatorArchiveCardsBatchPendingAndFocusShift() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let c1 = try #require(MemosWireFormat.parseMemo(id: "c1", rawContent: "#rewind/ready #source/macos\n\nCard 1", createdAt: now.addingTimeInterval(-10), now: now))
        let c2 = try #require(MemosWireFormat.parseMemo(id: "c2", rawContent: "#rewind/pending #source/macos\n\nCard 2", createdAt: now.addingTimeInterval(-20), now: now))
        let links = [SnippetLink(kind: .supports, targetID: "rw-1001", rationale: "Evidence")]
        let linked = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: "Card 3", capturedAt: now, title: "Cached", links: links
        )
        let c3 = try #require(MemosWireFormat.parseMemo(id: "c3", rawContent: linked, createdAt: now.addingTimeInterval(-30), now: now))
        let pendingRaw = "#rewind/pending #rewind/has-ctx #source/antigravity\n\nPending flush archive"
        let pendingCtx = CaptureContext(sessionTitle: "S", prompt: "P", recentTurns: [ConversationTurn(role: "User", text: "P")])
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(
                clientClipId: "c-pending",
                memoContent: pendingRaw,
                commentContent: pendingCtx.formattedCommentMarkdown(),
                createdAt: now
            )
        )
        let cPending = try #require(MemosWireFormat.parseMemo(id: "c-pending", rawContent: pendingRaw, createdAt: now, now: now, isOfflinePending: true))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([cPending, c1, c2, c3], now: now)

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let unconfiguredCoord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        unconfiguredCoord.focusedCardID = "c1"
        await unconfiguredCoord.archiveTargetCards()
        #expect(unconfiguredCoord.bannerMessage == L10n.banner(.archiveCardBlockedOfflineOrUnconfigured, in: .zhHans))
        #expect(unconfiguredCoord.isErrorBanner)
        #expect(unconfiguredCoord.cards.count == 4)

        let freshContent = "#rewind/ready #source/macos #color/blue #project/new-place\n\n> **Title:** Updated remotely\n> **Context:** Latest summary\n\nCard 1"
        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET" {
                let content: String
                switch path {
                case "/api/memos/c1": content = freshContent
                case "/api/memos/c2": content = c2.rawContent
                case "/api/memos/c3": content = linked.replacingOccurrences(of: "Cached", with: "Latest")
                case "/api/memos/srv-pending": content = pendingRaw
                default: return (404, Data())
                }
                let dto = MemoWireDTO(name: "memos/\(path.split(separator: "/").last!)", content: content)
                return (200, try! JSONEncoder().encode(dto))
            }
            if req.httpMethod == "POST" && path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let resp: [String: Any] = [
                    "name": "memos/srv-pending",
                    "content": obj["content"] as? String ?? "",
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: resp))
            }
            if req.httpMethod == "POST" && path == "/api/memos/srv-pending/comments" {
                return (200, Data("{\"name\":\"memos/srv-pending-ctx\",\"content\":\"ok\"}".utf8))
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/srv-pending" {
                return (204, Data())
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/c1" {
                return (204, Data())
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/c2" {
                return (500, Data("patch failed".utf8))
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/c3" {
                return (204, Data())
            }
            return (404, Data())
        }

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-arch",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )

        coordinator.focusedCardID = "c1"
        coordinator.checkedCardIDs = ["c-pending"]
        await coordinator.archiveTargetCards()
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))
        #expect(!coordinator.isErrorBanner)
        #expect(coordinator.cards.map(\.id) == ["c1", "c2", "c3"])
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(coordinator.focusedCardID == "c1")

        let recordedAfterPending = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recordedAfterPending.contains { $0.method == "POST" && $0.url.path == "/api/memos" })
        #expect(recordedAfterPending.contains { $0.method == "POST" && $0.url.path == "/api/memos/srv-pending/comments" })
        #expect(recordedAfterPending.contains { $0.method == "PATCH" && $0.url.path == "/api/memos/srv-pending" })

        coordinator.checkedCardIDs = ["c1", "c2"]
        coordinator.focusedCardID = "c1"
        await coordinator.archiveCards(ids: ["c2", "c1", "c1", "nonexistent"])
        #expect(coordinator.bannerMessage == L10n.banner(.partialArchiveClipsFailure(succeeded: 1, failed: 1), in: .zhHans))
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.cards.map(\.id) == ["c2", "c3"])
        #expect(coordinator.checkedCardIDs == Set(["c2"]))
        #expect(coordinator.focusedCardID == "c2")
        let patch = try #require(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).first {
            $0.method == "PATCH" && $0.url.path == "/api/memos/c1"
        })
        let payload = try #require(JSONSerialization.jsonObject(with: Data(patch.body.utf8)) as? [String: String])
        let expected = "#rewind/synthesized #source/macos #color/blue #project/new-place\n\n> **Title:** Updated remotely\n> **Context:** Latest summary\n\nCard 1"
        #expect(payload["content"]?.utf8.elementsEqual(expected.utf8) == true)

        coordinator.checkedCardIDs.removeAll()
        coordinator.focusedCardID = "c3"
        let loaded = try #require(MemosWireFormat.parseSnippetRecord(
            id: "c3", rawContent: linked, createdAt: c3.createdAt, dataOrigin: .remote
        ))
        #expect(loaded.links == links)
        let note = SnippetNote(id: "n3", author: "Reader", content: "Loaded note", createdAt: now)
        coordinator.cachedCardDetails["c3"] = CardDetail(notes: [note], isCompleteFromServer: true)
        coordinator.libraryRecords = [loaded.withConversationContext(pendingCtx)]
        await coordinator.markCardSynthesized(c3)
        let archived = try #require(coordinator.libraryRecords?.first { $0.id == "c3" })
        #expect(archived.status == .synthesized)
        #expect(archived.title == "Latest")
        #expect(archived.conversationContext == pendingCtx)
        #expect(archived.links == links)
        #expect(archived.notes == [note])
        coordinator.libraryScope = .archived
        #expect(coordinator.libraryProjection.visibleItems.first { $0.id == "c3" }?.links == links)
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))
        #expect(coordinator.cards.map(\.id) == ["c2"])
        #expect(coordinator.focusedCardID == "c2")
        #expect(coordinator.hotCache.loadCards(now: now).map(\.id) == ["c2"])
    }

    @Test("AppCoordinator.requestDeleteCards covers confirmation vs bypass, offline refusal, error handling, and adjacent focus shift")
    @MainActor
    func coordinatorRequestDeleteConfirmationExecutionAndRefusal() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let p1Raw = "#rewind/pending #source/macos\n\nPending 1"
        let p2Raw = "#rewind/pending #source/macos\n\nPending 2"
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(clientClipId: "p1", memoContent: p1Raw, commentContent: nil, createdAt: now))
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(clientClipId: "p2", memoContent: p2Raw, commentContent: nil, createdAt: now.addingTimeInterval(-5)))

        let p1 = try #require(MemosWireFormat.parseMemo(id: "p1", rawContent: p1Raw, createdAt: now, now: now, isOfflinePending: true))
        let p2 = try #require(MemosWireFormat.parseMemo(id: "p2", rawContent: p2Raw, createdAt: now.addingTimeInterval(-5), now: now, isOfflinePending: true))
        let s1 = try #require(MemosWireFormat.parseMemo(id: "s1", rawContent: "#rewind/ready #source/macos\n\nSynced 1", createdAt: now.addingTimeInterval(-10), now: now))
        let s2 = try #require(MemosWireFormat.parseMemo(id: "s2", rawContent: "#rewind/ready #source/macos\n\nSynced 2", createdAt: now.addingTimeInterval(-20), now: now))
        let s3 = try #require(MemosWireFormat.parseMemo(id: "s3", rawContent: "#rewind/ready #source/macos\n\nSynced 3", createdAt: now.addingTimeInterval(-30), now: now))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([p1, p2, s1, s2, s3], now: now)

        let offlineCoord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        offlineCoord.focusedCardID = "s1"
        await offlineCoord.requestDeleteTargetCards()
        #expect(offlineCoord.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["s1"], allOfflinePending: false))
        #expect(offlineCoord.cards.count == 5)
        offlineCoord.cancelDeleteConfirmation()
        #expect(offlineCoord.pendingDeleteConfirmation == nil)

        await offlineCoord.requestDeleteCards(ids: ["s1"], bypassConfirmation: true)
        #expect(offlineCoord.bannerMessage == L10n.banner(.deleteCardBlockedOfflineOrUnconfigured, in: .zhHans))
        #expect(offlineCoord.isErrorBanner)
        #expect(offlineCoord.cards.contains { $0.id == "s1" })
        #expect(offlineCoord.hotCache.loadCards(now: now).contains { $0.id == "s1" })

        await offlineCoord.requestDeleteCards(ids: ["p1", "p1", "ghost"])
        #expect(offlineCoord.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["p1"], allOfflinePending: true))
        await offlineCoord.confirmPendingDelete()
        #expect(offlineCoord.pendingDeleteConfirmation == nil)
        #expect(offlineCoord.bannerMessage == L10n.banner(.deletedClips(count: 1), in: .zhHans))
        #expect(!offlineCoord.isErrorBanner)
        #expect(!offlineCoord.cards.contains { $0.id == "p1" })
        #expect(!offlineCoord.outbox.loadEntries().contains { $0.clientClipId == "p1" })

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            guard req.httpMethod == "DELETE" else { return (405, Data()) }
            switch req.url?.path {
            case "/api/memos/p2":
                return (-1, Data())
            case "/api/memos/s1":
                return (200, Data("{}".utf8))
            case "/api/memos/s2":
                return (500, Data("db busy".utf8))
            case "/api/memos/s3":
                return (404, Data())
            default:
                return (404, Data())
            }
        }

        let qaMissingTokenCoord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        await qaMissingTokenCoord.requestDeleteCards(ids: ["p2"], bypassConfirmation: true)
        #expect(qaMissingTokenCoord.isErrorBanner)
        #expect(qaMissingTokenCoord.bannerMessage == L10n.banner(.rewindError(.missingCredentials), in: .zhHans))
        #expect(qaMissingTokenCoord.outbox.loadEntries().contains { $0.clientClipId == "p2" })

        let onlineCoord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-del",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        onlineCoord.checkedCardIDs = ["p2", "s2"]
        onlineCoord.focusedCardID = "p2"
        await onlineCoord.requestDeleteTargetCards(bypassConfirmation: true)
        #expect(onlineCoord.bannerMessage == L10n.banner(.partialDeleteClipsFailure(succeeded: 1, failed: 1), in: .zhHans))
        #expect(onlineCoord.isErrorBanner)
        #expect(onlineCoord.cards.map(\.id) == ["s1", "s2", "s3"])
        #expect(onlineCoord.checkedCardIDs == Set(["s2"]))
        #expect(onlineCoord.focusedCardID == "s1")
        #expect(onlineCoord.outbox.loadEntries().isEmpty)

        onlineCoord.checkedCardIDs.removeAll()
        onlineCoord.focusedCardID = "s1"
        await onlineCoord.requestDeleteCards(ids: ["s1"], bypassConfirmation: true)
        #expect(onlineCoord.focusedCardID == "s2")

        onlineCoord.focusedCardID = "s3"
        await onlineCoord.requestDeleteCards(ids: ["s3"], bypassConfirmation: true)
        #expect(onlineCoord.focusedCardID == "s2")
        #expect(onlineCoord.cards.map(\.id) == ["s2"])
        #expect(onlineCoord.hotCache.loadCards(now: now).map(\.id) == ["s2"])
    }

    @Test("pendingDeleteConfirmation clears on filters and check changes, remaps across flush, and clears when card disappears on refresh")
    @MainActor
    func pendingDeleteConfirmationClearsRemapsAndInvalidatesOnRefresh() async throws {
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

        let now = Date()
        let p1Raw = "#rewind/pending #source/macos\n\nOffline pending clip"
        let p1 = try #require(MemosWireFormat.parseMemo(id: "p1", rawContent: p1Raw, createdAt: now, now: now, isOfflinePending: true))
        let s1 = try #require(MemosWireFormat.parseMemo(id: "s1", rawContent: "#rewind/ready #source/macos\n\nSynced ready clip", createdAt: now.addingTimeInterval(-10), now: now))
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(clientClipId: "p1", memoContent: p1Raw, commentContent: nil, createdAt: now)
        )
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([p1, s1], now: now)

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "test", appName: "Test"))
        )

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["p1"], allOfflinePending: true))
        coordinator.applyFilter(.searchHUD("Offline"))
        #expect(coordinator.pendingDeleteConfirmation == nil)
        coordinator.searchText = ""

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation != nil)
        coordinator.applyFilter(.status(.ready))
        #expect(coordinator.pendingDeleteConfirmation == nil)
        coordinator.applyFilter(.clearHUD)
        #expect(coordinator.statusFilter == .all && coordinator.searchText.isEmpty)

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation != nil)
        coordinator.toggleHUDSelection(for: "s1")
        #expect(coordinator.selection(for: "s1").checked)
        #expect(coordinator.focusedCardID == "s1")
        #expect(coordinator.pendingDeleteConfirmation == nil)

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation != nil)
        coordinator.focusAndCheckCard(id: "s1")
        #expect(coordinator.pendingDeleteConfirmation == nil)

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["p1"], allOfflinePending: true))

        let listReturnsCard = LockedBox(false)
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let dto: [String: Any] = [
                    "name": "memos/srv-p1",
                    "content": p1Raw,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let shouldReturnOnlyS1 = listReturnsCard.withValue { $0 }
                if shouldReturnOnlyS1 {
                    let payload: [String: Any] = [
                        "memos": [[
                            "name": "memos/s1",
                            "content": s1.rawContent,
                            "createTime": MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-10))
                        ]]
                    ]
                    return (200, try! JSONSerialization.data(withJSONObject: payload))
                }
                return (503, Data("temporary list failure".utf8))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-confirm",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        await coordinator.refresh()
        #expect(coordinator.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["srv-p1"], allOfflinePending: false))

        listReturnsCard.withValue { $0 = true }
        await coordinator.refresh()
        #expect(coordinator.pendingDeleteConfirmation == nil)
    }

    @Test("Cancelling a Task running requestDeleteCards on a pending outbox card preserves the outbox entry")
    @MainActor
    func cancellingRequestDeleteCardsOnPendingOutboxCardPreservesOutbox() async throws {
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

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Cancel delete outbox clip",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline")
            return
        }

        let deleteGate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "DELETE", req.url?.path == "/api/memos/\(localID)" {
                return await deleteGate.response()
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-cancel",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let deleteTask = Task {
            await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        }
        await deleteGate.waitForRequests(1)
        deleteTask.cancel()
        await deleteGate.release(0, status: -1)
        await deleteTask.value

        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [localID])
        #expect(coordinator.cards.map(\.id) == [localID])
        #expect(coordinator.hotCache.loadCards().map(\.id) == [localID])
        #expect(!coordinator.isMutatingCards)
    }

    enum LibraryWrite: CaseIterable { case capture, place, flush }

    @Test("A cold library response cannot roll back a newer write on warm HUD open", arguments: LibraryWrite.allCases)
    @MainActor
    func coldRefreshRacingLibraryWrite(_ write: LibraryWrite) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"),
                                     antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let gate = MemosResponseGate()
        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC(now)
        let original = MemoWireDTO(name: "memos/rw-a", content: "#rewind/ready #source/macos\n\nA", createTime: iso)
        let older = try JSONEncoder().encode(["memos": [original]])
        let saved = LockedBox<MemoWireDTO?>(nil)
        MockMemosURLProtocol.register(suiteID: suiteID) { request, body in
            guard let url = request.url, url.path == "/api/memos" else { return (404, Data()) }
            if request.httpMethod == "GET" {
                guard let latest = saved.withValue({ $0 }) else { return await gate.response() }
                return (200, try! JSONEncoder().encode(["memos": [latest, original]]))
            }
            guard request.httpMethod == "POST",
                  let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "memoId" })?.value,
                  let payload = try? JSONDecoder().decode([String: String].self, from: body),
                  let content = payload["content"] else { return (400, Data()) }
            let dto = MemoWireDTO(name: "memos/\(id)", content: content, createTime: iso)
            saved.withValue { $0 = dto }
            return (200, try! JSONEncoder().encode(dto))
        }
        let coordinator = try AppCoordinator(paths: paths, environment: [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "qa-race",
            StoragePaths.qaEnvironmentKey: "1"
        ], memosClient: MemosClient(session: session),
           capturer: StubCapturer(selection: CapturedSelection(text: "B", bundleIdentifier: "t", appName: "T")))
        let cache = LibraryCache(fileURL: paths.libraryCacheFileURL)
        #expect(cache.load() == nil)
        let refresh = Task { await coordinator.refresh(includeLibrary: true) }
        await gate.waitForRequests(1)
        let beforeWrite = coordinator.libraryRevision
        switch write {
        case .capture:
            _ = await coordinator.captureQuickClip("B")
        case .place:
            _ = try await coordinator.createPlace(title: "New place")
        case .flush:
            let content = "#rewind/ready #source/macos\n\nB"
            let card = try #require(MemosWireFormat.parseMemo(id: "rw-b", rawContent: content, createdAt: now, now: now))
            saved.withValue { $0 = MemoWireDTO(name: "memos/rw-b", content: content, createTime: iso) }
            coordinator.applyFlushedOutboxItems([(clientClipId: card.id, card: card)])
        }
        await gate.release(0, status: 200, data: older)
        await refresh.value
        let latest = try #require(saved.withValue { $0 })
        #expect(coordinator.libraryRevision > beforeWrite)
        #expect(coordinator.libraryRecords == nil)
        #expect(cache.load()?.isStale == true)
        if write == .place {
            #expect(coordinator.places.map(\.title) == ["New place"])
        } else {
            #expect(coordinator.cards.map { "memos/\($0.id)" } == [latest.name])
        }

        await coordinator.refresh(includeLibrary: true, forceRefresh: false)
        #expect(cache.load()?.isStale == false)
        if write == .place {
            #expect(coordinator.places.map(\.title) == ["New place"])
        } else {
            #expect(coordinator.cards.contains { "memos/\($0.id)" == latest.name })
            #expect(coordinator.libraryRecords?.contains { "memos/\($0.id)" == latest.name } == true)
        }
    }

    @Test("AppCoordinator.createPlace persists online #rewind/place, updates places and places_cache.json, and fails offline")
    @MainActor
    func coordinatorCreatePlaceOnlineAndOffline() async throws {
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

        let stored = LockedBox<[String: MemoWireDTO]>([:])
        let nowISO = MemosWireFormat.formatISO8601UTC(Date())
        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            let comps = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            if req.httpMethod == "POST", path == "/api/memos" {
                let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "pl-p-x"
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let dto = MemoWireDTO(name: "memos/\(memoID)", content: content, createTime: nowISO)
                stored.withValue { $0[memoID] = dto }
                return (200, try! JSONEncoder().encode(dto))
            }
            return (404, Data())
        }

        let onlineEnv = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-place-create",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(
            paths: paths,
            environment: onlineEnv,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "x", bundleIdentifier: "t", appName: "T"))
        )

        let created = try await coord.createPlace(
            kind: .project,
            title: "著作权论文",
            aliases: ["论文01", "copyright"],
            externalRef: "~/Writing/copyright-paper"
        )
        #expect(created.ref.kind == .project)
        #expect(created.ref.slug.rawValue == "zhu-zuo-quan-lun-wen")
        #expect(created.title == "著作权论文")
        #expect(created.aliases == ["论文01", "copyright"])
        #expect(created.externalRef == "~/Writing/copyright-paper")
        #expect(coord.places.contains(created))
        #expect(PlacesCache(fileURL: paths.placesCacheFileURL).load().contains(created))
        #expect(stored.withValue { $0[created.ref.memoID] != nil })

        // Offline/unconfigured coordinator fails cleanly without mutating places.
        let offlineCoord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "x", bundleIdentifier: "t", appName: "T"))
        )
        await #expect(throws: RewindError.missingCredentials) {
            _ = try await offlineCoord.createPlace(title: "Offline Project")
        }
    }

    @Test("hydrateLibraryCacheIfNeeded loads local library_cache.json instantly and non-empty searchText queries >72h and archived clips")
    @MainActor
    func hydrateLibraryCacheAndFullHistorySearch() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let baseURL = try #require(URL(string: "https://cache-search.mock.local"))
        let token = "tok-cache-search"
        let now = Date()
        let oldDate = now.addingTimeInterval(-10 * 24 * 3600)

        let projectRef = try #require(PlaceRef(tag: "project/paper-02"))
        let place = PlaceRecord(ref: projectRef, title: "身体预设", aliases: ["embodiment", "论文02"])
        let hotCard = try #require(MemosWireFormat.parseMemo(
            id: "rw-hot-recent",
            rawContent: "#rewind/ready #source/chatgpt\n\n> **Title:** Recent Swift Actor\n\nRecent body",
            createdAt: now
        ))
        let oldRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: "rw-old-10d",
            rawContent: "#rewind/ready #source/chatgpt #project/paper-02\n\n> **Title:** Ancient Phenomenology\n> **Session:** Old Paper Session\n\nMerleau-Ponty perception note",
            createdAt: oldDate,
            dataOrigin: .remote
        ))
        let archivedRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: "rw-archived-old",
            rawContent: "#rewind/synthesized #source/antigravity #project/paper-02\n\n> **Title:** Archived Synthesis\n\nUniqueArchivedKeyword verbatim",
            createdAt: oldDate.addingTimeInterval(-3600),
            dataOrigin: .remote
        ))

        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([hotCard])
        try LibraryCache(fileURL: paths.libraryCacheFileURL).save(
            snippets: [oldRecord, archivedRecord],
            places: [place],
            baseURL: baseURL,
            token: token,
            syncedAt: now
        )

        let env = [
            StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: token,
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(
            paths: paths,
            environment: env,
            capturer: StubCapturer(selection: CapturedSelection(text: "x", bundleIdentifier: "t", appName: "T"))
        )
        #expect(coord.libraryRecords == nil)
        coord.hydrateLibraryCacheIfNeeded()
        #expect(coord.libraryRecords?.count == 2)
        #expect(coord.places == [place])

        // Default .hot without search only shows 72h hot cards.
        #expect(coord.hudSection == .hot)
        #expect(coord.filteredCards.map(\.id) == ["rw-hot-recent"])

        // .allHistory shows hot + >72h + archived.
        coord.hudSection = .allHistory
        #expect(Set(coord.filteredCards.map(\.id)) == Set(["rw-hot-recent", "rw-old-10d", "rw-archived-old"]))

        // Back in .hot, non-empty searchText searches across ALL library records including >72h, archived, and place aliases.
        coord.hudSection = .hot
        coord.searchText = "Merleau-Ponty"
        #expect(coord.filteredCards.map(\.id) == ["rw-old-10d"])

        coord.searchText = "UniqueArchivedKeyword"
        #expect(coord.filteredCards.map(\.id) == ["rw-archived-old"])

        coord.searchText = "embodiment"
        #expect(Set(coord.filteredCards.map(\.id)) == Set(["rw-old-10d", "rw-archived-old"]))
    }
}
