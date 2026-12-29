// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("Archiving a provisional card preserves context and verifies 409 replay without resurrecting the card", arguments: [409, 500], [false, true])
    @MainActor
    func provisionalCardArchivedWhileCaptureSelectionAwaitsPreservesContextAndDoesNotResurrectPending(captureStatus: Int, captureCompletesFirst: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let convID = "33333333-3333-3333-3333-333333333333"
        try writeTranscript([
            ["type": "USER_INPUT", "content": "Why preserve provisional context?"],
            ["type": "PLANNER_RESPONSE", "content": "Selected provisional answer"]
        ], conversationID: convID, home: dir)

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let captureGate = MemosResponseGate()
        let patchGate = MemosResponseGate()
        let postCounter = LockedBox(0)
        let stored = LockedBox<Data?>(nil)

        MockMemosURLProtocol.register(suiteID: suiteID) { req, body in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let currentPost = postCounter.withValue { count -> Int in
                    count += 1
                    return count
                }
                if currentPost == 1 {
                    let id = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                    let content = try! JSONDecoder().decode([String: String].self, from: body)["content"]
                    let memo = MemoWireDTO(name: "memos/\(id!)", content: content!, visibility: "PRIVATE")
                    stored.withValue { $0 = try! JSONEncoder().encode(memo) }
                    let (status, _) = await captureGate.response()
                    return (status, Data("{\"message\":\"status \(status)\"}".utf8))
                }
                return (409, Data("{\"message\":\"already exists\"}".utf8))
            }
            if req.httpMethod == "GET", path.hasPrefix("/api/memos/") {
                return stored.withValue { $0.map { (200, $0) } ?? (404, Data()) }
            }
            if req.httpMethod == "POST", path.hasSuffix("/comments") {
                return (200, Data("{\"name\":\"memos/ctx-comment\",\"content\":\"ok\"}".utf8))
            }
            if req.httpMethod == "PATCH", path.hasPrefix("/api/memos/") {
                let content = try! JSONDecoder().decode([String: String].self, from: body)["content"]!
                let id = path.split(separator: "/").last!
                let memo = MemoWireDTO(name: "memos/\(id)", content: content, visibility: "PRIVATE")
                stored.withValue { $0 = try! JSONEncoder().encode(memo) }
                _ = await patchGate.response()
                return (204, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                return (200, Data("{\"memos\":[]}".utf8))
            }
            return (404, Data())
        }

        let convURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(convID)"))
        let conv = try #require(AntigravityConversationID(webAreaURL: convURL))
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-prov-arch",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Selected provisional answer",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity",
                windowTitle: "Archive Race Session",
                antigravityConversationID: conv
            )),
            antigravityContext: AntigravityCaptureContext(homeDirectory: dir)
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await captureGate.waitForRequests(1)
        #expect(coordinator.cards.count == 1)
        let provisionalID = coordinator.cards[0].id

        let archiveTask = Task { await coordinator.archiveCards(ids: [provisionalID]) }
        await patchGate.waitForRequests(1)
        if captureCompletesFirst {
            await captureGate.release(0, status: captureStatus)
            let expected: SelectionCaptureOutcome = captureStatus == 500
                ? .queuedOffline(cardID: provisionalID)
                : .saved(cardID: provisionalID, sourceTitle: "Archive Race Session")
            #expect(await captureTask.value == expected)
        }
        await patchGate.release(0, status: 204)
        await archiveTask.value
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards().isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))

        if !captureCompletesFirst {
            await captureGate.release(0, status: captureStatus)
            #expect(await captureTask.value == .saved(cardID: provisionalID, sourceTitle: "Archive Race Session"))
        }
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards().isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))
        #expect(!coordinator.isErrorBanner)

        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.contains {
            $0.method == "POST"
                && $0.url.path == "/api/memos/\(provisionalID)/comments"
                && $0.body.contains("<!-- rewind-context-v1 -->")
                && $0.body.contains("Why preserve provisional context?")
        })
        #expect(requests.contains {
            $0.method == "PATCH"
                && $0.url.path == "/api/memos/\(provisionalID)"
                && $0.body.contains("#rewind/synthesized")
        })
    }

    @Test("Outbox card archived mid-flush in refresh is neither deleted remotely nor resurrected")
    @MainActor
    func outboxCardArchivedMidFlushInRefreshIsNotDeletedOrResurrected() async throws {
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
                text: "Outbox mid-flush archive",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline")
            return
        }

        let flushGate = MemosResponseGate()
        let postCounter = LockedBox(0)
        let now = Date()
        let pending = try #require(coordinator.outbox.loadEntries().first)
        let memo = try JSONEncoder().encode(MemoWireDTO(name: "memos/srv-mid-arch", content: pending.memoContent))

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let idx = postCounter.withValue { count -> Int in
                    count += 1
                    return count
                }
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                if idx == 1 {
                    let (status, _) = await flushGate.response()
                    let resp: [String: Any] = [
                        "name": "memos/srv-mid-arch",
                        "content": content,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]
                    return (status, try! JSONSerialization.data(withJSONObject: resp))
                }
                let resp: [String: Any] = [
                    "name": "memos/srv-mid-arch",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: resp))
            }
            if req.httpMethod == "PATCH", path == "/api/memos/srv-mid-arch" {
                return (204, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos/srv-mid-arch" {
                return (200, memo)
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                return (200, Data("{\"memos\":[]}".utf8))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-mid-arch",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refreshTask = Task { await coordinator.refresh() }
        await flushGate.waitForRequests(1)

        await coordinator.archiveCards(ids: [localID])
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)

        await flushGate.release(0, status: 200)
        await refreshTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(!requests.contains { $0.method == "DELETE" })
        #expect(requests.contains { $0.method == "PATCH" && $0.url.path == "/api/memos/srv-mid-arch" })
    }
}
