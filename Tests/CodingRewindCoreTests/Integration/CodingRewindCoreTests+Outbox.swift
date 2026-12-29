// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("Outbox flush retains new and replaced entries queued while the request is suspended", arguments: [false, true], [nil, "replacement", "\u{e9}"])
    func outboxPreservesEnqueuesDuringFlush(independentWriter: Bool, replacementBody: String?) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let writer = independentWriter ? OfflineOutbox(fileURL: outbox.fileURL) : outbox
        let now = Date(timeIntervalSince1970: 1_794_452_400)
        let replaceSnapshot = replacementBody != nil
        let old = OutboxEntry(clientClipId: "queued-old", memoContent: "#rewind/pending\n\ne\u{301}", commentContent: nil, createdAt: now)
        let replacement = OutboxEntry(clientClipId: old.clientClipId, memoContent: "#rewind/pending\n\n\(replacementBody ?? "")", commentContent: nil, createdAt: now)
        let added = OutboxEntry(clientClipId: "queued-new", memoContent: "#rewind/pending\n\nnew", commentContent: nil, createdAt: now)
        try outbox.enqueue(old)

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let gate = MemosResponseGate()
        let stored = try JSONEncoder().encode(MemoWireDTO(name: "memos/\(old.clientClipId)", content: old.memoContent, visibility: "PRIVATE"))
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            req.httpMethod == "POST" ? await gate.response() : (200, stored)
        }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let flush = Task { try await outbox.flush(using: MemosClient(session: session), baseURL: baseURL, token: "test-token") }
        await gate.waitForRequests(1)
        if replaceSnapshot { try writer.enqueue(replacement) }
        try writer.enqueue(added)
        await gate.release(0, status: 409)
        let result = try await flush.value

        let expected = replaceSnapshot ? [replacement, added] : [added]
        #expect(result.flushed.map(\.card.id) == [old.clientClipId])
        #expect(result.remaining == expected)
        #expect(OfflineOutbox(fileURL: outbox.fileURL).loadEntries() == expected)
    }

    @Test("A failed overlapping flush cannot resurrect entries removed by a successful flush")
    func overlappingOutboxFlushDoesNotResurrectEntries() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let second = OfflineOutbox(fileURL: first.fileURL)
        try first.enqueue(OutboxEntry(clientClipId: "overlapping", memoContent: "#rewind/pending\n\nbody", commentContent: nil))
        let firstSuite = UUID().uuidString.lowercased()
        let secondSuite = UUID().uuidString.lowercased()
        defer {
            MockMemosURLProtocol.unregister(suiteID: firstSuite)
            MockMemosURLProtocol.unregister(suiteID: secondSuite)
        }
        let firstURL = try #require(URL(string: "https://\(firstSuite).mock.memos.local"))
        let secondURL = try #require(URL(string: "https://\(secondSuite).mock.memos.local"))
        let firstGate = MemosResponseGate()
        let secondGate = MemosResponseGate()
        let stored = try JSONEncoder().encode(MemoWireDTO(name: "memos/overlapping", content: "#rewind/pending\n\nbody", visibility: "PRIVATE"))
        MockMemosURLProtocol.register(suiteID: firstSuite) { req, _ in
            req.httpMethod == "POST" ? await firstGate.response() : (404, Data())
        }
        MockMemosURLProtocol.register(suiteID: secondSuite) { req, _ in
            req.httpMethod == "POST" ? await secondGate.response() : (200, stored)
        }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)
        let failedFlush = Task { try await first.flush(using: client, baseURL: firstURL, token: "test-token") }
        await firstGate.waitForRequests(1)
        let successfulFlush = Task { try await second.flush(using: client, baseURL: secondURL, token: "test-token") }
        await secondGate.waitForRequests(1)
        await secondGate.release(0, status: 409)
        let success = try await successfulFlush.value
        #expect(success.flushed.map(\.card.id) == ["overlapping"])
        #expect(first.loadEntries().isEmpty)
        await firstGate.release(0, status: 503)
        let failure = try await failedFlush.value
        #expect(failure.remaining.isEmpty)
        #expect(first.loadEntries().isEmpty)
    }

    @Test("Outbox replay verifies private clip identity before accepting HTTP 409", arguments: ["canonical", "notFound", "invalidName", "differentBytes", "public", "empty", "unparseable"])
    func createClipResolvesCanonicalServerIDOn409(mode: String) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let now = try #require(MemosWireFormat.parseISO8601("2026-11-14T08:30:00Z"))
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let clipID = "rw-1794645000-abcd1234"
        let rawContent = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "  Cafe\u{301}\r\n\tline  \n",
            sourcePlatform: "antigravity",
            sourceTitle: "Session · Retry",
            sourceURL: "conversation://conv-retry",
            capturedAt: now,
            hasContext: true
        )
        let comment = CaptureContext(
            sessionTitle: "Session · Retry",
            prompt: "Why did retry post to wrong ID?",
            recentTurns: [ConversationTurn(role: "User", text: "Why did retry post to wrong ID?")]
        ).formattedCommentMarkdown()
        let enriched = "#rewind/synthesized #source/antigravity #project/replay\n\n> **Title:** Enriched\n\n  Cafe\u{301}\r\n\tline  \n"
        let entry = OutboxEntry(clientClipId: clipID, memoContent: rawContent, commentContent: comment, createdAt: now)
        try outbox.enqueue(entry)

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path == "/api/memos" {
                return (409, Data("{\"message\":\"already exists\"}".utf8))
            }
            if req.httpMethod == "GET" && path == "/api/memos/\(clipID)" {
                switch mode {
                case "notFound":
                    return (404, Data())
                case "invalidName":
                    let dto: [String: Any] = ["name": "", "content": rawContent]
                    return (200, (try? JSONSerialization.data(withJSONObject: dto)) ?? Data())
                default:
                    let stored: String
                    switch mode {
                    case "differentBytes": stored = enriched.replacingOccurrences(of: "e\u{301}", with: "\u{e9}")
                    case "empty": stored = ""
                    case "unparseable": stored = "A memo outside Coding Rewind"
                    default: stored = enriched
                    }
                    let dto = MemoWireDTO(
                        name: "memos/srv-canonical-77", content: stored,
                        createTime: "2026-11-14T08:30:00Z", visibility: mode == "public" ? "PUBLIC" : "PRIVATE"
                    )
                    return (200, try! JSONEncoder().encode(dto))
                }
            }
            if req.httpMethod == "POST" && path.hasSuffix("/comments") {
                return (200, Data("{\"name\":\"memos/comment-1\",\"content\":\"ok\"}".utf8))
            }
            return (500, Data())
        }

        let client = MemosClient(session: makeMockSession())
        if mode != "canonical" {
            do {
                _ = try await outbox.deliver(entry, using: client, baseURL: baseURL, token: "tok-409")
                Issue.record("Expected a replay conflict")
            } catch let error as RewindError {
                guard case .httpError(409, _) = error else { throw error }
            }
            let result = try await outbox.flush(using: client, baseURL: baseURL, token: "tok-409")
            #expect(result.flushed.isEmpty)
            #expect(result.remaining == [entry])
            #expect(outbox.loadEntries() == [entry])
            #expect(!MockMemosURLProtocol.recordedRequests(suiteID: suiteID).contains { $0.url.path.hasSuffix("/comments") })
            return
        }

        let result = try await outbox.flush(using: client, baseURL: baseURL, token: "tok-409")
        let saved = try #require(result.flushed.first?.card)
        #expect(saved.id == "srv-canonical-77")
        #expect(saved.rawContent.utf8.elementsEqual(enriched.utf8))
        #expect(outbox.loadEntries().isEmpty)
        let recorded = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recorded.count == 3)
        #expect(recorded[0].method == "POST" && recorded[0].url.path == "/api/memos")
        #expect(recorded[1].method == "GET" && recorded[1].url.path == "/api/memos/\(clipID)")
        #expect(recorded[2].method == "POST" && recorded[2].url.path == "/api/memos/srv-canonical-77/comments")
        #expect(recorded[2].url.query == "commentId=\(clipID)-ctx")
    }

    @Test("Remote metadata writes keep a new same-ID outbox entry queued during PATCH", arguments: [false, true])
    func metadataWritePreservesNewOutboxSnapshot(archive: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let outbox = OfflineOutbox(fileURL: paths.outboxFileURL)
        let id = "same-id"
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let raw = "#rewind/ready #source/macos\n\nOriginal body"
        let replacement = OutboxEntry(
            clientClipId: id, memoContent: "#rewind/pending #source/macos\n\nNew queued body",
            commentContent: nil, createdAt: now.addingTimeInterval(1)
        )
        try outbox.enqueue(OutboxEntry(clientClipId: id, memoContent: raw, commentContent: nil, createdAt: now))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let dto = try JSONEncoder().encode(MemoWireDTO(name: "memos/\(id)", content: raw))
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/api/memos"), ("GET", "/api/memos/same-id"):
                return (200, dto)
            case ("PATCH", "/api/memos/same-id"):
                do { try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(replacement) }
                catch { Issue.record("Could not queue replacement: \(error)") }
                return (204, Data())
            case ("GET", "/api/memos/same-id/comments"):
                return (200, Data(#"{"memos":[]}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let repo = SnippetRepository(paths: paths, environment: [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ], client: MemosClient(session: makeMockSession()))

        if archive {
            #expect(try await repo.archiveSnippet(id: id).status == .synthesized)
        } else {
            #expect(try await repo.updateSnippetMetadata(id: id, patch: SnippetMetadataPatch(title: "Updated")).title == "Updated")
        }
        #expect(outbox.loadEntries() == [replacement])
    }

    @Test("Remote note append resolves credentials and fetches the memo once, and metadata edits preserve notes")
    func appendNoteReadsMemoAndCredentialsOnce() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let fakeOp = dir.appendingPathComponent("fake-op")
        try AtomicFile.writeUTF8("#!/bin/sh\nprintf fixture-token\n", to: fakeOp, permissions: 0o755)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "op_executable": fakeOp.path, "token_reference": "op://vault/memos/token"
        ], format: .xml, options: 0)
        try AtomicFile.writeData(plist, to: paths.developerCredentialsFileURL)
        let resolutions = LockedBox(0)
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let id = "memo-note"
        let now = Date()
        let dto = try JSONEncoder().encode(MemoWireDTO(name: "memos/\(id)", content: "#rewind/ready #source/macos\n\nOriginal body"))
        let existingNote = try MemosWireFormat.formatNoteComment(note: "Earlier note", author: nil, createdAt: now.addingTimeInterval(-15))
        let comments = try JSONEncoder().encode(["memos": [MemoWireDTO(name: "memos/note-previous", content: existingNote)]])
        let commentStatus = LockedBox(200)
        MockMemosURLProtocol.register(suiteID: suiteID) { req, body in
            guard req.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" else { return (401, Data()) }
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/api/memos/memo-note"):
                return (200, dto)
            case ("GET", "/api/memos/memo-note/comments"):
                return (commentStatus.withValue { $0 }, comments)
            case ("POST", "/api/memos/memo-note/comments"):
                let request = try! JSONDecoder().decode([String: String].self, from: body)
                #expect(request["visibility"] == "PRIVATE")
                return (200, try! JSONEncoder().encode(MemoWireDTO(name: "memos/note-new", content: request["content"]!)))
            case ("PATCH", "/api/memos/memo-note"):
                return (204, Data())
            default:
                return (404, Data())
            }
        }
        let repo = SnippetRepository(paths: paths, environment: [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ], client: MemosClient(session: makeMockSession()), executableValidator: { url in
            resolutions.withValue { $0 += 1 }
            return url == fakeOp.resolvingSymlinksInPath()
        })

        let record = try await repo.appendSnippetNote(id: id, content: "New note", now: now)
        #expect(record.notes.map(\.content) == ["Earlier note", "New note"])
        #expect(resolutions.withValue { $0 } == 1)
        let gets = MockMemosURLProtocol.recordedRequests(suiteID: suiteID).filter { $0.method == "GET" }
        #expect(gets.map { $0.url.path } == ["/api/memos/memo-note", "/api/memos/memo-note/comments"])

        let updated = try await repo.updateSnippetMetadata(id: id, patch: SnippetMetadataPatch(title: "Edited"), now: now)
        #expect(updated.notes.map(\.content) == ["Earlier note"])

        commentStatus.withValue { $0 = 500 }
        do {
            _ = try await repo.getSnippet(id: id, now: now)
            Issue.record("Expected comment-fetch failure")
        } catch let error as RewindError {
            guard case .httpError(500, _) = error else { throw error }
        }
    }

    @Test("MemosClient.deleteMemo handles 200, 404, 500, network failure, and invalid IDs")
    func memosClientDeleteMemoResponses() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let client = MemosClient(session: makeMockSession())

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            guard req.httpMethod == "DELETE" else { return (405, Data()) }
            switch req.url?.path {
            case "/api/memos/rw-ok":
                return (200, Data("{}".utf8))
            case "/api/memos/rw-missing":
                return (404, Data("{\"message\":\"not found\"}".utf8))
            case "/api/memos/rw-err":
                return (500, Data("internal failure".utf8))
            case "/api/memos/rw-net":
                return (-1, Data())
            default:
                return (404, Data())
            }
        }

        #expect(try await client.deleteMemo(id: "memos/rw-ok", baseURL: baseURL, token: "tok-del") == true)
        #expect(try await client.deleteMemo(id: "rw-missing", baseURL: baseURL, token: "tok-del") == false)

        await #expect(throws: RewindError.httpError(statusCode: 500, body: "internal failure")) {
            _ = try await client.deleteMemo(id: "rw-err", baseURL: baseURL, token: "tok-del")
        }

        do {
            _ = try await client.deleteMemo(id: "rw-net", baseURL: baseURL, token: "tok-del")
            Issue.record("Expected networkFailure")
        } catch RewindError.networkFailure {
        } catch {
            Issue.record("Expected networkFailure, got \(error)")
        }

        await #expect(throws: RewindError.invalidClipID("../bad")) {
            _ = try await client.deleteMemo(id: "../bad", baseURL: baseURL, token: "tok-del")
        }

        let recorded = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recorded.count == 4)
        #expect(recorded[0].method == "DELETE")
        #expect(recorded[0].url.path == "/api/memos/rw-ok")
        #expect(recorded[0].authHeader == "Bearer tok-del")
    }

    @Test("OfflineOutbox.removeEntry and HotCache.removeCard return removal status without 72h pruning on removeCard")
    func outboxAndHotCacheRemoveReturnBooleans() throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        #expect(try outbox.removeEntry(clientClipId: "absent") == false)
        try outbox.enqueue(OutboxEntry(clientClipId: "c1", memoContent: "#rewind/pending\n\nbody", commentContent: nil))
        #expect(try outbox.removeEntry(clientClipId: "c1") == true)
        #expect(try outbox.removeEntry(clientClipId: "c1") == false)

        let cache = HotCache(fileURL: dir.appendingPathComponent("hot_cache.json"))
        #expect(try cache.removeCard(id: "absent") == false)
        let now = Date()
        let oldCard = RewindCard(
            id: "old-raw",
            rawContent: "#rewind/ready #source/macos\n\nold",
            status: .ready,
            sourcePlatform: "macos",
            sourceTitle: "macos",
            verbatimText: "old",
            createdAt: now.addingTimeInterval(-RewindCard.hotWindowSeconds - 120)
        )
        let freshCard = RewindCard(
            id: "fresh-raw",
            rawContent: "#rewind/ready #source/macos\n\nfresh",
            status: .ready,
            sourcePlatform: "macos",
            sourceTitle: "macos",
            verbatimText: "fresh",
            createdAt: now
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([oldCard, freshCard]).write(to: cache.fileURL)

        #expect(try cache.removeCard(id: "fresh-raw") == true)
        #expect(try cache.removeCard(id: "fresh-raw") == false)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let rawRemaining = try decoder.decode([RewindCard].self, from: Data(contentsOf: cache.fileURL))
        #expect(rawRemaining.map(\.id) == ["old-raw"])
    }
}
