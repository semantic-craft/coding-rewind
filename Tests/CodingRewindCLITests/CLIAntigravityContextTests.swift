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
        #expect(record.messageAnchor?.role == .assistant)

        let paths = try StoragePaths(dataDirectoryURL: dataDir)
        let entry = try #require(OfflineOutbox(fileURL: paths.outboxFileURL).loadEntries().first)
        let tokens = firstLineTokens(entry.memoContent)
        #expect(tokens.contains("#source/antigravity"))
        #expect(tokens.contains("#rewind/pending"))
        #expect(tokens.contains("#rewind/has-ctx"))
        #expect(entry.memoContent.contains("<!-- rewind-anchor:step=4;role=assistant -->"))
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
        #expect(memoContent.contains("<!-- rewind-anchor:step=4;role=assistant -->"))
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
}
