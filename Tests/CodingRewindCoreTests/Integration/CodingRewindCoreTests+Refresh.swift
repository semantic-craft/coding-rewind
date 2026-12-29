// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("A refresh preserves a clip captured while its remote list is in flight", arguments: [false, true], [false, true])
    @MainActor
    func refreshPreservesConcurrentCapture(captureSucceeds: Bool, refreshFails: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        let createdAt = MemosWireFormat.formatISO8601UTC(Date())
        MockMemosURLProtocol.register(suiteID: suiteID) { request, body in
            if request.httpMethod == "GET" { return await gate.response() }
            guard captureSucceeds,
                  let content = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["content"] as? String,
                  let url = request.url,
                  let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "memoId" })?.value else {
                return (-1, Data())
            }
            let memo = ["name": "memos/\(id)", "content": content, "createTime": createdAt]
            return (201, (try? JSONSerialization.data(withJSONObject: memo)) ?? Data())
        }
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "fixture-token",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "Captured after refresh began", bundleIdentifier: "fixture", appName: "Fixture"))
        )

        let refresh = Task { await coordinator.refresh() }
        await gate.waitForRequests(1)
        await coordinator.captureSelection()
        let capturedCard = try #require(coordinator.cards.first)
        #expect(capturedCard.isOfflinePending == !captureSucceeds)
        #expect(coordinator.hotCache.loadCards().contains { $0.id == capturedCard.id })

        let captureBanner = coordinator.bannerMessage
        await gate.release(0, status: refreshFails ? 500 : 200, data: Data("{\"memos\":[]}".utf8))
        await refresh.value
        #expect(coordinator.bannerMessage == captureBanner)

        #expect(coordinator.outbox.loadEntries().contains { $0.clientClipId == capturedCard.id } == !captureSucceeds)
        #expect(coordinator.cards.contains { $0.id == capturedCard.id })
        #expect(coordinator.hotCache.loadCards().contains { $0.id == capturedCard.id })
    }

    @Test
    func hotClipsIncludeLaterPages() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let time = MemosWireFormat.formatISO8601UTC(Date())
        let firstPage = try JSONSerialization.data(withJSONObject: [
            "memos": (0..<100).map { ["name": "memos/plain-\($0)", "content": "ordinary memo", "createTime": time] },
            "nextPageToken": "page-two"
        ])
        let secondPage = try JSONSerialization.data(withJSONObject: [
            "memos": [["name": "memos/rewind-on-second-page", "content": "#rewind/ready #source/macos\n\nRecent highlight", "createTime": time]]
        ])
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            let token = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == "pageToken" }?.value
            return (200, token == "page-two" ? secondPage : firstPage)
        }
        let cards = try await MemosClient(session: makeMockSession()).listHotClips(baseURL: URL(string: "https://\(suiteID).mock.memos.local")!, token: "fixture-token")
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(cards.map(\.id) == ["rewind-on-second-page"])
        #expect(cards.first?.verbatimText == "Recent highlight")
        #expect(requests.count == 2)
    }

    @Test("An unconfigured refresh retains the current cards when the cache has changed")
    @MainActor
    func unconfiguredRefreshPreservesCurrentCards() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let card = try #require(MemosWireFormat.parseMemo(id: "current", rawContent: "#rewind/ready #source/macos\n\nCurrent card", createdAt: Date()))
        let cache = HotCache(fileURL: paths.hotCacheFileURL)
        try cache.saveCards([card])
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        try cache.saveCards([])
        await coordinator.refresh()
        #expect(coordinator.cards.map(\.id) == [card.id])
    }

    @Test("Only the latest started refresh publishes cards, cache and errors", arguments: [false, true], [false, true])
    @MainActor
    func latestRefreshOwnsPublication(olderFails: Bool, latestFails: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in await gate.response() }
        let now = Date()
        let initial = try #require(MemosWireFormat.parseMemo(id: "initial", rawContent: "#rewind/ready #source/macos\n\nInitial card", createdAt: now))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([initial])
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        try coordinator.hotCache.saveCards([])
        func response(_ id: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["memos": [["name": "memos/\(id)", "content": "#rewind/ready #source/macos\n\n\(id)", "createTime": MemosWireFormat.formatISO8601UTC(now)]]])
        }
        let older = Task { await coordinator.refresh() }
        await gate.waitForRequests(1)
        let latest = Task { await coordinator.refresh() }
        await gate.waitForRequests(2)
        await gate.release(1, status: latestFails ? 500 : 200, data: try response("latest"))
        await latest.value
        let latestCards = coordinator.cards
        let latestCache = coordinator.hotCache.loadCards()
        let latestBanner = coordinator.bannerMessage
        #expect(latestCards.map(\.id) == [latestFails ? "initial" : "latest"])
        #expect(coordinator.isErrorBanner == latestFails)
        await gate.release(0, status: olderFails ? 500 : 200, data: try response("older"))
        await older.value
        #expect(coordinator.cards == latestCards)
        #expect(coordinator.hotCache.loadCards() == latestCache)
        #expect(coordinator.bannerMessage == latestBanner)
        #expect(coordinator.isErrorBanner == latestFails)
    }

    @Test("A refresh started during capture cannot remove its provisional card")
    @MainActor
    func refreshStartedDuringCapturePreservesCard() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            if request.httpMethod == "POST" { return await gate.response() }
            return (200, Data("{\"memos\":[]}".utf8))
        }
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "Capture in progress", bundleIdentifier: "fixture", appName: "Fixture")))
        let capture = Task { await coordinator.captureSelection() }
        await gate.waitForRequests(1)
        let captured = try #require(coordinator.cards.first)
        await coordinator.refresh()
        #expect(coordinator.cards == [captured])
        await gate.release(0, status: 500)
        _ = await capture.value
        #expect(coordinator.cards == [captured])
        #expect(coordinator.hotCache.loadCards().map(\.id) == [captured.id])
        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [captured.id])
    }

    @Test("Refresh commits the current outbox into both cards and cache")
    @MainActor
    func refreshReadsCurrentOutboxAtCommit() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in await gate.response() }
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        let refresh = Task { await coordinator.refresh() }
        await gate.waitForRequests(1)
        try coordinator.outbox.enqueue(OutboxEntry(clientClipId: "new-outbox", memoContent: "#rewind/pending #source/macos\n\nQueued during refresh", commentContent: nil))
        await gate.release(0, status: 200, data: Data("{\"memos\":[]}".utf8))
        await refresh.value
        #expect(coordinator.cards.map(\.id) == ["new-outbox"])
        #expect(coordinator.hotCache.loadCards() == coordinator.cards)
    }

    @Test("Failure on a later memo page rejects the whole remote list")
    func hotClipsRejectIncompletePagination() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let firstPage = try JSONSerialization.data(withJSONObject: ["memos": [["name": "memos/first", "content": "#rewind/ready #source/macos\n\nFirst page", "createTime": MemosWireFormat.formatISO8601UTC(Date())]], "nextPageToken": "page + /?two"])
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            let token = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == "pageToken" }?.value
            return token == nil ? (200, firstPage) : (503, Data())
        }
        await #expect(throws: RewindError.self) {
            try await MemosClient(session: makeMockSession()).listHotClips(baseURL: URL(string: "https://\(suiteID).mock.memos.local")!, token: "fixture-token")
        }
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.count == 2)
        #expect(URLComponents(url: requests.last!.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageToken" }?.value == "page + /?two")
    }

    @Test("AppCoordinator.refresh clears isOfflinePending on flushed outbox cards even when listHotClips throws")
    @MainActor
    func refreshClearsOfflinePendingWhenListHotClipsFails() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let selection = CapturedSelection(
            text: "Flushed before list failure",
            bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity",
            windowTitle: "Flush · Reconciliation"
        )
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: selection)
        )
        let outcome = await coordinator.captureSelection()
        guard case .queuedOffline(let queuedID) = outcome else {
            Issue.record("Expected .queuedOffline, got \(outcome)")
            return
        }
        #expect(coordinator.cards.first?.isOfflinePending == true)
        #expect(coordinator.checkedCardIDs == Set([queuedID]))
        #expect(coordinator.focusedCardID == queuedID)

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            if req.httpMethod == "POST" && req.url?.path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let resp: [String: Any] = [
                    "name": "memos/srv-reconciled-1",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(Date())
                ]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            return (503, Data("{\"error\":\"list unavailable\"}".utf8))
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        await coordinator.refresh()

        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.cards.map(\.id) == ["srv-reconciled-1"])
        #expect(coordinator.cards.first?.isOfflinePending == false)
        #expect(coordinator.checkedCardIDs == Set(["srv-reconciled-1"]))
        #expect(coordinator.focusedCardID == "srv-reconciled-1")
        #expect(coordinator.isErrorBanner)

        let persisted = coordinator.hotCache.loadCards()
        #expect(persisted.map(\.id) == ["srv-reconciled-1"])
        #expect(persisted.first?.isOfflinePending == false)
    }

    @Test("Outbox flush reconciles checked card IDs during captureSelection and concurrent refresh")
    @MainActor
    func outboxFlushReconcilesCheckedCardsAcrossCaptureAndConcurrentRefresh() async throws {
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

        var nextSelection = CapturedSelection(text: "First offline clip", bundleIdentifier: "test.capture", appName: "Fixture")
        let coord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: ClosureSelectionCapturer { nextSelection }
        )

        guard case .queuedOffline(let offlineID1) = await coord.captureSelection() else {
            Issue.record("Expected offline capture")
            return
        }
        #expect(coord.checkedCardIDs == Set([offlineID1]))

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let serverName = memoID == offlineID1 ? "memos/srv-flushed-during-capture" : "memos/srv-new-capture"
                let resp: [String: Any] = [
                    "name": serverName,
                    "content": obj["content"] as? String ?? "",
                    "createTime": MemosWireFormat.formatISO8601UTC(Date())
                ]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            return (404, Data())
        }
        coord.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        nextSelection = CapturedSelection(text: "Second online clip", bundleIdentifier: "test.capture", appName: "Fixture")
        let secondOutcome = await coord.captureSelection()
        #expect(secondOutcome == .saved(cardID: "srv-new-capture", sourceTitle: "Fixture"))
        #expect(coord.checkedCardIDs == Set(["srv-flushed-during-capture", "srv-new-capture"]))
        #expect(Set(coord.cards.map(\.id)) == Set(["srv-flushed-during-capture", "srv-new-capture"]))

        let concurrentDir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: concurrentDir) }
        let concurrentSuite = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: concurrentSuite) }

        let concurrentPaths = try StoragePaths(
            dataDirectoryURL: concurrentDir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: concurrentDir.appendingPathComponent("Config")
        )
        let gatedCapturer = GatedCapturer()
        let concurrentCoord = try AppCoordinator(
            paths: concurrentPaths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "Offline c1", bundleIdentifier: "test.capture", appName: "Fixture"))
        )
        guard case .queuedOffline(let c1) = await concurrentCoord.captureSelection() else {
            Issue.record("Expected offline c1")
            return
        }
        #expect(concurrentCoord.checkedCardIDs == Set([c1]))

        let flushGate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: concurrentSuite) { req, bodyData in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                if memoID == c1 {
                    let (status, _) = await flushGate.response()
                    let resp: [String: Any] = [
                        "name": "memos/s1",
                        "content": obj["content"] as? String ?? "",
                        "createTime": MemosWireFormat.formatISO8601UTC(Date())
                    ]
                    return (status, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
                }
                let resp: [String: Any] = [
                    "name": "memos/s2",
                    "content": obj["content"] as? String ?? "",
                    "createTime": MemosWireFormat.formatISO8601UTC(Date())
                ]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            if req.httpMethod == "GET", req.url?.path == "/api/memos" {
                let resp: [String: Any] = ["memos": []]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            return (404, Data())
        }
        concurrentCoord.capturer = gatedCapturer
        concurrentCoord.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(concurrentSuite).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refreshTask = Task { await concurrentCoord.refresh() }
        await flushGate.waitForRequests(1)

        let captureTask = Task { await concurrentCoord.captureSelection() }
        await gatedCapturer.waitUntilStarted()

        await flushGate.release(0, status: 200)
        await refreshTask.value

        #expect(concurrentCoord.checkedCardIDs.contains("s1"))
        #expect(!concurrentCoord.checkedCardIDs.contains(c1))

        await gatedCapturer.finish()
        let captureResult = await captureTask.value
        #expect(captureResult == .saved(cardID: "s2", sourceTitle: "Fixture"))
        #expect(concurrentCoord.checkedCardIDs == Set(["s1", "s2"]))
        #expect(Set(concurrentCoord.cards.map(\.id)) == Set(["s1", "s2"]))
        #expect(Set(concurrentCoord.hotCache.loadCards().map(\.id)) == Set(["s1", "s2"]))
    }

    @Test("Overlapping refresh calls both publish listHotClips without stalling on flushed outbox revision")
    @MainActor
    func overlappingRefreshesPublishListHotClipsWithoutStalling() async throws {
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
                text: "Overlap flush body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline")
            return
        }

        let flushGate = MemosResponseGate()
        let now = Date()
        let rawContent = coordinator.outbox.loadEntries()[0].memoContent

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let (status, _) = await flushGate.response()
                let resp: [String: Any] = [
                    "name": "memos/srv-overlap-1",
                    "content": rawContent,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: resp))
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let listPayload: [String: Any] = [
                    "memos": [
                        [
                            "name": "memos/srv-overlap-1",
                            "content": rawContent,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ],
                        [
                            "name": "memos/srv-remote-fresh",
                            "content": "#rewind/ready #source/web\n\nFresh remote clip",
                            "createTime": MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(5))
                        ]
                    ]
                ]
                return (200, try! JSONSerialization.data(withJSONObject: listPayload))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-overlap",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refresh1 = Task { await coordinator.refresh() }
        await flushGate.waitForRequests(1)

        let refresh2 = Task { await coordinator.refresh() }
        await flushGate.waitForRequests(2)

        await flushGate.release(0, status: 200)
        await flushGate.release(1, status: 200)
        await refresh1.value
        await refresh2.value

        #expect(!coordinator.cards.contains { $0.id == localID })
        #expect(Set(coordinator.cards.map(\.id)) == Set(["srv-overlap-1", "srv-remote-fresh"]))
        #expect(Set(coordinator.hotCache.loadCards(now: now).map(\.id)) == Set(["srv-overlap-1", "srv-remote-fresh"]))
    }

    @Test("reconcileFlushedOutboxItems loops until stale deletions settle including mid-reconciliation deletes")
    @MainActor
    func reconcileFlushedOutboxItemsCatchesCardDeletedMidReconciliation() async throws {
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
        let raw1 = "#rewind/pending #source/macos\n\nBatch flush 1"
        let raw2 = "#rewind/pending #source/macos\n\nBatch flush 2"
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(clientClipId: "c-mid-1", memoContent: raw1, commentContent: nil, createdAt: now)
        )
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(clientClipId: "c-mid-2", memoContent: raw2, commentContent: nil, createdAt: now.addingTimeInterval(-5))
        )

        let postGate = MemosResponseGate()
        let deleteGate = MemosResponseGate()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                if memoID == "c-mid-1" {
                    let (status, _) = await postGate.response()
                    let dto: [String: Any] = [
                        "name": "memos/srv-mid-1",
                        "content": raw1,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]
                    return (status, try! JSONSerialization.data(withJSONObject: dto))
                }
                let dto: [String: Any] = [
                    "name": "memos/srv-mid-2",
                    "content": raw2,
                    "createTime": MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-5))
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-mid-1" {
                let (status, _) = await deleteGate.response()
                return (status, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-mid-2" {
                return (200, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return (404, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                return (200, Data("{\"memos\":[]}".utf8))
            }
            return (404, Data())
        }

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-mid-loop",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "test", appName: "Test"))
        )

        let refreshTask = Task { await coordinator.refresh() }
        await postGate.waitForRequests(1)

        await coordinator.requestDeleteCards(ids: ["c-mid-1"], bypassConfirmation: true)
        await postGate.release(0, status: 200)

        await deleteGate.waitForRequests(1)
        await coordinator.requestDeleteCards(ids: ["c-mid-2"], bypassConfirmation: true)
        await deleteGate.release(0, status: 200)

        await refreshTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/api/memos/srv-mid-1" })
        #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/api/memos/srv-mid-2" })
    }
}
