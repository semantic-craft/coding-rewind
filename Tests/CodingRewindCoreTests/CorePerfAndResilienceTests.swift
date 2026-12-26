// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import os
import Testing

private final class CorePerfMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data) -> (Int, [String: String], Data)

    struct RecordedCall: Sendable {
        let method: String
        let url: URL
        let rangeHeader: String?
        let authorization: String?
        let body: Data
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]
    private nonisolated(unsafe) static var calls: [String: [RecordedCall]] = [:]

    static func register(suiteID: String, handler: @escaping Handler) {
        lock.lock()
        handlers[suiteID] = handler
        calls[suiteID] = []
        lock.unlock()
    }

    static func unregister(suiteID: String) {
        lock.lock()
        handlers.removeValue(forKey: suiteID)
        calls.removeValue(forKey: suiteID)
        lock.unlock()
    }

    static func recordedCalls(suiteID: String) -> [RecordedCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls[suiteID] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".coreperf.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host,
              let suiteID = host.components(separatedBy: ".coreperf.mock.local").first else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let bodyData = Self.readBody(from: request)
        Self.lock.lock()
        let handler = Self.handlers[suiteID]
        Self.calls[suiteID, default: []].append(
            RecordedCall(
                method: request.httpMethod ?? "GET",
                url: url,
                rangeHeader: request.value(forHTTPHeaderField: "Range"),
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                body: bodyData
            )
        )
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        let (status, headers, payload) = handler(request, bodyData)
        if status < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }

        var mergedHeaders = headers
        if mergedHeaders["Content-Type"] == nil {
            mergedHeaders["Content-Type"] = "application/json"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: mergedHeaders
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct CorePerfStubCapturer: SelectionCapturing {
    let selection: CapturedSelection
    func captureFrontmostSelection() async throws -> CapturedSelection { selection }
}

@Suite("Core Perf & Resilience Regression Suite")
struct CorePerfAndResilienceTests {
    private func makeScratchDir() throws -> URL {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-coreperf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMockClient() -> MemosClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CorePerfMockURLProtocol.self]
        return MemosClient(session: URLSession(configuration: config))
    }

    @Test("A configuration change in flight cannot relabel the source of a completed interval")
    func intervalUsesTheEndpointThatProducedTheSnapshot() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"))
        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }
        let original = try #require(URL(string: "https://\(suiteID).coreperf.mock.local"))
        let next = "https://other.invalid"
        try paths.saveMemosURLString(original.absoluteString)
        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            guard req.httpMethod == "GET", req.url?.path == "/api/memos" else { return (404, [:], Data()) }
            do { try paths.saveMemosURLString(next) } catch { return (500, [:], Data()) }
            return (200, [:], Data(#"{"memos":[]}"#.utf8))
        }
        let env = [StoragePaths.qaEnvironmentKey: "1", StoragePaths.memosTokenEnvironmentKey: "fixture"]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let interval = SnippetInterval(start: start, end: start.addingTimeInterval(60))
        var query = SnippetQuery()
        query.interval = interval
        let result = try await repo.listSnippets(query)
        let expected = try interval.page([], limit: 500, status: query.status, resolution: .online,
                                         pending: 0, baseURL: original)
        #expect(paths.readConfiguredMemosURLString(environment: env) == next)
        #expect(result.coverage == "complete")
        #expect(result.sourceInstance == expected.sourceInstance)
    }

    // MARK: - Deliverable 2B: ContextCommentWireFormat 7,680 UTF-8 Byte Budget

    @Test("ContextCommentWireFormat enforces strict 7680 UTF-8 byte budget on CJK and emoji, truncating Recent Turns first")
    func contextCommentEnforcesUTF8ByteBudgetPreservingMetadataAndLead() throws {
        // 3,200 CJK chars = 9,600 UTF-8 bytes (< 4,000 characters, but > 8,192 bytes!)
        let cjkTurn1 = "早期轮次：" + String(repeating: "汉", count: 1_600)
        let cjkTurn2 = "近期代码：\n```swift\n" + String(repeating: "文", count: 1_500) + "\n```"
        let emojiTurn = "尾部表情：" + String(repeating: "🚀", count: 500) // 2,000 UTF-8 bytes

        let context = CaptureContext(
            sessionTitle: "UTF-8 字节预算回归测试",
            sessionID: "conv-utf8-budget-001",
            lead: .sessionOpening("这是会话开场白，必须完整保留，不能被 Recent Turns 挤掉。"),
            prompt: "请分析 Memos 8192 字节内容上限与 UTF-8 截断策略。",
            recentTurns: [
                ConversationTurn(role: "User", text: cjkTurn1),
                ConversationTurn(role: "Assistant", text: cjkTurn2),
                ConversationTurn(role: "User", text: emojiTurn)
            ],
            messageAnchor: MessageAnchor(stepIndex: 14, turnIndex: 3, role: .assistant)
        )

        let formatted = MemosWireFormat.formatContextComment(context)
        #expect(formatted.utf8.count <= 7_680)
        #expect(formatted.hasPrefix(MemosWireFormat.contextCommentMarker))

        let parsed = try #require(MemosWireFormat.parseContextComment(formatted))
        #expect(parsed.sessionID == "conv-utf8-budget-001")
        #expect(parsed.sessionTitle == "UTF-8 字节预算回归测试")
        #expect(parsed.prompt == "请分析 Memos 8192 字节内容上限与 UTF-8 截断策略。")
        #expect(parsed.sessionOpening == "这是会话开场白，必须完整保留，不能被 Recent Turns 挤掉。")
        #expect(parsed.messageAnchor == MessageAnchor(stepIndex: 14, turnIndex: 3, role: .assistant))
        #expect(!parsed.recentTurns.isEmpty)

        // Even when Prompt + Page Lead alone exceed 7,680 UTF-8 bytes with unbalanced code fence,
        // output MUST stay <= 7,680 UTF-8 bytes, preserve Session ID, and remain valid parseable UTF-8.
        let giantPrompt = "```markdown\n" + String(repeating: "语", count: 2_600) // 7,800+ UTF-8 bytes, unclosed fence
        let giantLead = String(repeating: "导", count: 1_000) // 3,000 UTF-8 bytes
        let extremeContext = CaptureContext(
            sessionTitle: "Extreme Overflow",
            sessionID: "conv-extreme-002",
            lead: .pageLead(giantLead),
            prompt: giantPrompt,
            recentTurns: [ConversationTurn(role: "User", text: String(repeating: "丢", count: 500))]
        )
        let extremeFormatted = MemosWireFormat.formatContextComment(extremeContext)
        #expect(extremeFormatted.utf8.count <= 7_680)
        let extremeParsed = try #require(MemosWireFormat.parseContextComment(extremeFormatted))
        #expect(extremeParsed.sessionID == "conv-extreme-002")
        #expect(!extremeParsed.prompt.isEmpty)
        #expect(extremeParsed.pageLead != nil)
        #expect(extremeParsed.recentTurns.isEmpty)
    }

    // MARK: - Deliverable 2A: Outbox 4xx/429 Dead-Letter Quarantine

    @Test("OfflineOutbox.flush quarantines deterministic 4xx/429 RESOURCE_EXHAUSTED to 0600 dead-letter while retaining transient errors")
    func outboxFlushQuarantinesDeterministicFailuresAndKeepsTransientRetries() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let outbox = OfflineOutbox(fileURL: paths.outboxFileURL)
        let now = Date(timeIntervalSince1970: 1_763_200_000)

        func makeEntry(_ id: String, body: String, comment: String? = nil) -> OutboxEntry {
            OutboxEntry(
                clientClipId: id,
                memoContent: "#rewind/pending #source/macos\n\n\(body)",
                commentContent: comment,
                createdAt: now
            )
        }

        try outbox.enqueue(makeEntry("rw-poison-400", body: "bad request poison"))
        try outbox.enqueue(makeEntry("rw-poison-429-len", body: "oversize poison", comment: "<!-- rewind-context-v1 -->\nPrompt: huge"))
        try outbox.enqueue(makeEntry("rw-transient-429", body: "rate limited transient"))
        try outbox.enqueue(makeEntry("rw-transient-401", body: "auth expired transient"))
        try outbox.enqueue(makeEntry("rw-transient-403", body: "proxy acl transient"))
        try outbox.enqueue(makeEntry("rw-transient-408", body: "timeout transient"))
        try outbox.enqueue(makeEntry("rw-transient-503", body: "server busy transient"))
        try outbox.enqueue(makeEntry("rw-transient-net", body: "offline transient"))
        try outbox.enqueue(makeEntry("rw-ok", body: "healthy clip"))

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            let components = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
            let memoId = components?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
            let path = req.url?.path ?? ""

            if path == "/api/memos", req.httpMethod == "POST" {
                switch memoId {
                case "rw-poison-400":
                    return (400, [:], Data(#"{"code":3,"message":"content too long"}"#.utf8))
                case "rw-poison-429-len":
                    let dto = MemoWireDTO(name: "memos/rw-poison-429-len", content: "#rewind/pending #source/macos\n\noversize poison", visibility: "PRIVATE")
                    return (200, [:], try! JSONEncoder().encode(dto))
                case "rw-transient-429":
                    return (429, [:], Data(#"{"message":"Too Many Requests - rate limit exceeded"}"#.utf8))
                case "rw-transient-401":
                    return (401, [:], Data(#"{"message":"unauthorized"}"#.utf8))
                case "rw-transient-403":
                    return (403, [:], Data(#"{"message":"forbidden by temporary proxy ACL"}"#.utf8))
                case "rw-transient-408":
                    return (408, [:], Data(#"{"message":"request timeout"}"#.utf8))
                case "rw-transient-503":
                    return (503, [:], Data(#"{"message":"service unavailable"}"#.utf8))
                case "rw-transient-net":
                    return (-1, [:], Data())
                case "rw-ok":
                    let dto = MemoWireDTO(name: "memos/rw-ok", content: "#rewind/pending #source/macos\n\nhealthy clip", visibility: "PRIVATE")
                    return (200, [:], try! JSONEncoder().encode(dto))
                default:
                    return (404, [:], Data())
                }
            }
            if path == "/api/memos/rw-poison-429-len/comments", req.httpMethod == "POST" {
                return (429, [:], Data(#"{"code":8,"status":"RESOURCE_EXHAUSTED","message":"content length exceeds limit of 8192 bytes"}"#.utf8))
            }
            return (404, [:], Data())
        }

        let client = makeMockClient()
        let baseURL = URL(string: "https://\(suiteID).coreperf.mock.local")!

        let first = try await outbox.flush(using: client, baseURL: baseURL, token: "tok")
        #expect(first.flushed.map(\.clientClipId) == ["rw-ok"])

        let remainingIDs = Set(first.remaining.map(\.clientClipId))
        #expect(remainingIDs == [
            "rw-transient-429",
            "rw-transient-401",
            "rw-transient-403",
            "rw-transient-408",
            "rw-transient-503",
            "rw-transient-net"
        ])

        let deadLetters = outbox.loadDeadLetterEntries()
        #expect(deadLetters.map(\.entry.clientClipId) == ["rw-poison-400", "rw-poison-429-len"])
        #expect(deadLetters[0].statusCode == 400)
        #expect(deadLetters[0].reason.contains("content too long"))
        #expect(deadLetters[1].statusCode == 429)
        #expect(deadLetters[1].reason.contains("RESOURCE_EXHAUSTED"))

        var st = stat()
        #expect(lstat(paths.outboxDeadLetterFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Second flush MUST NOT hit the network for quarantined poison pills!
        let callCountBeforeSecond = CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID).count
        _ = try await outbox.flush(using: client, baseURL: baseURL, token: "tok")
        let secondCalls = Array(CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID).dropFirst(callCountBeforeSecond))
        let secondMemoIDs = secondCalls.compactMap {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "memoId" })?.value
        }
        #expect(!secondMemoIDs.contains("rw-poison-400"))
        #expect(!secondMemoIDs.contains("rw-poison-429-len"))
    }

    @Test("AppCoordinator.captureSelection quarantines deterministic 429 RESOURCE_EXHAUSTED instead of poisoning outbox")
    @MainActor
    func coordinatorCaptureQuarantinesDeterministicFailure() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                return (429, [:], Data(#"{"code":8,"status":"RESOURCE_EXHAUSTED","message":"content length limit exceeded"}"#.utf8))
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-qa",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: makeMockClient(),
            capturer: CorePerfStubCapturer(
                selection: CapturedSelection(
                    text: "Oversized clip body",
                    bundleIdentifier: "com.apple.Notes",
                    appName: "Notes"
                )
            ),
            language: .en
        )

        let outcome = await coordinator.captureSelection()
        if case .failed(.httpError(let statusCode, _)) = outcome {
            #expect(statusCode == 429)
        } else {
            Issue.record("Expected .failed(.httpError(429, ...)), got \(outcome)")
        }
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.outbox.loadDeadLetterEntries().count == 1)
        #expect(coordinator.outbox.loadDeadLetterEntries().first?.statusCode == 429)
        #expect(coordinator.cards.isEmpty)
    }

    // MARK: - Deliverable 4: AppCoordinator.libraryProjection Memoization

    @Test("AppCoordinator.libraryProjection memoizes O(1) across repeated reads and invalidates on every input mutation")
    @MainActor
    func libraryProjectionMemoizesAndInvalidatesOnInputMutations() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC(now)
        let ref = try #require(PlaceRef(tag: "project/swift"))
        let placeMemo = MemoWireDTO(
            name: "memos/\(ref.memoID)",
            content: MemosWireFormat.formatPlaceMemo(PlaceRecord(ref: ref, title: "Swift")),
            createTime: iso
        )
        let clip1 = MemoWireDTO(
            name: "memos/rw-memo-1",
            content: "#rewind/ready #source/antigravity #project/swift #role/claim\n\n> **Title:** Claim One\n> **Source:** [AGY](conversation://c1) · \(iso)\n\nClaim body one",
            createTime: iso
        )
        let clip2 = MemoWireDTO(
            name: "memos/rw-memo-2",
            content: "#rewind/ready #source/chatgpt #role/question\n\n> **Title:** Question Two\n> **Source:** [ChatGPT](https://chatgpt.com/c/c2) · \(iso)\n\nQuestion body two",
            createTime: iso
        )

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }
        let listPayload = try JSONEncoder().encode(["memos": [placeMemo, clip1, clip2]])
        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "GET", req.url?.path == "/api/memos" {
                return (200, [:], listPayload)
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-qa",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: makeMockClient(),
            capturer: CorePerfStubCapturer(
                selection: CapturedSelection(text: "x", bundleIdentifier: "com.apple.Notes", appName: "Notes")
            ),
            language: .en
        )

        // Single unified refresh(includeLibrary: true) populates both cards & libraryRecords in 1 scan
        await coordinator.refresh(includeLibrary: true)
        #expect(CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID).filter { $0.url.path == "/api/memos" }.count == 1)
        #expect(coordinator.cards.count == 2)
        #expect(coordinator.libraryRecords?.count == 2)
        #expect(coordinator.places.count == 1)

        let first = coordinator.libraryProjection
        let baselineComputes = coordinator.libraryProjectionComputeCount
        #expect(baselineComputes == 1)
        #expect(first.visibleItems.count == 2)

        // Repeated reads during SwiftUI body evaluation must be O(1) with ZERO recomputation
        for _ in 0..<25 {
            let repeated = coordinator.libraryProjection
            #expect(repeated == first)
        }
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes)

        // Search text change invalidates cache
        coordinator.librarySearchText = "Question"
        let searched = coordinator.libraryProjection
        #expect(searched.visibleItems.map(\.id) == ["rw-memo-2"])
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 1)
        _ = coordinator.libraryProjection
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 1)

        // Scope change invalidates cache
        coordinator.librarySearchText = ""
        coordinator.libraryScope = .place(ref)
        let scoped = coordinator.libraryProjection
        #expect(scoped.visibleItems.map(\.id) == ["rw-memo-1"])
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 2)

        // Focused clip change invalidates cache
        coordinator.libraryScope = .all
        coordinator.libraryFocusedClipID = "rw-memo-2"
        let focused = coordinator.libraryProjection
        #expect(focused.inspectedItem?.id == "rw-memo-2")
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 3)

        // Detail state & cached detail changes invalidate cache
        let loadedDetail = CardDetail(context: nil, notes: [SnippetNote(id: "n1", author: "a", content: "note", createdAt: now)], isCompleteFromServer: true)
        coordinator.cachedCardDetails["rw-memo-2"] = loadedDetail
        coordinator.cardDetailStates["rw-memo-2"] = .loaded(loadedDetail)
        let withDetail = coordinator.libraryProjection
        #expect(withDetail.inspectedDetailState == .loaded(loadedDetail))
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 4)

        // Compare bench change invalidates cache
        coordinator.libraryCompareBenchClipIDs = ["rw-memo-1", "rw-memo-2"]
        let withBench = coordinator.libraryProjection
        #expect(withBench.compareBench.isActive)
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 5)

        // Archived clip set & triage count changes invalidate cache
        coordinator.triagedInSessionCount += 1
        let withTriage = coordinator.libraryProjection
        #expect(withTriage.triageProgress.triagedInSessionCount == 1)
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 6)
    }

    // MARK: - Deliverable 5: MemosClient.uploadOriginal Fast Verification

    @Test("MemosClient.uploadOriginal skips preflight 404 GET on brand-new upload and verifies 64-byte Range 206")
    func uploadOriginalBrandNewSkipsPreflightAndUsesRangePrefixVerification() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))

        let payload = Data((0..<(256 * 1024)).map { UInt8($0 & 0xFF) })
        let original = try ClipOriginal(filename: "diagram.png", data: payload)
        let clipID = "rw-orig-fast-206"
        let attachmentID = ClipOriginal.attachmentID(for: clipID)
        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let content = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "Diagram excerpt",
            sourcePlatform: "macos",
            sourceTitle: original.filename,
            sourceURL: nil,
            capturedAt: now,
            hasContext: false,
            hasOriginal: true
        )
        try outbox.enqueue(OutboxEntry(
            clientClipId: clipID,
            memoContent: content,
            commentContent: nil,
            createdAt: now,
            original: original
        ))

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if method == "POST", path == "/api/memos" {
                let dto = MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE")
                return (200, [:], try! JSONEncoder().encode(dto))
            }
            if method == "POST", path == "/api/attachments" {
                let meta: [String: String] = [
                    "name": "attachments/\(attachmentID)",
                    "memo": "memos/\(clipID)",
                    "type": "application/octet-stream",
                    "filename": original.storedFilename,
                    "size": String(original.envelope.count)
                ]
                return (200, [:], try! JSONEncoder().encode(meta))
            }
            if method == "GET", path == "/file/attachments/\(attachmentID)" {
                if req.value(forHTTPHeaderField: "Range") == "bytes=0-63" {
                    let prefix = Data(original.envelope.prefix(64))
                    return (206, ["Content-Range": "bytes 0-63/\(original.envelope.count)"], prefix)
                }
                return (200, [:], original.envelope)
            }
            return (404, [:], Data())
        }

        let client = makeMockClient()
        let baseURL = URL(string: "https://\(suiteID).coreperf.mock.local")!
        let result = try await outbox.flush(using: client, baseURL: baseURL, token: "tok")
        #expect(result.flushed.map(\.clientClipId) == [clipID])
        #expect(result.remaining.isEmpty)

        let calls = CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID)
        let preflightMetaGets = calls.filter { $0.method == "GET" && $0.url.path == "/api/attachments/\(attachmentID)" }
        #expect(preflightMetaGets.isEmpty, "Brand-new upload must skip preflight GET /api/attachments/<id>")

        let fileGets = calls.filter { $0.method == "GET" && $0.url.path == "/file/attachments/\(attachmentID)" }
        #expect(fileGets.count == 1)
        #expect(fileGets.first?.rangeHeader == "bytes=0-63")
    }

    @Test("MemosClient.uploadOriginal keeps full read-back verification on 409 conflict and rejects mismatched Range prefix")
    func uploadOriginalKeepsFullReadBackOn409AndRejectsCorruptRangePrefix() async throws {
        let payload = Data("exact original bytes for 409 integrity check".utf8)
        let original = try ClipOriginal(filename: "spec.txt", data: payload)
        let clipID = "rw-orig-409-full"
        let attachmentID = ClipOriginal.attachmentID(for: clipID)
        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let content = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "Spec excerpt",
            sourcePlatform: "macos",
            sourceTitle: original.filename,
            sourceURL: nil,
            capturedAt: now,
            hasContext: false,
            hasOriginal: true
        )

        // 1) 409 conflict must perform full downloadOriginal (GET /api/attachments/<id> + full GET /file/attachments/<id> without Range).
        let suite409 = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suite409) }
        CorePerfMockURLProtocol.register(suiteID: suite409) { req, _ in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if method == "POST", path == "/api/memos" {
                let dto = MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE")
                return (200, [:], try! JSONEncoder().encode(dto))
            }
            if method == "POST", path == "/api/attachments" {
                return (409, [:], Data())
            }
            if method == "GET", path == "/api/attachments/\(attachmentID)" {
                let meta: [String: String] = [
                    "name": "attachments/\(attachmentID)",
                    "memo": "memos/\(clipID)",
                    "type": "application/octet-stream",
                    "filename": original.storedFilename,
                    "size": String(original.envelope.count)
                ]
                return (200, [:], try! JSONEncoder().encode(meta))
            }
            if method == "GET", path == "/file/attachments/\(attachmentID)" {
                return (200, [:], original.envelope)
            }
            return (404, [:], Data())
        }

        let client = makeMockClient()
        let base409 = URL(string: "https://\(suite409).coreperf.mock.local")!
        _ = try await client.createClip(
            clientClipId: clipID,
            content: content,
            contextComment: nil,
            baseURL: base409,
            token: "tok",
            fallbackCreatedAt: now,
            original: original
        )
        let calls409 = CorePerfMockURLProtocol.recordedCalls(suiteID: suite409)
        #expect(calls409.filter { $0.method == "GET" && $0.url.path == "/api/attachments/\(attachmentID)" }.count == 1)
        let fileGets409 = calls409.filter { $0.method == "GET" && $0.url.path == "/file/attachments/\(attachmentID)" }
        #expect(fileGets409.count == 1)
        #expect(fileGets409.first?.rangeHeader == nil)

        // 2) Corrupt 206 prefix on brand-new 200 POST must fail with invalidServerResponse.
        let suiteCorrupt = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteCorrupt) }
        CorePerfMockURLProtocol.register(suiteID: suiteCorrupt) { req, _ in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if method == "POST", path == "/api/memos" {
                let dto = MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE")
                return (200, [:], try! JSONEncoder().encode(dto))
            }
            if method == "POST", path == "/api/attachments" {
                let meta: [String: String] = [
                    "name": "attachments/\(attachmentID)",
                    "memo": "memos/\(clipID)",
                    "type": "application/octet-stream",
                    "filename": original.storedFilename,
                    "size": String(original.envelope.count)
                ]
                return (200, [:], try! JSONEncoder().encode(meta))
            }
            if method == "GET", path == "/file/attachments/\(attachmentID)" {
                return (206, [:], Data("corrupted-header-bytes".utf8))
            }
            return (404, [:], Data())
        }

        let baseCorrupt = URL(string: "https://\(suiteCorrupt).coreperf.mock.local")!
        await #expect(throws: RewindError.invalidServerResponse) {
            _ = try await client.createClip(
                clientClipId: clipID,
                content: content,
                contextComment: nil,
                baseURL: baseCorrupt,
                token: "tok",
                fallbackCreatedAt: now,
                original: original
            )
        }
    }

    // MARK: - Deliverable 1: Full Atomic Read-Only Library Snapshot Cache (library_cache.json)

    @Test("LibraryCache persists all >72h snippets and places at 0600, serves list/search/places/tensions with 0 WAN calls, honors fresh:true, and never resurrects deletes")
    func librarySnapshotCacheServesReadsHonorsFreshAndPreventsDeleteResurrection() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC
        let oldDate = now.addingTimeInterval(-14 * 24 * 3600) // 14 days old (> 72h!)
        let recentDate = now.addingTimeInterval(-2 * 3600)
        let placeRef = try #require(PlaceRef(tag: "project/helios"))

        let serverMemos = OSAllocatedUnfairLock<[MemoWireDTO]>(initialState: [
            MemoWireDTO(
                name: "memos/\(placeRef.memoID)",
                content: MemosWireFormat.formatPlaceMemo(PlaceRecord(ref: placeRef, title: "Helios")),
                createTime: iso(oldDate)
            ),
            MemoWireDTO(
                name: "memos/rw-old-active",
                content: "#rewind/ready #source/claude #project/helios #role/claim\n\n> **Title:** Ancient Claim\n> **Source:** [Claude](https://claude.ai/chat/old1) · \(iso(oldDate))\n\nOlder than 72h active body.",
                createTime: iso(oldDate)
            ),
            MemoWireDTO(
                name: "memos/rw-old-archived",
                content: "#rewind/synthesized #source/web #project/helios\n\n> **Title:** Ancient Archived\n> **Source:** [Web](https://example.com/old2) · \(iso(oldDate))\n\nOlder than 72h archived body.",
                createTime: iso(oldDate)
            ),
            MemoWireDTO(
                name: "memos/rw-recent-1",
                content: "#rewind/ready #source/antigravity #role/question\n\n> **Title:** Open Question\n> **Source:** [AGY](conversation://conv-1) · \(iso(recentDate))\n\nRecent active body.",
                createTime: iso(recentDate)
            )
        ])
        let scanCount = OSAllocatedUnfairLock(initialState: 0)

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET", path == "/api/memos" {
                scanCount.withLock { $0 += 1 }
                let list = serverMemos.withLock { $0 }
                return (200, [:], try! JSONEncoder().encode(["memos": list]))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/rw-old-active" {
                serverMemos.withLock { $0.removeAll { $0.name == "memos/rw-old-active" } }
                return (200, [:], Data("{}".utf8))
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "secret-cache-token-must-never-appear-on-disk",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())

        // 1) Cold read populates 0600 library_cache.json with ALL memos (>72h active, archived, places)
        //    without touching hot_cache.json and without writing plaintext token!
        let initial = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(initial.resolution == .online)
        #expect(Set(initial.snippets.map(\.id)) == ["rw-old-active", "rw-old-archived", "rw-recent-1"])
        #expect(scanCount.withLock { $0 } == 1)
        #expect(!FileManager.default.fileExists(atPath: paths.hotCacheFileURL.path))

        var st = stat()
        #expect(lstat(paths.libraryCacheFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        let rawCacheText = try String(contentsOf: paths.libraryCacheFileURL, encoding: .utf8)
        #expect(!rawCacheText.contains("secret-cache-token-must-never-appear-on-disk"))

        // 2) Subsequent reads across NEW repository instances (simulating separate CLI invocations!)
        //    for list (>72h), search, place list, and tensions MUST hit library_cache.json with 0 WAN calls!
        let cliRepo2 = SnippetRepository(paths: paths, environment: env, client: makeMockClient())
        let cachedList = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(Set(cachedList.snippets.map(\.id)) == ["rw-old-active", "rw-old-archived", "rw-recent-1"])

        let cachedSearch = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all, searchText: "Ancient"), now: now)
        #expect(Set(cachedSearch.snippets.map(\.id)) == ["rw-old-active", "rw-old-archived"])

        let cachedPlaces = try await cliRepo2.listPlaces(includeArchived: false, fresh: false)
        #expect(cachedPlaces.places.map(\.ref) == [placeRef])

        let cachedTensions = try await cliRepo2.listKnowledgeTensions(place: nil, windowHours: nil, kinds: nil, fresh: false, now: now)
        #expect(cachedTensions.tensions.contains { $0.kind == .unsupportedClaim && $0.primaryClipID == "rw-old-active" })
        #expect(scanCount.withLock { $0 } == 1, "All 4 read operations must be served from library_cache.json with 0 network scans")

        // 3) Live outbox entries are overlaid on cached reads immediately!
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(
            clientClipId: "rw-outbox-live",
            memoContent: "#rewind/pending #source/macos\n\nLive pending overlay",
            commentContent: nil,
            createdAt: now
        ))
        let withOutbox = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(withOutbox.snippets.contains { $0.id == "rw-outbox-live" && $0.dataOrigin == .offlinePending })
        #expect(scanCount.withLock { $0 } == 1)

        // 4) Explicit fresh: true forces remote sync & atomic replacement!
        serverMemos.withLock { list in
            list.append(MemoWireDTO(
                name: "memos/rw-remote-new",
                content: "#rewind/ready #source/web\n\n> **Title:** Fresh Arrival\n\nArrived on server.",
                createTime: iso(now)
            ))
        }
        let refreshed = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all, fresh: true), now: now)
        #expect(refreshed.snippets.contains { $0.id == "rw-remote-new" })
        #expect(scanCount.withLock { $0 } == 2)

        // 5) Deleting a snippet removes it immediately and marks cache stale (zero delete resurrection even if server goes offline!).
        _ = try await cliRepo2.deleteSnippet(id: "rw-old-active")
        CorePerfMockURLProtocol.unregister(suiteID: suiteID)
        let afterDeleteOffline = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        if case .offlineFallback = afterDeleteOffline.resolution {
            #expect(!afterDeleteOffline.snippets.contains { $0.id == "rw-old-active" })
            #expect(afterDeleteOffline.snippets.contains { $0.id == "rw-old-archived" })
        } else {
            Issue.record("Expected offlineFallback after delete invalidated cache while offline, got \(afterDeleteOffline.resolution)")
        }

        // 6) QA isolation: missing token fails closed and never reads library_cache.json!
        let qaNoTokenEnv = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let qaRepo = SnippetRepository(paths: paths, environment: qaNoTokenEnv, client: makeMockClient())
        await #expect(throws: RewindError.missingCredentials) {
            _ = try await qaRepo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        }
    }

    // MARK: - Deliverable 3 (Core): Credential Generation File

    @Test("KeychainTokenStore credential generation file writes atomically at 0600 and changes on every bump")
    func credentialGenerationFileBumpsAtomically() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"))

        #expect(KeychainTokenStore.readCredentialGeneration(at: paths.credentialGenerationFileURL) == nil)
        try KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        let firstGen = try #require(KeychainTokenStore.readCredentialGeneration(at: paths.credentialGenerationFileURL))
        var st = stat()
        #expect(lstat(paths.credentialGenerationFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        try KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        let secondGen = try #require(KeychainTokenStore.readCredentialGeneration(at: paths.credentialGenerationFileURL))
        #expect(firstGen != secondGen)
    }

    @Test("createSnippet and updateSnippetMetadata invalidate fresh library_cache.json written mid-flight")
    func postWriteInvalidationMarksMidFlightFreshCacheStale() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"))
        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let isoNow = MemosWireFormat.formatISO8601UTC(now)
        let baseURL = URL(string: "https://\(suiteID).coreperf.mock.local")!
        let token = "post-write-token"
        let libraryCache = LibraryCache(fileURL: paths.libraryCacheFileURL)

        let existingMemo = MemoWireDTO(
            name: "memos/rw-existing",
            content: "#rewind/ready #source/macos\n> **Title:** Before Update\n> **Source:** [Local](https://example.com) · \(isoNow)\n\nOriginal body",
            createTime: isoNow
        )
        let staleRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: existingMemo.name,
            rawContent: existingMemo.content,
            createdAt: now,
            dataOrigin: .remote
        ))
        let serverMemos = OSAllocatedUnfairLock<[String: MemoWireDTO]>(initialState: ["rw-existing": existingMemo])
        let listCalls = OSAllocatedUnfairLock(initialState: 0)

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, body in
            let path = req.url?.path ?? ""
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            if req.httpMethod == "GET", path == "/api/memos" {
                listCalls.withLock { $0 += 1 }
                let all = serverMemos.withLock { Array($0.values) }
                return (200, [:], try! encoder.encode(["memos": all]))
            }
            if req.httpMethod == "POST", path == "/api/memos" {
                // Simulate a concurrent reader populating a fresh pre-create library_cache.json mid-flight.
                try? libraryCache.save(snippets: [staleRecord], places: [], baseURL: baseURL, token: token)
                let memoId = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-created"
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let content = json["content"] as? String ?? ""
                let dto = MemoWireDTO(name: "memos/\(memoId)", content: content, createTime: isoNow)
                serverMemos.withLock { $0[memoId] = dto }
                return (200, [:], try! encoder.encode(dto))
            }
            if req.httpMethod == "GET", path == "/api/memos/rw-existing" {
                let dto = serverMemos.withLock { $0["rw-existing"]! }
                return (200, [:], try! encoder.encode(dto))
            }
            if req.httpMethod == "GET", path == "/api/memos/rw-existing/comments" {
                return (200, [:], Data(#"{"memos":[]}"#.utf8))
            }
            if req.httpMethod == "PATCH", path == "/api/memos/rw-existing" {
                // Simulate a concurrent reader populating a fresh pre-update library_cache.json mid-flight.
                try? libraryCache.save(snippets: [staleRecord], places: [], baseURL: baseURL, token: token)
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let content = json["content"] as? String ?? ""
                let dto = MemoWireDTO(name: "memos/rw-existing", content: content, createTime: isoNow)
                serverMemos.withLock { $0["rw-existing"] = dto }
                return (200, [:], try! encoder.encode(dto))
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: token,
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())

        // 1) createSnippet: concurrent reader wrote fresh pre-create cache mid-flight -> MUST be stale after create!
        let created = try await repo.createSnippet(
            SnippetCreateInput(text: "Brand new body", title: "Created Clip"),
            now: now
        )
        #expect(libraryCache.load()?.isStale == true, "createSnippet must mark library_cache.json stale after remote write")
        let afterCreate = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(afterCreate.snippets.contains { $0.id == created.id })
        #expect(listCalls.withLock { $0 } == 1)

        // 2) updateSnippetMetadata: concurrent reader wrote fresh pre-update cache mid-flight -> MUST be stale after update!
        _ = try await repo.updateSnippetMetadata(
            id: "rw-existing",
            patch: SnippetMetadataPatch(title: "After Update"),
            now: now
        )
        #expect(libraryCache.load()?.isStale == true, "updateSnippetMetadata must mark library_cache.json stale after remote write")
        let afterUpdate = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(afterUpdate.snippets.first(where: { $0.id == "rw-existing" })?.title == "After Update")
        #expect(listCalls.withLock { $0 } == 2)
    }
}
