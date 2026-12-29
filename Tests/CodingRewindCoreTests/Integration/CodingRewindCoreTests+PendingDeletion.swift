// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing
import TestSynchronization

extension CodingRewindCoreTests {
    @Test("Local delete during concurrent refresh outbox flush prevents resurrection and deletes server copy")
    @MainActor
    func concurrentRefreshFlushVsDeletePreventsResurrection() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "Race body", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected queuedOffline")
            return
        }

        let postGate = MemosResponseGate()
        let now = Date()
        let rawContent = coordinator.outbox.loadEntries()[0].memoContent
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                if memoID == localID {
                    let (status, _) = await postGate.response()
                    let dto: [String: Any] = [
                        "name": "memos/srv-race-1",
                        "content": rawContent,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]
                    return (status, try! JSONSerialization.data(withJSONObject: dto))
                }
                let dto: [String: Any] = [
                    "name": "memos/srv-race-1",
                    "content": rawContent,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE" && path == "/api/memos/\(localID)" {
                return (404, Data())
            }
            if req.httpMethod == "DELETE" && path == "/api/memos/srv-race-1" {
                return (200, Data("{}".utf8))
            }
            if req.httpMethod == "GET" && path == "/api/memos" {
                let listPayload: [String: Any] = [
                    "memos": [[
                        "name": "memos/srv-race-1",
                        "content": rawContent,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]]
                ]
                return (200, try! JSONSerialization.data(withJSONObject: listPayload))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-race",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refreshTask = Task { await coordinator.refresh() }
        await postGate.waitForRequests(1)

        await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)

        await postGate.release(0, status: 200)
        await refreshTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.checkedCardIDs.isEmpty)

        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/api/memos/srv-race-1" })

        let nextOutcome = await coordinator.captureSelection()
        if case .saved(let newID, _) = nextOutcome {
            #expect(newID == "srv-race-1")
            #expect(coordinator.cards.map(\.id) == ["srv-race-1"])
        } else {
            Issue.record("Expected .saved on fresh capture after deletion, got \(nextOutcome)")
        }
    }

    @Test("Offline refresh and repository reads hide pending deletes recorded after startup")
    @MainActor
    func offlinePendingDeleteVisibility() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let now = Date()
        let card = try #require(MemosWireFormat.parseMemo(
            id: "rw-offline", rawContent: "#rewind/ready #source/macos\n\nPending delete", createdAt: now, now: now
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card], now: now)
        let coordinator = try AppCoordinator(
            paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        #expect(coordinator.cards.map(\.id) == [card.id])
        try PendingRemoteDeleteStore(paths: paths).record(card.id)
        let repository = coordinator.placeRepository()
        let snapshot = try await repository.fetchLibrarySnapshot()
        #expect(snapshot.snippets.isEmpty)
        #expect(snapshot.hotCards.isEmpty)
        await #expect(throws: RewindError.snippetNotFound(card.id)) {
            _ = try await repository.getSnippet(id: card.id)
        }
        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
    }

    @Test("A late create and an older DELETE response cannot clear another instance’s pending delete")
    func pendingDeleteSurvivesConcurrentRecord() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let store = PendingRemoteDeleteStore(paths: paths)
        let other = PendingRemoteDeleteStore(paths: paths)
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let client = MemosClient(session: makeMockSession())
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            guard request.httpMethod == "DELETE" else { return (405, Data()) }
            // Another instance queues the same ID while the response is in flight.
            do { try other.record("rw-late") }
            catch { Issue.record(error) }
            return (200, Data("{}".utf8))
        }
        try await store.compensate(id: "rw-late", using: client, baseURL: baseURL, token: "test")
        #expect(try store.load() == ["rw-late"])
        try await store.drain(store.load(), using: client, baseURL: baseURL, token: "test")
        #expect(try store.load() == ["rw-late"])
    }

    @Test("Deleting provisional card while captureSelection awaits createClip deletes remote copy, avoids resurrection, and retries 500 failures across instances", arguments: [true, false])
    @MainActor
    func provisionalCardDeletedWhileCreateClipAwaitsPreventsResurrectionAndRetriesPendingDelete(restart: Bool) async throws {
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

        let createGate = MemosResponseGate()
        let serverMemos = LockedBox<[String: String]>([:])
        let now = Date()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await createGate.response()
                serverMemos.withValue { $0["srv-prov-del"] = content }
                let dto: [String: Any] = [
                    "name": "memos/srv-prov-del",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                let id = String(path.dropFirst("/api/memos/".count))
                let existed = serverMemos.withValue { $0.removeValue(forKey: id) != nil }
                return (existed ? 200 : 404, Data("{}".utf8))
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let memos: [[String: Any]] = serverMemos.withValue { current in
                    current.map { id, content in
                        [
                            "name": "memos/\(id)",
                            "content": content,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ]
                    }
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["memos": memos]))
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-prov-del",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Provisional delete race body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await createGate.waitForRequests(1)
        #expect(coordinator.cards.count == 1)
        let provisionalID = coordinator.cards[0].id

        await coordinator.requestDeleteCards(ids: [provisionalID], bypassConfirmation: true)
        #expect(coordinator.cards.isEmpty)

        await createGate.release(0, status: 200)
        #expect(await captureTask.value == .failed(.emptySelection))
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(coordinator.focusedCardID == nil)
        #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).contains {
            $0.method == "DELETE" && $0.url.path == "/api/memos/srv-prov-del"
        })

        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

        let dirRetry = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dirRetry) }
        let suiteRetry = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteRetry) }

        let pathsRetry = try StoragePaths(
            dataDirectoryURL: dirRetry.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dirRetry.appendingPathComponent("Config")
        )
        let gateRetry = MemosResponseGate()
        let retryState = LockedBox<(memos: [String: String], deleteAttempts: Int)>(([:], 0))

        MockMemosURLProtocol.register(suiteID: suiteRetry) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await gateRetry.response()
                retryState.withValue { $0.memos["srv-prov-500"] = content }
                let dto: [String: Any] = [
                    "name": "memos/srv-prov-500",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-prov-500" {
                let attempt = retryState.withValue { state -> Int in
                    state.deleteAttempts += 1
                    if state.deleteAttempts > 1 {
                        state.memos.removeValue(forKey: "srv-prov-500")
                    }
                    return state.deleteAttempts
                }
                if attempt == 1 {
                    return (500, Data("server busy".utf8))
                }
                return (200, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return (404, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let memos: [[String: Any]] = retryState.withValue { state in
                    state.memos.map { id, content in
                        [
                            "name": "memos/\(id)",
                            "content": content,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ]
                    }
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["memos": memos]))
            }
            return (404, Data())
        }

        let envRetry = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteRetry).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-prov-500",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let retryCoord1 = try AppCoordinator(
            paths: pathsRetry,
            environment: envRetry,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Provisional delete 500 retry",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        func makeReader() throws -> AppCoordinator {
            try AppCoordinator(
                paths: pathsRetry,
                environment: envRetry,
                memosClient: client,
                capturer: StubCapturer(selection: CapturedSelection(text: "Unused", bundleIdentifier: "test.capture", appName: "Fixture"))
            )
        }
        let existingReader = restart ? nil : try makeReader()
        let taskRetry = Task { await retryCoord1.captureSelection() }
        await gateRetry.waitForRequests(1)
        let provID2 = retryCoord1.cards[0].id
        await retryCoord1.requestDeleteCards(ids: [provID2], bypassConfirmation: true)
        await gateRetry.release(0, status: 200)
        #expect(await taskRetry.value == .failed(.emptySelection))

        let pendingDeletesURL = pathsRetry.dataDirectoryURL.appendingPathComponent("pending-remote-deletes.json")
        #expect(FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        let persistedPending = try JSONDecoder().decode([String].self, from: Data(contentsOf: pendingDeletesURL))
        #expect(persistedPending == ["srv-prov-500"])
        #expect(retryCoord1.cards.isEmpty)
        #expect(retryCoord1.hotCache.loadCards(now: now).isEmpty)
        #expect(retryCoord1.outbox.loadEntries().isEmpty)

        let reader = retryCoord1.placeRepository()
        let pendingSnapshot = try await reader.fetchLibrarySnapshot()
        #expect(pendingSnapshot.snippets.isEmpty)
        #expect(pendingSnapshot.hotCards.isEmpty)
        #expect(try PendingRemoteDeleteStore(paths: pathsRetry).load() == ["srv-prov-500"])

        let countBeforeRestart = MockMemosURLProtocol.recordedRequests(suiteID: suiteRetry).count
        let freshCoord = try existingReader ?? makeReader()
        #expect(freshCoord.cards.isEmpty)
        await freshCoord.refresh()

        let restartRequests = Array(MockMemosURLProtocol.recordedRequests(suiteID: suiteRetry).dropFirst(countBeforeRestart))
        try #require(restartRequests.count == 2)
        #expect(restartRequests[0].method == "DELETE")
        #expect(restartRequests[0].url.path == "/api/memos/srv-prov-500")
        #expect(restartRequests[1].method == "GET")
        #expect(restartRequests[1].url.path == "/api/memos")
        #expect(freshCoord.cards.isEmpty)
        #expect(freshCoord.hotCache.loadCards(now: now).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
    }

    @Test("B1: Fast provisional delete racing failing capture clears late outbox/hotCache/notes on success and preserves outbox on failure", arguments: [true, false])
    @MainActor
    func provisionalDeleteRacingFailingCaptureHandlesSuccessAndFailure(deleteSucceeds: Bool) async throws {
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

        let createGate = MemosResponseGate()
        let deleteGate = MemosResponseGate()
        let now = Date()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                return await createGate.response()
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return await deleteGate.response()
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-b1-fail",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "B1 failing provisional capture body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await createGate.waitForRequests(1)
        #expect(coordinator.cards.count == 1)
        let provisionalID = coordinator.cards[0].id
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).map(\.id) == [provisionalID])

        let notesStore = LocalNotesStore(fileURL: paths.localNotesFileURL)
        try notesStore.appendNote(SnippetNote(id: "note-b1", author: "user", content: "local note", createdAt: now), for: provisionalID)

        var heldNotesLockFD: Int32 = -1
        func releaseNotesLock() {
            if heldNotesLockFD >= 0 {
                _ = flock(heldNotesLockFD, LOCK_UN)
                close(heldNotesLockFD)
                heldNotesLockFD = -1
            }
        }
        defer { releaseNotesLock() }

        if deleteSucceeds {
            let lockPath = paths.localNotesFileURL.appendingPathExtension("lock").path
            heldNotesLockFD = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            #expect(heldNotesLockFD >= 0)
            #expect(flock(heldNotesLockFD, LOCK_EX) == 0)
        }

        let deleteTask = Task {
            await coordinator.requestDeleteCards(ids: [provisionalID], bypassConfirmation: true)
        }
        // Fast provisional delete must reach DELETE immediately without waiting for createGate.
        await deleteGate.waitForRequests(1)

        if deleteSucceeds {
            // Release DELETE so finalizePendingDeletion runs outbox.removeEntry + hotCache.removeCard,
            // then deterministically pauses on local-notes.json.lock BEFORE returning to @MainActor.
            await deleteGate.release(0, status: 404)
            let removed = try await waitForFiles(in: [paths.hotCacheFileURL.deletingLastPathComponent()], timeout: 5) {
                coordinator.hotCache.loadCards(now: now).isEmpty
            }
            #expect(removed)
            #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

            // Now fail capture POST so captureSelection's catch re-enqueues into outbox AFTER outbox.removeEntry ran.
            await createGate.release(0, status: -1)
            #expect(await captureTask.value == .queuedOffline(cardID: provisionalID))
            #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [provisionalID])

            // Unblock deleteSnippet so requestDeleteCards completes on @MainActor.
            releaseNotesLock()
            await deleteTask.value

            #expect(coordinator.outbox.loadEntries().isEmpty)
            #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
            #expect(notesStore.loadNotes(for: provisionalID).isEmpty)
            #expect(coordinator.cards.isEmpty)
            #expect(coordinator.deletedClipIDs.contains(provisionalID))

            let restarted = try AppCoordinator(
                paths: paths,
                environment: env,
                memosClient: client,
                capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "test", appName: "Fixture"))
            )
            #expect(restarted.cards.isEmpty)
            #expect(restarted.outbox.loadEntries().isEmpty)
        } else {
            // Fail capture POST while deleteSnippet is in flight, then fail deleteSnippet with HTTP 500.
            await createGate.release(0, status: -1)
            #expect(await captureTask.value == .queuedOffline(cardID: provisionalID))
            #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [provisionalID])

            await deleteGate.release(0, status: 500, data: Data("db error".utf8))
            await deleteTask.value

            #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [provisionalID])
            #expect(coordinator.cards.map(\.id) == [provisionalID])
            #expect(!coordinator.deletedClipIDs.contains(provisionalID))
        }
    }

    @Test("B1: Fast provisional delete racing succeeding capture with canonical server ID cleans up local and remote state without resurrection")
    @MainActor
    func provisionalDeleteRacingSucceedingCaptureCleansUpRemoteAndLocalWithoutResurrection() async throws {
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

        let createGate = MemosResponseGate()
        let deleteGate = MemosResponseGate()
        let serverMemos = LockedBox<[String: String]>([:])
        let now = Date()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await createGate.response()
                if (200..<300).contains(status) {
                    serverMemos.withValue { $0["srv-b1-ok"] = content }
                }
                let dto: [String: Any] = [
                    "name": "memos/srv-b1-ok",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-b1-ok" {
                let existed = serverMemos.withValue { $0.removeValue(forKey: "srv-b1-ok") != nil }
                return (existed ? 200 : 404, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return await deleteGate.response()
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let memos: [[String: Any]] = serverMemos.withValue { current in
                    current.map { id, content in
                        [
                            "name": "memos/\(id)",
                            "content": content,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ]
                    }
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["memos": memos]))
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-b1-ok",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "B1 succeeding capture body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await createGate.waitForRequests(1)
        let provisionalID = try #require(coordinator.cards.first?.id)

        let deleteTask = Task {
            await coordinator.requestDeleteCards(ids: [provisionalID], bypassConfirmation: true)
        }
        await deleteGate.waitForRequests(1)

        // Capture succeeds and remaps provisionalID -> srv-b1-ok WHILE deleteSnippet is still suspended!
        await createGate.release(0, status: 200)
        #expect(await captureTask.value == .saved(cardID: "srv-b1-ok", sourceTitle: "Fixture"))
        #expect(coordinator.cards.map(\.id) == ["srv-b1-ok"])

        // Initial DELETE for provisionalID returns 404; requestDeleteCards must still clean up srv-b1-ok locally and remotely.
        await deleteGate.release(0, status: 404)
        await deleteTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.deletedClipIDs.contains(provisionalID))
        #expect(coordinator.deletedClipIDs.contains("srv-b1-ok"))
        #expect(serverMemos.withValue { $0.isEmpty })
        #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).contains {
            $0.method == "DELETE" && $0.url.path == "/api/memos/srv-b1-ok"
        })

        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
    }

    @Test("B2: Memo 200 followed by context-comment network failure records remoteMemoID, blocks offline delete, and deletes canonical remote ID online")
    @MainActor
    func memoCreatedThenContextCommentFailsBlocksOfflineDeleteAndTargetsCanonicalRemoteID() async throws {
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

        // 1) Verify backwards-compatible Codable decoding of legacy JSONL outbox entries without remoteMemoID.
        let legacyJSON = ##"{"clientClipId":"rw-legacy-b2","memoContent":"#rewind/pending #source/macos\n\nLegacy body","createdAt":"2026-11-11T00:00:00Z"}"##
        try AtomicFile.writeUTF8(legacyJSON + "\n", to: paths.outboxFileURL, permissions: 0o600)
        let legacyEntries = OfflineOutbox(fileURL: paths.outboxFileURL).loadEntries()
        #expect(legacyEntries.count == 1)
        #expect(legacyEntries[0].clientClipId == "rw-legacy-b2")
        #expect(legacyEntries[0].remoteMemoID == nil)
        #expect(!legacyEntries[0].remoteMemoCreated)
        _ = try OfflineOutbox(fileURL: paths.outboxFileURL).removeEntry(clientClipId: "rw-legacy-b2")

        // 2) Capture with context: POST /api/memos returns 200 with canonical server ID "srv-b2-ctx",
        //    then POST /api/memos/srv-b2-ctx/comments fails with a network error.
        let isOffline = LockedBox(false)
        let serverMemos = LockedBox<[String: String]>([:])
        let deletedPaths = LockedBox<[String]>([])

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let serverID = content.contains("Flush context body") ? "srv-b2-flush" : "srv-b2-ctx"
                serverMemos.withValue { $0[serverID] = content }
                let dto: [String: Any] = [
                    "name": "memos/\(serverID)",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "POST", path.hasSuffix("/comments") {
                return (-1, Data())
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                if isOffline.withValue({ $0 }) {
                    return (-1, Data())
                }
                deletedPaths.withValue { $0.append(path) }
                let id = String(path.dropFirst("/api/memos/".count))
                let existed = serverMemos.withValue { $0.removeValue(forKey: id) != nil }
                return (existed ? 200 : 404, Data("{}".utf8))
            }
            return (404, Data())
        }

        let selectedText = "Memo created before context comment failure."
        let snapshot = NativeConversationSnapshot(entries: [
            .message(.init(role: .user, renderedText: "Explain B2 partial capture.")),
            .message(.init(role: .assistant, renderedText: selectedText))
        ])
        let selection = CapturedSelection(
            text: selectedText,
            bundleIdentifier: "com.openai.chat",
            appName: "ChatGPT",
            nativeChat: NativeChatCapture(
                host: .chatGPT,
                title: "B2 Thread",
                backlink: URL(string: "https://chatgpt.com/c/b2-thread"),
                snapshot: snapshot
            ),
            capturedAt: now
        )
        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-b2",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: selection)
        )

        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline when context comment POST fails")
            return
        }
        let queued = try #require(coordinator.outbox.loadEntries().first { $0.clientClipId == localID })
        #expect(queued.remoteMemoCreated)
        #expect(queued.remoteMemoID == "srv-b2-ctx")
        #expect(serverMemos.withValue { $0["srv-b2-ctx"] != nil })

        // Offline delete MUST be rejected and preserve the outbox entry + card.
        isOffline.withValue { $0 = true }
        await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [localID])
        #expect(coordinator.cards.map(\.id) == [localID])
        #expect(!coordinator.deletedClipIDs.contains(localID))
        #expect(serverMemos.withValue { $0["srv-b2-ctx"] != nil })

        // Direct SnippetRepository.deleteSnippet must also reject offline delete.
        let repo = SnippetRepository(paths: paths, environment: env, client: client)
        await #expect(throws: RewindError.self) {
            _ = try await repo.deleteSnippet(id: localID)
        }
        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [localID])

        // Once online, delete must target canonical remoteMemoID "srv-b2-ctx" and clear local state.
        isOffline.withValue { $0 = false }
        await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        #expect(deletedPaths.withValue { $0 == ["/api/memos/srv-b2-ctx"] })
        #expect(serverMemos.withValue { $0["srv-b2-ctx"] == nil })
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

        // 3) Verify OfflineOutbox.flush persists remoteMemoID when POST /api/memos returns 200 and comment POST fails.
        let flushID = "rw-b2-flush-local"
        let flushEntry = OutboxEntry(
            clientClipId: flushID,
            memoContent: "#rewind/pending #source/chatgpt #rewind/has-ctx\n\nFlush context body",
            commentContent: "<!-- rewind-context-v1 -->\nPrompt: Q",
            createdAt: now
        )
        try coordinator.outbox.enqueue(flushEntry)
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let (flushed, remaining) = try await coordinator.outbox.flush(using: client, baseURL: baseURL, token: "tok-b2")
        #expect(flushed.isEmpty)
        let persistedFlush = try #require(remaining.first { $0.clientClipId == flushID })
        #expect(persistedFlush.remoteMemoCreated)
        #expect(persistedFlush.remoteMemoID == "srv-b2-flush")

        isOffline.withValue { $0 = true }
        await #expect(throws: RewindError.self) {
            _ = try await repo.deleteSnippet(id: flushID)
        }
        #expect(coordinator.outbox.loadEntries().contains { $0.clientClipId == flushID })

        isOffline.withValue { $0 = false }
        let deleted = try await repo.deleteSnippet(id: flushID)
        #expect(deleted == SnippetDeletionResult(id: flushID, deleted: true, disposition: .remoteAndLocal))
        #expect(deletedPaths.withValue { $0.contains("/api/memos/srv-b2-flush") })
        #expect(coordinator.outbox.loadEntries().isEmpty)
    }
}
