// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Foundation
import os
import Testing

private struct AGContextAlignmentProtocolBox<T>: @unchecked Sendable {
    let value: T
}

private final class AGContextAlignmentMockURLProtocol: URLProtocol {
    typealias AsyncHandler = @Sendable (URLRequest, Data) async throws -> (Int, Data)

    private static let handlers = OSAllocatedUnfairLock<[String: AsyncHandler]>(initialState: [:])

    static func register(suiteID: String, handler: @escaping AsyncHandler) {
        handlers.withLock { $0[suiteID] = handler }
    }

    static func unregister(suiteID: String) {
        _ = handlers.withLock { $0.removeValue(forKey: suiteID) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".agctx-align.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".agctx-align.mock.local", with: "")
        guard let handler = Self.handlers.withLock({ $0[suiteID] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        let bodyData = Self.readBody(from: req)
        let protoBox = AGContextAlignmentProtocolBox(value: self)
        Task.detached {
            let proto = protoBox.value
            do {
                let (statusCode, data) = try await handler(req, bodyData)
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                ) else {
                    proto.client?.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
                    return
                }
                proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                proto.client?.urlProtocol(proto, didLoad: data)
                proto.client?.urlProtocolDidFinishLoading(proto)
            } catch {
                proto.client?.urlProtocol(proto, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buf, maxLength: buf.count)
            if count <= 0 { break }
            out.append(buf, count: count)
        }
        return out
    }
}

@Suite("Antigravity Context Alignment Suite")
struct AntigravityContextAlignmentTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-agctx-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeClient() -> MemosClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [AGContextAlignmentMockURLProtocol.self]
        return MemosClient(session: URLSession(configuration: cfg))
    }

    private func firstLineTokens(_ content: String) -> [Substring] {
        let firstLine = content.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return firstLine.split(separator: " ")
    }

    @Test("AntigravityConversationID parses raw UUID and conversation sourceURL while rejecting invalid inputs")
    func conversationIDInitializers() throws {
        let upperUUID = "A216AC8B-30FC-4662-B3A6-949AEE033024"
        let lowerUUID = "a216ac8b-30fc-4662-b3a6-949aee033024"
        let expectedBacklink = "conversation://\(lowerUUID)"

        let fromUpperRaw = try #require(AntigravityConversationID(conversationID: upperUUID))
        #expect(fromUpperRaw.rawValue == lowerUUID)
        #expect(fromUpperRaw.backlink == expectedBacklink)

        let fromLowerRaw = try #require(AntigravityConversationID(conversationID: lowerUUID))
        #expect(fromLowerRaw == fromUpperRaw)

        for invalidRaw in [
            "",
            "not-a-uuid",
            "conversation://\(lowerUUID)",
            "\(lowerUUID)/extra"
        ] {
            #expect(AntigravityConversationID(conversationID: invalidRaw) == nil)
        }

        let fromUpperURL = try #require(AntigravityConversationID(sourceURL: "conversation://\(upperUUID)"))
        #expect(fromUpperURL == fromUpperRaw)
        #expect(fromUpperURL.rawValue == lowerUUID)
        #expect(fromUpperURL.backlink == expectedBacklink)

        let fromLowerURL = try #require(AntigravityConversationID(sourceURL: expectedBacklink))
        #expect(fromLowerURL == fromUpperRaw)

        for invalidSourceURL in [
            "https://example.com/c/\(lowerUUID)",
            "https://127.0.0.1:49807/c/\(lowerUUID)",
            "dsh-session://\(lowerUUID)",
            "conversation://not-a-uuid",
            "conversation://",
            ""
        ] {
            #expect(AntigravityConversationID(sourceURL: invalidSourceURL) == nil)
        }
    }

    @Test("AntigravityCaptureContext.resolve disambiguates duplicate replies with preferredStepIndex and falls back to uniqueSubstring")
    func resolvePreferredStepIndexAndFallback() async throws {
        let root = try makeTempDir("resolve-step")
        defer { try? FileManager.default.removeItem(at: root) }

        let uuid = "b216ac8b-30fc-4662-b3a6-949aee033024"
        let conversationID = try #require(AntigravityConversationID(conversationID: uuid))
        let transcriptURL = root
            .appendingPathComponent(".gemini/antigravity/brain/\(uuid)/.system_generated/logs/transcript.jsonl")
        let lines = [
            #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":2,"content":"First question"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":3,"content":"Retry with backoff."}"#,
            #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":8,"content":"Second question"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":9,"content":"Retry with backoff."}"#,
            #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":10,"content":"Third question"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":11,"content":"Unique final answer."}"#
        ]
        try AtomicFile.writeUTF8(lines.joined(separator: "\n") + "\n", to: transcriptURL)

        let resolver = AntigravityCaptureContext(homeDirectory: root)

        let ambiguous = await resolver.resolve(
            conversationID: conversationID,
            selectedText: "Retry with backoff.",
            sessionTitle: "Chat"
        )
        #expect(ambiguous == nil)

        let anchoredStep9 = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Retry with backoff.",
                sessionTitle: "Chat",
                preferredStepIndex: 9,
                preferredRole: .assistant
            )
        )
        #expect(anchoredStep9.prompt == "Second question")
        #expect(anchoredStep9.recentTurns.map(\.text).contains("Second question"))
        #expect(!anchoredStep9.recentTurns.map(\.text).contains("Third question"))
        #expect(anchoredStep9.messageAnchor?.stepIndex == 9)
        #expect(anchoredStep9.messageAnchor?.role == .assistant)
        let formattedStep9 = anchoredStep9.formattedCommentMarkdown()
        #expect(formattedStep9.hasPrefix(MemosWireFormat.contextCommentMarker))
        #expect(formattedStep9.contains("Second question"))
        #expect(formattedStep9.contains("Step Index: 9"))

        let anchoredStep3 = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Retry with backoff.",
                sessionTitle: "Chat",
                preferredStepIndex: 3,
                preferredRole: .assistant
            )
        )
        #expect(anchoredStep3.prompt == "First question")
        #expect(anchoredStep3.recentTurns.map(\.text) == ["First question", "Retry with backoff."])
        #expect(anchoredStep3.messageAnchor?.stepIndex == 3)

        let fallbackWhenNil = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Unique final answer.",
                sessionTitle: "Chat"
            )
        )
        #expect(fallbackWhenNil.prompt == "Third question")
        #expect(fallbackWhenNil.messageAnchor?.stepIndex == 11)

        let fallbackWhenAbsentStep = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Unique final answer.",
                sessionTitle: "Chat",
                preferredStepIndex: 999,
                preferredRole: .assistant
            )
        )
        #expect(fallbackWhenAbsentStep.prompt == "Third question")
        #expect(fallbackWhenAbsentStep.messageAnchor?.stepIndex == 11)
    }

    @Test("MemosWireFormat.formatAgentCreatedContent includes #rewind/has-ctx only for pending clips with context")
    func formatAgentCreatedContentHasContextRules() throws {
        let now = Date(timeIntervalSince1970: 1_763_400_000)
        let sourceURL = "conversation://c216ac8b-30fc-4662-b3a6-949aee033024"

        let pendingWithCtx = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: "Retry with backoff.",
            sourcePlatform: "antigravity",
            sourceTitle: "Chat",
            sourceURL: sourceURL,
            capturedAt: now,
            hasContext: true
        )
        let pendingWithCtxTokens = firstLineTokens(pendingWithCtx)
        #expect(pendingWithCtxTokens.contains("#rewind/pending"))
        #expect(pendingWithCtxTokens.contains("#rewind/has-ctx"))
        #expect(pendingWithCtxTokens.contains("#source/antigravity"))
        #expect(pendingWithCtx.hasSuffix("\n\nRetry with backoff."))

        let pendingWithoutCtx = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: "Retry with backoff.",
            sourcePlatform: "antigravity",
            sourceTitle: "Chat",
            sourceURL: sourceURL,
            capturedAt: now,
            hasContext: false
        )
        let pendingWithoutCtxTokens = firstLineTokens(pendingWithoutCtx)
        #expect(pendingWithoutCtxTokens.contains("#rewind/pending"))
        #expect(!pendingWithoutCtxTokens.contains("#rewind/has-ctx"))

        let readyWithCtx = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: "Retry with backoff.",
            sourcePlatform: "antigravity",
            sourceTitle: "Chat",
            sourceURL: sourceURL,
            capturedAt: now,
            title: "Custom",
            hasContext: true
        )
        let readyWithCtxTokens = firstLineTokens(readyWithCtx)
        #expect(readyWithCtxTokens.contains("#rewind/ready"))
        #expect(!readyWithCtxTokens.contains("#rewind/has-ctx"))
        #expect(!readyWithCtxTokens.contains("#rewind/pending"))
    }

    @Test("SnippetRepository.createSnippet attaches conversationContext in online Memos mode and offline outbox mode")
    func repositoryCreateSnippetWithConversationContext() async throws {
        let dir = try makeTempDir("repo-ctx")
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_763_400_100)
        let uuid = "d216ac8b-30fc-4662-b3a6-949aee033024"
        let context = CaptureContext(
            sessionTitle: "My Chat",
            sessionID: uuid,
            lead: .sessionOpening("First question"),
            prompt: "Second question",
            recentTurns: [
                ConversationTurn(role: "User", text: "Second question"),
                ConversationTurn(role: "Assistant", text: "Retry with backoff.")
            ],
            messageAnchor: MessageAnchor(stepIndex: 9, turnIndex: 1, role: .assistant)
        )

        let suiteID = UUID().uuidString.lowercased()
        defer { AGContextAlignmentMockURLProtocol.unregister(suiteID: suiteID) }

        struct RecordedState: Sendable {
            var memoContents: [String: String] = [:]
            var commentPayloads: [(memoID: String, commentID: String, content: String)] = []
        }
        let recorded = OSAllocatedUnfairLock<RecordedState>(initialState: RecordedState())
        let isoNow = MemosWireFormat.formatISO8601UTC(now)

        AGContextAlignmentMockURLProtocol.register(suiteID: suiteID) { req, body in
            guard req.value(forHTTPHeaderField: "Authorization") == "Bearer qa-ctx-token",
                  let url = req.url,
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return (401, Data())
            }
            let method = req.httpMethod ?? "GET"
            let path = comps.path
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]

            if method == "POST" && path == "/api/memos" {
                let mid = comps.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-gen"
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                recorded.withLock { $0.memoContents[mid] = content }
                let dto = MemoWireDTO(name: "memos/\(mid)", content: content, createTime: isoNow, visibility: "PRIVATE")
                return (200, (try? enc.encode(dto)) ?? Data())
            }

            if method == "POST" && path.hasPrefix("/api/memos/") && path.hasSuffix("/comments") {
                let mid = path
                    .replacingOccurrences(of: "/api/memos/", with: "")
                    .replacingOccurrences(of: "/comments", with: "")
                let cid = comps.queryItems?.first(where: { $0.name == "commentId" })?.value ?? ""
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                recorded.withLock { $0.commentPayloads.append((memoID: mid, commentID: cid, content: content)) }
                let dto = MemoWireDTO(name: "memos/\(cid)", content: content, createTime: isoNow, visibility: "PRIVATE")
                return (200, (try? enc.encode(dto)) ?? Data())
            }

            return (404, Data())
        }

        let onlinePaths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("OnlineData", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("OnlineConfig", isDirectory: true)
        )
        let baseURLString = "https://\(suiteID).agctx-align.mock.local"
        let onlineRepo = SnippetRepository(
            paths: onlinePaths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: baseURLString,
                StoragePaths.memosTokenEnvironmentKey: "qa-ctx-token",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            client: makeClient()
        )

        var onlineInput = SnippetCreateInput(
            text: "Retry with backoff.",
            sourcePlatform: "antigravity",
            sourceTitle: "My Chat",
            sourceURL: "conversation://\(uuid)",
            messageAnchor: MessageAnchor(stepIndex: 9, role: .assistant),
            conversationContext: context
        )
        #expect(onlineInput.conversationContext == context)

        let createdOnline = try await onlineRepo.createSnippet(onlineInput, now: now)
        #expect(createdOnline.dataOrigin == .remote)
        #expect(createdOnline.status == .pending)
        #expect(createdOnline.conversationContext != nil)
        #expect(createdOnline.conversationContext?.prompt == "Second question")

        let onlineSnapshot = recorded.withLock { $0 }
        let postedMemo = try #require(onlineSnapshot.memoContents[createdOnline.id])
        let postedTokens = firstLineTokens(postedMemo)
        #expect(postedTokens.contains("#rewind/pending"))
        #expect(postedTokens.contains("#rewind/has-ctx"))
        #expect(postedTokens.contains("#source/antigravity"))
        #expect(postedMemo.hasSuffix("\n\nRetry with backoff."))

        let postedComment = try #require(onlineSnapshot.commentPayloads.first { $0.memoID == createdOnline.id })
        #expect(postedComment.commentID == "\(createdOnline.id)-ctx")
        #expect(postedComment.content.hasPrefix(MemosWireFormat.contextCommentMarker))
        #expect(postedComment.content.contains("Session Opening"))
        #expect(postedComment.content.contains("Second question"))

        onlineInput.title = "Custom"
        let createdReadyOnline = try await onlineRepo.createSnippet(onlineInput, now: now.addingTimeInterval(5))
        #expect(createdReadyOnline.status == .ready)
        #expect(createdReadyOnline.conversationContext != nil)
        let readySnapshot = recorded.withLock { $0 }
        let readyMemo = try #require(readySnapshot.memoContents[createdReadyOnline.id])
        let readyTokens = firstLineTokens(readyMemo)
        #expect(readyTokens.contains("#rewind/ready"))
        #expect(!readyTokens.contains("#rewind/has-ctx"))
        let readyComment = try #require(readySnapshot.commentPayloads.first { $0.memoID == createdReadyOnline.id })
        #expect(readyComment.content.hasPrefix(MemosWireFormat.contextCommentMarker))

        let offlinePaths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("OfflineData", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("OfflineConfig", isDirectory: true)
        )
        let offlineRepo = SnippetRepository(
            paths: offlinePaths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            client: makeClient()
        )
        let createdOffline = try await offlineRepo.createSnippet(
            SnippetCreateInput(
                text: "Retry with backoff.",
                sourcePlatform: "antigravity",
                sourceTitle: "Offline Chat",
                sourceURL: "conversation://\(uuid)",
                messageAnchor: MessageAnchor(stepIndex: 9, role: .assistant),
                conversationContext: context
            ),
            now: now.addingTimeInterval(10)
        )
        #expect(createdOffline.dataOrigin == .offlinePending)
        #expect(createdOffline.status == .pending)
        #expect(createdOffline.conversationContext != nil)

        let outboxEntry = try #require(OfflineOutbox(fileURL: offlinePaths.outboxFileURL).loadEntries().first)
        let offlineTokens = firstLineTokens(outboxEntry.memoContent)
        #expect(offlineTokens.contains("#rewind/pending"))
        #expect(offlineTokens.contains("#rewind/has-ctx"))
        #expect(offlineTokens.contains("#source/antigravity"))
        let offlineComment = try #require(outboxEntry.commentContent)
        #expect(offlineComment.hasPrefix(MemosWireFormat.contextCommentMarker))
        #expect(offlineComment.contains("Session Opening"))
        #expect(offlineComment.contains("Second question"))
    }
}
