// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Foundation
import os
import Testing

@Suite("CLI Antigravity Context Alignment Suite")
struct CLIAntigravityContextTests {
    private func firstLineTokens(_ content: String) -> [Substring] {
        let firstLine = content.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return firstLine.split(separator: " ")
    }

    private func writeTranscript(fakeHome: URL, uuid: String, lines: [String]) throws {
        let transcriptURL = fakeHome
            .appendingPathComponent(".gemini/antigravity/brain/\(uuid)/.system_generated/logs/transcript.jsonl")
        try AtomicFile.writeUTF8(lines.joined(separator: "\n") + "\n", to: transcriptURL)
    }

    @Test("CLIRunner create attaches Antigravity transcript context and anchor to offline outbox")
    func cliCreateResolvesTranscriptIntoOfflineOutbox() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let dataDir = dir.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let uuid = "e216ac8b-30fc-4662-b3a6-949aee033024"
        let verbatim = "Use exponential backoff with jitter."
        try writeTranscript(
            fakeHome: fakeHome,
            uuid: uuid,
            lines: [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Opening question on retry policy"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Use exponential backoff with jitter."}"#,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"How should we handle HTTP 429 retries?"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Use exponential backoff with jitter."}"#
            ]
        )

        let stdout = OutputCollector()
        let stderr = OutputCollector()
        let exitCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "My Chat",
                "--source-url", "conversation://\(uuid)",
                "--step-index", "4",
                "--role", "assistant",
                "--data-dir", dataDir.path,
                "--json"
            ],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { stdout.append($0) },
            writeStderr: { stderr.append($0) }
        )

        #expect(exitCode == 0, "\(stderr.value())")
        #expect(stderr.value().isEmpty)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(SnippetRecord.self, from: Data(stdout.value().utf8))
        #expect(record.status == .pending)
        #expect(record.sourcePlatform == "antigravity")
        #expect(record.sourceTitle == "My Chat")
        #expect(record.sourceURL == "conversation://\(uuid)")
        #expect(record.verbatimText == verbatim)
        #expect(record.messageAnchor?.stepIndex == 4)
        #expect(record.messageAnchor?.turnIndex == 1)
        #expect(record.messageAnchor?.role == .assistant)

        let paths = try StoragePaths(dataDirectoryURL: dataDir)
        let entry = try #require(OfflineOutbox(fileURL: paths.outboxFileURL).loadEntries().first)
        let tokens = firstLineTokens(entry.memoContent)
        #expect(tokens.contains("#source/antigravity"))
        #expect(tokens.contains("#rewind/pending"))
        #expect(tokens.contains("#rewind/has-ctx"))
        #expect(entry.memoContent.contains("<!-- rewind-anchor:step=4;turn=1;role=assistant -->"))
        #expect(entry.memoContent.hasSuffix("\n\n\(verbatim)"))

        let comment = try #require(entry.commentContent)
        #expect(comment.hasPrefix(MemosWireFormat.contextCommentMarker))
        #expect(comment.contains("Session Opening"))
        #expect(comment.contains("Opening question on retry policy"))
        #expect(comment.contains("How should we handle HTTP 429 retries?"))
        #expect(comment.contains("Step Index: 4"))
    }

    @Test("CLIRunner create posts Antigravity transcript context comment to Memos in online mode")
    func cliCreatePostsTranscriptContextOnline() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let dataDir = dir.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let uuid = "f216ac8b-30fc-4662-b3a6-949aee033024"
        let verbatim = "Keep retry delays bounded with jitter."
        try writeTranscript(
            fakeHome: fakeHome,
            uuid: uuid,
            lines: [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Design our HTTP retry wrapper"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Start with bounded attempts."}"#,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"What prevents thundering herds?"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Keep retry delays bounded with jitter."}"#
            ]
        )

        struct ServerRecord: Sendable {
            var memoContent: String?
            var commentID: String?
            var commentContent: String?
        }
        let captured = OSAllocatedUnfairLock<ServerRecord>(initialState: ServerRecord())
        let isoNow = MemosWireFormat.formatISO8601UTC(SnippetCLIFixtures.fixedNow)

        let server = try LoopbackMemosHTTPServer { req in
            guard req.authorization == "Bearer qa-cli-ctx-token",
                  let comps = URLComponents(string: "http://localhost\(req.target)") else {
                return (401, Data())
            }
            let path = comps.path
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]

            if req.method == "POST" && path == "/api/memos" {
                let mid = comps.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-cli"
                let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                captured.withLock { $0.memoContent = content }
                let dto = MemoWireDTO(name: "memos/\(mid)", content: content, createTime: isoNow, visibility: "PRIVATE")
                return (200, (try? enc.encode(dto)) ?? Data())
            }

            if req.method == "POST" && path.hasPrefix("/api/memos/") && path.hasSuffix("/comments") {
                let cid = comps.queryItems?.first(where: { $0.name == "commentId" })?.value ?? ""
                let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                captured.withLock {
                    $0.commentID = cid
                    $0.commentContent = content
                }
                let dto = MemoWireDTO(name: "memos/\(cid)", content: content, createTime: isoNow, visibility: "PRIVATE")
                return (200, (try? enc.encode(dto)) ?? Data())
            }

            return (404, Data())
        }
        defer { server.shutdown() }

        let stdout = OutputCollector()
        let stderr = OutputCollector()
        let exitCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "My Chat",
                "--source-url", "conversation://\(uuid)",
                "--step-index", "4",
                "--role", "assistant",
                "--data-dir", dataDir.path,
                "--json"
            ],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.memosURLEnvironmentKey: server.baseURLString,
                StoragePaths.memosTokenEnvironmentKey: "qa-cli-ctx-token",
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { stdout.append($0) },
            writeStderr: { stderr.append($0) }
        )

        #expect(exitCode == 0, "\(stderr.value())")
        #expect(stderr.value().isEmpty)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(SnippetRecord.self, from: Data(stdout.value().utf8))
        #expect(record.dataOrigin == .remote)
        #expect(record.conversationContext != nil)

        let state = captured.withLock { $0 }
        let memoContent = try #require(state.memoContent)
        let tokens = firstLineTokens(memoContent)
        #expect(tokens.contains("#source/antigravity"))
        #expect(tokens.contains("#rewind/pending"))
        #expect(tokens.contains("#rewind/has-ctx"))
        #expect(memoContent.contains("<!-- rewind-anchor:step=4;turn=1;role=assistant -->"))
        #expect(memoContent.hasSuffix("\n\n\(verbatim)"))

        #expect(state.commentID == "\(record.id)-ctx")
        let commentContent = try #require(state.commentContent)
        #expect(commentContent.hasPrefix(MemosWireFormat.contextCommentMarker))
        #expect(commentContent.contains("Session Opening"))
        #expect(commentContent.contains("Design our HTTP retry wrapper"))
        #expect(commentContent.contains("What prevents thundering herds?"))
    }

    @Test("CLIRunner create succeeds cleanly without #rewind/has-ctx when Antigravity transcript does not exist")
    func cliCreateGracefullyHandlesMissingTranscript() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("empty-home", isDirectory: true)
        let dataDir = dir.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let uuid = "1216ac8b-30fc-4662-b3a6-949aee033024"
        let verbatim = "Standalone excerpt without local transcript."
        let stdout = OutputCollector()
        let stderr = OutputCollector()
        let exitCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "My Chat",
                "--source-url", "conversation://\(uuid)",
                "--step-index", "4",
                "--role", "assistant",
                "--data-dir", dataDir.path,
                "--json"
            ],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { stdout.append($0) },
            writeStderr: { stderr.append($0) }
        )

        #expect(exitCode == 0, "\(stderr.value())")
        #expect(stderr.value().isEmpty)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(SnippetRecord.self, from: Data(stdout.value().utf8))
        #expect(record.status == .pending)
        #expect(record.sourcePlatform == "antigravity")
        #expect(record.sourceURL == "conversation://\(uuid)")
        #expect(record.verbatimText == verbatim)
        #expect(record.conversationContext == nil)

        let paths = try StoragePaths(dataDirectoryURL: dataDir)
        let entry = try #require(OfflineOutbox(fileURL: paths.outboxFileURL).loadEntries().first)
        let tokens = firstLineTokens(entry.memoContent)
        #expect(tokens.contains("#source/antigravity"))
        #expect(tokens.contains("#rewind/pending"))
        #expect(!tokens.contains("#rewind/has-ctx"))
        #expect(entry.memoContent.contains("<!-- rewind-anchor:step=4;role=assistant -->"))
        #expect(entry.commentContent == nil)
    }

    @Test("CLIRunner create merges partial --role anchor and corrects bogus --step-index fallback to match attached context")
    func cliCreateMergesPartialAndFallbackAnchors() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        let uuid = "77777777-8888-9999-aaaa-bbbbbbbbbbbb"
        let verbatim = "Unique backoff reply on step four."
        try writeTranscript(
            fakeHome: fakeHome,
            uuid: uuid,
            lines: [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Opening question"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Initial reply."}"#,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"Second question"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"Unique backoff reply on step four."}"#
            ]
        )

        let partialDataDir = dir.appendingPathComponent("data-partial", isDirectory: true)
        try FileManager.default.createDirectory(at: partialDataDir, withIntermediateDirectories: true)
        let partialStdout = OutputCollector()
        let partialStderr = OutputCollector()
        let partialCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "Partial Anchor Chat",
                "--source-url", "conversation://\(uuid)",
                "--role", "assistant",
                "--data-dir", partialDataDir.path,
                "--json"
            ],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { partialStdout.append($0) },
            writeStderr: { partialStderr.append($0) }
        )
        #expect(partialCode == 0, "\(partialStderr.value())")
        #expect(partialStderr.value().isEmpty)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let partialRecord = try decoder.decode(SnippetRecord.self, from: Data(partialStdout.value().utf8))
        #expect(partialRecord.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant))
        let partialEntry = try #require(
            OfflineOutbox(fileURL: try StoragePaths(dataDirectoryURL: partialDataDir).outboxFileURL).loadEntries().first
        )
        #expect(partialEntry.memoContent.contains("<!-- rewind-anchor:step=4;turn=1;role=assistant -->"))
        #expect(partialEntry.commentContent?.contains("Step Index: 4") == true)

        let fallbackDataDir = dir.appendingPathComponent("data-fallback", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDataDir, withIntermediateDirectories: true)
        let fallbackStdout = OutputCollector()
        let fallbackStderr = OutputCollector()
        let fallbackCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "Fallback Anchor Chat",
                "--source-url", "conversation://\(uuid)",
                "--step-index", "999",
                "--role", "assistant",
                "--data-dir", fallbackDataDir.path,
                "--json"
            ],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { fallbackStdout.append($0) },
            writeStderr: { fallbackStderr.append($0) }
        )
        #expect(fallbackCode == 0, "\(fallbackStderr.value())")
        #expect(fallbackStderr.value().isEmpty)

        let fallbackRecord = try decoder.decode(SnippetRecord.self, from: Data(fallbackStdout.value().utf8))
        #expect(fallbackRecord.messageAnchor == MessageAnchor(stepIndex: 4, turnIndex: 1, role: .assistant))
        let fallbackEntry = try #require(
            OfflineOutbox(fileURL: try StoragePaths(dataDirectoryURL: fallbackDataDir).outboxFileURL).loadEntries().first
        )
        #expect(fallbackEntry.memoContent.contains("<!-- rewind-anchor:step=4;turn=1;role=assistant -->"))
        #expect(!fallbackEntry.memoContent.contains("step=999"))
        #expect(fallbackEntry.commentContent?.contains("Step Index: 4") == true)
    }

    @Test("CLIRunner create accepts trailing slash on conversation source URL and isolates QA mode when HOME is absent or empty")
    func cliCreateTrailingSlashAndQAHomeIsolation() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let dataDir = dir.appendingPathComponent("data-slash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let uuid = "88888888-9999-aaaa-bbbb-cccccccccccc"
        let verbatim = "Trailing slash conversation excerpt."
        try writeTranscript(
            fakeHome: fakeHome,
            uuid: uuid,
            lines: [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Trailing slash prompt"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Trailing slash conversation excerpt."}"#
            ]
        )

        let stdout = OutputCollector()
        let stderr = OutputCollector()
        let exitCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "Slash Chat",
                "--source-url", "conversation://\(uuid)/",
                "--data-dir", dataDir.path,
                "--json"
            ],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { stdout.append($0) },
            writeStderr: { stderr.append($0) }
        )
        #expect(exitCode == 0, "\(stderr.value())")
        #expect(stderr.value().isEmpty)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let slashRecord = try decoder.decode(SnippetRecord.self, from: Data(stdout.value().utf8))
        #expect(slashRecord.conversationContext != nil)
        #expect(slashRecord.messageAnchor == MessageAnchor(stepIndex: 1, turnIndex: 0, role: .assistant))
        let slashEntry = try #require(
            OfflineOutbox(fileURL: try StoragePaths(dataDirectoryURL: dataDir).outboxFileURL).loadEntries().first
        )
        #expect(firstLineTokens(slashEntry.memoContent).contains("#rewind/has-ctx"))
        #expect(slashEntry.commentContent?.contains("Trailing slash prompt") == true)

        #expect(
            CLIRunner.resolveAntigravityHomeDirectory(
                environment: [StoragePaths.qaEnvironmentKey: "1"],
                fallbackHomeDirectory: fakeHome
            ) == nil
        )
        #expect(
            CLIRunner.resolveAntigravityHomeDirectory(
                environment: [StoragePaths.qaEnvironmentKey: "1", "HOME": ""],
                fallbackHomeDirectory: fakeHome
            ) == nil
        )
        #expect(
            CLIRunner.resolveAntigravityHomeDirectory(
                environment: [StoragePaths.qaEnvironmentKey: "1", "HOME": "relative/path"],
                fallbackHomeDirectory: fakeHome
            ) == nil
        )
        #expect(
            CLIRunner.resolveAntigravityHomeDirectory(
                environment: ["HOME": ""],
                fallbackHomeDirectory: fakeHome
            ) == fakeHome
        )

        let qaNoHomeDataDir = dir.appendingPathComponent("data-qa-empty-home", isDirectory: true)
        try FileManager.default.createDirectory(at: qaNoHomeDataDir, withIntermediateDirectories: true)
        let qaStdout = OutputCollector()
        let qaStderr = OutputCollector()
        let qaCode = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", verbatim,
                "--source", "antigravity",
                "--source-title", "QA Empty Home",
                "--source-url", "conversation://\(uuid)",
                "--data-dir", qaNoHomeDataDir.path,
                "--json"
            ],
            environment: [
                "HOME": "",
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: { qaStdout.append($0) },
            writeStderr: { qaStderr.append($0) }
        )
        #expect(qaCode == 0, "\(qaStderr.value())")
        #expect(qaStderr.value().isEmpty)

        let qaRecord = try decoder.decode(SnippetRecord.self, from: Data(qaStdout.value().utf8))
        #expect(qaRecord.conversationContext == nil)
        let qaEntry = try #require(
            OfflineOutbox(fileURL: try StoragePaths(dataDirectoryURL: qaNoHomeDataDir).outboxFileURL).loadEntries().first
        )
        #expect(!firstLineTokens(qaEntry.memoContent).contains("#rewind/has-ctx"))
        #expect(qaEntry.commentContent == nil)
    }

    @Test("MCP create_snippet resolves Antigravity transcript context and attaches #rewind/has-ctx")
    func mcpCreateSnippetResolvesAntigravityTranscriptContext() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let dataDir = dir.appendingPathComponent("data-mcp", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let uuid = "99999999-aaaa-4bbb-8ccc-dddddddddddd"
        let verbatim = "Canvas bookmark stashed through persistent MCP bridge."
        try writeTranscript(
            fakeHome: fakeHome,
            uuid: uuid,
            lines: [
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"How does persistent MCP keep context?"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":3,"content":"Canvas bookmark stashed through persistent MCP bridge."}"#
            ]
        )

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let requestLine = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_snippet","arguments":{"text":"Canvas bookmark stashed through persistent MCP bridge.","source":"antigravity","source_title":"MCP Canvas Chat","source_url":"conversation://\#(uuid)","color":"amber","step_index":3,"role":"assistant"}}}"# + "\n"
        try inputPipe.fileHandleForWriting.write(contentsOf: Data(requestLine.utf8))
        try inputPipe.fileHandleForWriting.close()

        let exitCode = await CLIRunner.run(
            arguments: ["coding-rewind", "mcp", "--data-dir", dataDir.path],
            environment: [
                "HOME": fakeHome.path,
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            now: { SnippetCLIFixtures.fixedNow },
            inputFD: inputPipe.fileHandleForReading.fileDescriptor,
            mcpOutputFD: outputPipe.fileHandleForWriting.fileDescriptor
        )
        try outputPipe.fileHandleForWriting.close()
        #expect(exitCode == 0)

        let responseData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let envelope = try JSONValue.decode(from: responseData)
        guard case .object(let root) = envelope,
              case .object(let result) = root["result"],
              case .bool(let isError) = result["isError"],
              case .array(let content) = result["content"],
              case .object(let first) = content.first,
              case .string(let payloadText) = first["text"] else {
            Issue.record("Unexpected MCP response: \(String(decoding: responseData, as: UTF8.self))")
            return
        }
        #expect(!isError, "\(payloadText)")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(SnippetRecord.self, from: Data(payloadText.utf8))
        #expect(record.verbatimText == verbatim)
        #expect(record.conversationContext?.sessionID == uuid)
        #expect(record.messageAnchor == MessageAnchor(stepIndex: 3, turnIndex: 0, role: .assistant))

        let entry = try #require(
            OfflineOutbox(fileURL: try StoragePaths(dataDirectoryURL: dataDir).outboxFileURL).loadEntries().first
        )
        #expect(firstLineTokens(entry.memoContent).contains("#rewind/has-ctx"))
        #expect(entry.commentContent?.contains("<!-- rewind-context-v1 -->") == true)
        #expect(entry.commentContent?.contains("How does persistent MCP keep context?") == true)
    }
}
