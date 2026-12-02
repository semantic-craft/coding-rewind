// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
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

        let fromTrailingSlashLower = try #require(AntigravityConversationID(sourceURL: "\(expectedBacklink)/"))
        #expect(fromTrailingSlashLower == fromUpperRaw)
        #expect(fromTrailingSlashLower.backlink == expectedBacklink)

        let fromTrailingSlashUpper = try #require(AntigravityConversationID(sourceURL: "CONVERSATION://\(upperUUID)/"))
        #expect(fromTrailingSlashUpper == fromUpperRaw)

        for invalidSourceURL in [
            "https://example.com/c/\(lowerUUID)",
            "https://127.0.0.1:49807/c/\(lowerUUID)",
            "dsh-session://\(lowerUUID)",
            "conversation://not-a-uuid",
            "conversation://\(lowerUUID)/extra",
            "conversation://\(lowerUUID)/extra/",
            "conversation://\(lowerUUID)//",
            "conversation:///\(lowerUUID)",
            "conversation://",
            "conversation:///",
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

    @Test("AntigravityCaptureContext rejects symlinked transcript, symlinked parent dir, hardlinked file, and FIFO")
    func rejectUnsafeTranscriptFilesAndSymlinks() async throws {
        let root = try makeTempDir("unsafe-transcript")
        defer { try? FileManager.default.removeItem(at: root) }

        let externalDir = root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let externalFile = externalDir.appendingPathComponent("secret.jsonl")
        let validLines = [
            #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Secret prompt"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Secret reply text."}"#
        ].joined(separator: "\n") + "\n"
        try AtomicFile.writeUTF8(validLines, to: externalFile)

        let resolver = AntigravityCaptureContext(homeDirectory: root)

        let symlinkUUID = "11111111-2222-3333-4444-555555555555"
        let symlinkConvID = try #require(AntigravityConversationID(conversationID: symlinkUUID))
        let symlinkLogsDir = root.appendingPathComponent(
            ".gemini/antigravity/brain/\(symlinkUUID)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: symlinkLogsDir, withIntermediateDirectories: true)
        let symlinkTranscript = symlinkLogsDir.appendingPathComponent("transcript.jsonl")
        try FileManager.default.createSymbolicLink(at: symlinkTranscript, withDestinationURL: externalFile)
        #expect(
            await resolver.resolve(
                conversationID: symlinkConvID,
                selectedText: "Secret reply text.",
                sessionTitle: "Symlink File"
            ) == nil
        )

        let symlinkDirUUID = "22222222-2222-3333-4444-555555555555"
        let symlinkDirConvID = try #require(AntigravityConversationID(conversationID: symlinkDirUUID))
        let externalLogs = externalDir.appendingPathComponent("ext-logs", isDirectory: true)
        try FileManager.default.createDirectory(at: externalLogs, withIntermediateDirectories: true)
        try AtomicFile.writeUTF8(validLines, to: externalLogs.appendingPathComponent("transcript.jsonl"))
        let sysGenDir = root.appendingPathComponent(
            ".gemini/antigravity/brain/\(symlinkDirUUID)/.system_generated",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: sysGenDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: sysGenDir.appendingPathComponent("logs"),
            withDestinationURL: externalLogs
        )
        #expect(
            await resolver.resolve(
                conversationID: symlinkDirConvID,
                selectedText: "Secret reply text.",
                sessionTitle: "Symlink Dir"
            ) == nil
        )

        let hardlinkUUID = "33333333-2222-3333-4444-555555555555"
        let hardlinkConvID = try #require(AntigravityConversationID(conversationID: hardlinkUUID))
        let hardlinkLogsDir = root.appendingPathComponent(
            ".gemini/antigravity/brain/\(hardlinkUUID)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: hardlinkLogsDir, withIntermediateDirectories: true)
        let hardlinkTranscript = hardlinkLogsDir.appendingPathComponent("transcript.jsonl")
        try FileManager.default.linkItem(at: externalFile, to: hardlinkTranscript)
        #expect(
            await resolver.resolve(
                conversationID: hardlinkConvID,
                selectedText: "Secret reply text.",
                sessionTitle: "Hardlink"
            ) == nil
        )

        let fifoUUID = "44444444-2222-3333-4444-555555555555"
        let fifoConvID = try #require(AntigravityConversationID(conversationID: fifoUUID))
        let fifoLogsDir = root.appendingPathComponent(
            ".gemini/antigravity/brain/\(fifoUUID)/.system_generated/logs",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: fifoLogsDir, withIntermediateDirectories: true)
        let fifoPath = fifoLogsDir.appendingPathComponent("transcript.jsonl").path
        #expect(mkfifo(fifoPath, 0o600) == 0)
        #expect(
            await resolver.resolve(
                conversationID: fifoConvID,
                selectedText: "Secret reply text.",
                sessionTitle: "FIFO"
            ) == nil
        )
    }

    @Test("AntigravityCaptureContext resolves shared step_index, rendered Markdown, multi-paragraph, and host-truncated replies")
    func resolveMultiCandidateMarkdownMultiParagraphAndTruncated() async throws {
        let root = try makeTempDir("resolve-s2")
        defer { try? FileManager.default.removeItem(at: root) }
        let resolver = AntigravityCaptureContext(homeDirectory: root)

        let sharedUserAssistantUUID = "55555555-6666-7777-8888-999999999991"
        let sharedUserAssistantID = try #require(AntigravityConversationID(conversationID: sharedUserAssistantUUID))
        let sharedUserAssistantTranscript = root
            .appendingPathComponent(".gemini/antigravity/brain/\(sharedUserAssistantUUID)/.system_generated/logs/transcript.jsonl")
        try AtomicFile.writeUTF8(
            [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":1,"content":"Earlier prompt"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":2,"content":"Shared reply text."}"#,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":4,"content":"Step four user prompt"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Shared reply text."}"#
            ].joined(separator: "\n") + "\n",
            to: sharedUserAssistantTranscript
        )
        let resolvedUserAssistant = try #require(
            await resolver.resolve(
                conversationID: sharedUserAssistantID,
                selectedText: "Shared reply text.",
                sessionTitle: "Shared User+Assistant",
                preferredStepIndex: 4,
                preferredRole: nil
            )
        )
        #expect(resolvedUserAssistant.prompt == "Step four user prompt")
        #expect(resolvedUserAssistant.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant))

        let sharedAssistantsUUID = "55555555-6666-7777-8888-999999999992"
        let sharedAssistantsID = try #require(AntigravityConversationID(conversationID: sharedAssistantsUUID))
        let sharedAssistantsTranscript = root
            .appendingPathComponent(".gemini/antigravity/brain/\(sharedAssistantsUUID)/.system_generated/logs/transcript.jsonl")
        try AtomicFile.writeUTF8(
            [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"Retry question"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Preliminary note before tool call."}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Final answer on step four."}"#
            ].joined(separator: "\n") + "\n",
            to: sharedAssistantsTranscript
        )
        let resolvedSecondAssistant = try #require(
            await resolver.resolve(
                conversationID: sharedAssistantsID,
                selectedText: "Final answer on step four.",
                sessionTitle: "Two Assistants Same Step",
                preferredStepIndex: 4,
                preferredRole: .assistant
            )
        )
        #expect(resolvedSecondAssistant.prompt == "Retry question")
        #expect(resolvedSecondAssistant.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 0, role: .assistant))
        #expect(resolvedSecondAssistant.recentTurns.last?.text == "Final answer on step four.")

        let markdownUUID = "55555555-6666-7777-8888-999999999993"
        let markdownID = try #require(AntigravityConversationID(conversationID: markdownUUID))
        let markdownTranscript = root
            .appendingPathComponent(".gemini/antigravity/brain/\(markdownUUID)/.system_generated/logs/transcript.jsonl")
        try AtomicFile.writeUTF8(
            [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"First retry question"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Use **exponential backoff** with `jitter`."}"#,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"Second retry question"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Use **exponential backoff** with `jitter`."}"#
            ].joined(separator: "\n") + "\n",
            to: markdownTranscript
        )
        let resolvedMarkdown = try #require(
            await resolver.resolve(
                conversationID: markdownID,
                selectedText: "Use exponential backoff with jitter.",
                sessionTitle: "Duplicate Markdown",
                preferredStepIndex: 4,
                preferredRole: .assistant
            )
        )
        #expect(resolvedMarkdown.prompt == "Second retry question")
        #expect(resolvedMarkdown.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant))

        let multiParaUUID = "55555555-6666-7777-8888-999999999994"
        let multiParaID = try #require(AntigravityConversationID(conversationID: multiParaUUID))
        let multiParaTranscript = root
            .appendingPathComponent(".gemini/antigravity/brain/\(multiParaUUID)/.system_generated/logs/transcript.jsonl")
        try AtomicFile.writeUTF8(
            [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Explain layout"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":2,"content":"Paragraph one.\n\nParagraph two."}"#,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"Explain again"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":5,"content":"**Paragraph one.**\n\nParagraph two."}"#
            ].joined(separator: "\n") + "\n",
            to: multiParaTranscript
        )
        let resolvedMultiPara = try #require(
            await resolver.resolve(
                conversationID: multiParaID,
                selectedText: "Paragraph one.\nParagraph two.",
                sessionTitle: "Multi Paragraph",
                preferredStepIndex: 2,
                preferredRole: .assistant
            )
        )
        #expect(resolvedMultiPara.prompt == "Explain layout")
        #expect(resolvedMultiPara.messageAnchor == MessageAnchor(stepIndex: 2, turnIndex: 0, role: .assistant))

        let resolvedMarkdownMultiPara = try #require(
            await resolver.resolve(
                conversationID: multiParaID,
                selectedText: "Paragraph one.\nParagraph two.",
                sessionTitle: "Markdown Multi Paragraph",
                preferredStepIndex: 5,
                preferredRole: .assistant
            )
        )
        #expect(resolvedMarkdownMultiPara.prompt == "Explain again")
        #expect(resolvedMarkdownMultiPara.messageAnchor == MessageAnchor(stepIndex: 5, turnIndex: 1, role: .assistant))

        let truncatedUUID = "55555555-6666-7777-8888-999999999995"
        let truncatedID = try #require(AntigravityConversationID(conversationID: truncatedUUID))
        let truncatedTranscript = root
            .appendingPathComponent(".gemini/antigravity/brain/\(truncatedUUID)/.system_generated/logs/transcript.jsonl")
        try AtomicFile.writeUTF8(
            [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Give full checklist"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":6,"truncated_fields":["content"],"content":"First step is to enable **exponential backoff** and bound retries..."}"#
            ].joined(separator: "\n") + "\n",
            to: truncatedTranscript
        )
        let fullDOMReply = "First step is to enable exponential backoff and bound retries across every caller.\nSecond step is to add jitter and circuit breaking."
        let resolvedTruncated = try #require(
            await resolver.resolve(
                conversationID: truncatedID,
                selectedText: fullDOMReply,
                sessionTitle: "Truncated Reply",
                preferredStepIndex: 6,
                preferredRole: .assistant
            )
        )
        #expect(resolvedTruncated.prompt == "Give full checklist")
        #expect(resolvedTruncated.messageAnchor == MessageAnchor(stepIndex: 6, turnIndex: 0, role: .assistant))

        let unrelatedOnTruncated = await resolver.resolve(
            conversationID: truncatedID,
            selectedText: "Completely unrelated DOM paragraph that never appeared in the truncated message.",
            sessionTitle: "Truncated Reply",
            preferredStepIndex: 6,
            preferredRole: .assistant
        )
        #expect(unrelatedOnTruncated == nil)
    }

    @Test("SnippetRepository.createSnippet merges partial explicit anchor with context and resolves mismatched fallback step")
    func repositoryCreateSnippetMergesMessageAnchorConsistently() async throws {
        let dir = try makeTempDir("repo-anchor-merge")
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_763_400_200)
        let uuid = "66666666-7777-8888-9999-aaaaaaaaaaaa"
        let context = CaptureContext(
            sessionTitle: "Anchor Merge Chat",
            sessionID: uuid,
            lead: .sessionOpening("Opening"),
            prompt: "Follow-up",
            recentTurns: [
                ConversationTurn(role: "User", text: "Follow-up"),
                ConversationTurn(role: "Assistant", text: "Unique answer")
            ],
            messageAnchor: MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant)
        )

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let repo = SnippetRepository(
            paths: paths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            client: makeClient()
        )

        let partialExplicit = try await repo.createSnippet(
            SnippetCreateInput(
                text: "Unique answer",
                sourcePlatform: "antigravity",
                sourceTitle: "Anchor Merge Chat",
                sourceURL: "conversation://\(uuid)",
                messageAnchor: MessageAnchor(role: .assistant),
                conversationContext: context
            ),
            now: now
        )
        #expect(partialExplicit.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant))

        let mismatchedExplicit = try await repo.createSnippet(
            SnippetCreateInput(
                text: "Unique answer",
                sourcePlatform: "antigravity",
                sourceTitle: "Anchor Merge Chat",
                sourceURL: "conversation://\(uuid)",
                messageAnchor: MessageAnchor(stepIndex: 999, turnIndex: 7, role: .user),
                conversationContext: context
            ),
            now: now.addingTimeInterval(5)
        )
        #expect(mismatchedExplicit.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant))

        let entries = OfflineOutbox(fileURL: paths.outboxFileURL).loadEntries()
        #expect(entries.count == 2)
        for entry in entries {
            #expect(entry.memoContent.contains("<!-- rewind-anchor:step=4;turn=1;role=assistant -->"))
        }
    }
}
