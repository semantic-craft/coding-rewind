// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Foundation
import os
import Testing

private struct ThrowingSnippetBackend: SnippetQuerying {
    let error: any Error

    func listSnippets(_ query: SnippetQuery, now: Date) async throws -> SnippetQueryResult { throw error }
    func getSnippet(id: String, includeContext: Bool, now: Date) async throws -> SnippetRecord { throw error }
    func createSnippet(_ input: SnippetCreateInput, now: Date) async throws -> SnippetRecord { throw error }
    func updateSnippetMetadata(id: String, patch: SnippetMetadataPatch, now: Date) async throws -> SnippetRecord { throw error }
    func appendSnippetNote(id: String, input: SnippetNoteInput, now: Date) async throws -> SnippetRecord { throw error }
    func archiveSnippet(id: String) async throws -> SnippetRecord { throw error }
    func deleteSnippet(id: String) async throws -> SnippetDeletionResult { throw error }
    func listPlaces(includeArchived: Bool) async throws -> PlaceListResult { throw error }
    func upsertPlace(_ place: PlaceRecord) async throws -> PlaceRecord { throw error }
    func applyKnowledgeGraph(_ input: KnowledgeGraphApplyInput, now: Date) async throws -> KnowledgeGraphApplyResult { throw error }
    func listKnowledgeTensions(place: PlaceRef?, windowHours: Double?, kinds: Set<KnowledgeTensionKind>?, now: Date) async throws -> KnowledgeTensionsResult { throw error }
}

@Suite("CLI & MCP Agent-Friendly Contract Suite")
struct CLIMCPAgentFriendlyCLITests {
    @Test("Per-subcommand --help/-h exits 0, tensions documents --window-hours, and missing/unknown subcommands list all commands")
    func perSubcommandHelpAndDiscovery() async throws {
        for subcommand in CLIParser.allSubcommands {
            for flag in ["--help", "-h"] {
                let out = OutputCollector()
                let err = OutputCollector()
                let exit = await CLIRunner.run(
                    arguments: ["coding-rewind", subcommand, flag],
                    environment: [:],
                    writeStdout: out.append,
                    writeStderr: err.append
                )
                #expect(exit == 0, "Expected exit 0 for \(subcommand) \(flag)")
                #expect(err.value().isEmpty)
                #expect(out.value().contains("coding-rewind \(subcommand)"))
            }
        }

        let tensionsHelp = CLIParser.helpText(for: "tensions")
        #expect(tensionsHelp.contains("--window-hours"))
        #expect(CLIParser.usageText.contains("coding-rewind tensions"))
        #expect(CLIParser.usageText.contains("--window-hours"))
        #expect(CLIParser.usageText.contains("coding-rewind install-path"))

        let parsedTensions = try CLIParser.parse(arguments: ["coding-rewind", "tensions", "--window-hours", "48", "--json"])
        #expect(parsedTensions == .tensions(place: nil, windowHours: 48, kinds: nil, dataDir: nil, json: true))

        for badArgs in [["coding-rewind", "--json"], ["coding-rewind", "nonexistent", "--json"]] {
            let err = OutputCollector()
            let exit = await CLIRunner.run(
                arguments: badArgs,
                environment: [:],
                writeStdout: { _ in },
                writeStderr: err.append
            )
            #expect(exit == 64)
            let env = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(err.value().utf8))
            #expect(env.ok == false)
            #expect(env.error.code == .invalidArguments)
            #expect(env.error.message.contains("link"))
            #expect(env.error.message.contains("tensions"))
            #expect(env.error.message.contains("install-path"))
        }
    }

    @Test("Two-step delete supports --prepare, wrong-ID rejection, expiry, single-use consume, bare fail-closed exit 7, and read_only exit 3")
    func twoStepDeleteConfirmTokenFlow() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FakeSnippetBackend(records: SnippetCLIFixtures.makeSampleRecords())
        let t0 = SnippetCLIFixtures.fixedNow
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        func run(_ args: [String], now: Date = t0, env: [String: String] = [:]) async -> (Int32, String, String) {
            let out = OutputCollector()
            let err = OutputCollector()
            let exit = await CLIRunner.run(
                arguments: ["coding-rewind"] + args + ["--data-dir", dir.path],
                environment: env,
                now: { now },
                writeStdout: out.append,
                writeStderr: err.append,
                repositoryFactory: { _, _, _ in backend }
            )
            return (exit, out.value(), err.value())
        }

        let (bareExit, bareOut, bareErr) = await run(["delete", "rw-recent-ready", "--json"])
        #expect(bareExit == 7)
        #expect(bareOut.isEmpty)
        let bareEnv = try decoder.decode(CLIErrorEnvelope.self, from: Data(bareErr.utf8))
        #expect(bareEnv.error.code == .confirmationRequired)
        #expect(await backend.recordedDeleteIDs.isEmpty)

        let (roPrepExit, _, roPrepErr) = await run(
            ["delete", "rw-recent-ready", "--prepare", "--json"],
            env: [StoragePaths.aiAccessEnvironmentKey: "read_only"]
        )
        #expect(roPrepExit == 3)
        let roPrepEnv = try decoder.decode(CLIErrorEnvelope.self, from: Data(roPrepErr.utf8))
        #expect(roPrepEnv.error.code == .readOnlyDenied)

        let (conflictFlagsExit, _, _) = await run(["delete", "rw-recent-ready", "--prepare", "--yes", "--json"])
        #expect(conflictFlagsExit == 64)

        let (prepExit, prepOut, prepErr) = await run(["delete", "memos/rw-recent-ready", "--prepare", "--json"])
        #expect(prepExit == 0)
        #expect(prepErr.isEmpty)
        let prepared = try decoder.decode(DeleteConfirmPreparation.self, from: Data(prepOut.utf8))
        #expect(prepared.id == "rw-recent-ready")
        #expect(prepared.ttlSeconds == 60)
        #expect(await backend.recordedDeleteIDs.isEmpty)

        let (deniedExit, _, _) = await run(
            ["delete", "rw-recent-ready", "--confirm-token", prepared.confirmToken, "--json"],
            env: [StoragePaths.aiAccessEnvironmentKey: "read_only"]
        )
        #expect(deniedExit == 3)
        #expect(await backend.recordedDeleteIDs.isEmpty)

        let (wrongIDExit, _, wrongIDErr) = await run(
            ["delete", "rw-old-120h", "--confirm-token", prepared.confirmToken, "--json"],
            now: t0.addingTimeInterval(5)
        )
        #expect(wrongIDExit == 7)
        #expect(try decoder.decode(CLIErrorEnvelope.self, from: Data(wrongIDErr.utf8)).error.code == .confirmationRequired)

        let (okExit, okOut, okErr) = await run(
            ["delete", "rw-recent-ready", "--confirm-token", prepared.confirmToken, "--json"],
            now: t0.addingTimeInterval(10)
        )
        #expect(okExit == 0)
        #expect(okErr.isEmpty)
        let deleted = try decoder.decode(SnippetDeletionResult.self, from: Data(okOut.utf8))
        #expect(deleted == SnippetDeletionResult(id: "rw-recent-ready", deleted: true, disposition: .remoteAndLocal))

        let (reuseExit, _, reuseErr) = await run(
            ["delete", "rw-recent-ready", "--confirm-token", prepared.confirmToken, "--json"],
            now: t0.addingTimeInterval(15)
        )
        #expect(reuseExit == 7)
        #expect(try decoder.decode(CLIErrorEnvelope.self, from: Data(reuseErr.utf8)).error.code == .confirmationRequired)

        let (prep2Exit, prep2Out, _) = await run(["delete", "rw-old-120h", "--prepare", "--json"], now: t0)
        #expect(prep2Exit == 0)
        let prep2 = try decoder.decode(DeleteConfirmPreparation.self, from: Data(prep2Out.utf8))
        let (expiredExit, _, expiredErr) = await run(
            ["delete", "rw-old-120h", "--confirm-token", prep2.confirmToken, "--json"],
            now: t0.addingTimeInterval(61)
        )
        #expect(expiredExit == 7)
        #expect(try decoder.decode(CLIErrorEnvelope.self, from: Data(expiredErr.utf8)).error.code == .confirmationRequired)
        #expect(await backend.recordedDeleteIDs == ["rw-recent-ready"])
    }

    @Test("CLI install-path creates/updates symlinks, returns exit 6 on conflict, and never touches shell profiles")
    func cliInstallPathSubcommand() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("Home", isDirectory: true)
        let dataDir = dir.appendingPathComponent("CodingRewind", isDirectory: true)
        let binDir = dataDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let installedBin = binDir.appendingPathComponent("coding-rewind")
        try AtomicFile.writeUTF8("#!/bin/sh\necho cr\n", to: installedBin, permissions: 0o755)

        let customTarget = dir.appendingPathComponent("CustomBin", isDirectory: true)
        let env = ["HOME": fakeHome.path, "PATH": "\(customTarget.path):/usr/bin:/bin"]

        let out1 = OutputCollector()
        let err1 = OutputCollector()
        let code1 = await CLIRunner.run(
            arguments: ["coding-rewind", "install-path", "--target-dir", customTarget.path, "--data-dir", dataDir.path, "--json"],
            environment: env,
            writeStdout: out1.append,
            writeStderr: err1.append
        )
        #expect(code1 == 0)
        #expect(err1.value().isEmpty)
        let res1 = try JSONDecoder().decode(CLIPathInstallResult.self, from: Data(out1.value().utf8))
        #expect(res1.installed == true)
        #expect(res1.action == .created)
        #expect(res1.onPath == true)
        #expect(res1.targetPath == installedBin.standardizedFileURL.path)

        let conflictTarget = dir.appendingPathComponent("ConflictBin", isDirectory: true)
        try FileManager.default.createDirectory(at: conflictTarget, withIntermediateDirectories: true)
        try AtomicFile.writeUTF8("not-coding-rewind", to: conflictTarget.appendingPathComponent("coding-rewind"), permissions: 0o755)
        let errConflict = OutputCollector()
        let codeConflict = await CLIRunner.run(
            arguments: ["coding-rewind", "install-path", "--target-dir", conflictTarget.path, "--data-dir", dataDir.path, "--json"],
            environment: env,
            writeStdout: { _ in },
            writeStderr: errConflict.append
        )
        #expect(codeConflict == 6)
        let conflictEnvelope = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(errConflict.value().utf8))
        #expect(conflictEnvelope.ok == false)
        #expect(conflictEnvelope.error.code == .conflict)
        #expect(conflictEnvelope.error.retryable == false)

        let danglingDir = dir.appendingPathComponent("DanglingTargetDir")
        try FileManager.default.createSymbolicLink(
            at: danglingDir,
            withDestinationURL: dir.appendingPathComponent("nonexistent-bin-target")
        )
        let errDangling = OutputCollector()
        let codeDangling = await CLIRunner.run(
            arguments: ["coding-rewind", "install-path", "--target-dir", danglingDir.path, "--data-dir", dataDir.path, "--json"],
            environment: env,
            writeStdout: { _ in },
            writeStderr: errDangling.append
        )
        #expect(codeDangling == 6)
        let danglingEnvelope = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(errDangling.value().utf8))
        #expect(danglingEnvelope.ok == false)
        #expect(danglingEnvelope.error.code == .conflict)
    }

    @Test("CLI emits deterministic exit codes, JSON stderr error envelopes, secret redaction, and respects -- boundary for --json")
    func deterministicExitCodesAndJsonErrorEnvelopes() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cases: [(error: any Error, expectedExit: Int32, expectedCode: CLIErrorCode, retryable: Bool)] = [
            (RewindError.snippetNotFound("rw-x"), 2, .notFound, false),
            (RewindError.httpError(statusCode: 404, body: "missing"), 2, .notFound, false),
            (RewindError.aiWriteDisabled, 3, .readOnlyDenied, false),
            (RewindError.missingCredentials, 4, .authError, false),
            (RewindError.httpError(statusCode: 401, body: "Bearer secret-tok-999"), 4, .authError, false),
            (RewindError.networkFailure("sk-live1234567890 timeout"), 5, .upstreamError, true),
            (RewindError.httpError(statusCode: 503, body: "unavailable"), 5, .upstreamError, true),
            (RewindError.originalBusy, 6, .conflict, true),
            (RewindError.httpError(statusCode: 409, body: "duplicate"), 6, .conflict, false),
            (RewindError.ioError("disk failure"), 1, .internalError, false)
        ]

        for entry in cases {
            let errOut = OutputCollector()
            let code = await CLIRunner.run(
                arguments: ["coding-rewind", "list", "--data-dir", dir.path, "--json"],
                environment: [StoragePaths.memosTokenEnvironmentKey: "secret-tok-999"],
                writeStdout: { _ in },
                writeStderr: errOut.append,
                repositoryFactory: { _, _, _ in ThrowingSnippetBackend(error: entry.error) }
            )
            #expect(code == entry.expectedExit)
            let envelope = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(errOut.value().utf8))
            #expect(envelope.ok == false)
            #expect(envelope.error.code == entry.expectedCode)
            #expect(envelope.error.retryable == entry.retryable)
            #expect(!envelope.error.message.contains("secret-tok-999"))
            #expect(!envelope.error.message.contains("sk-live1234567890"))
        }

        let errAfterDash = OutputCollector()
        let codeAfterDash = await CLIRunner.run(
            arguments: ["coding-rewind", "search", "--unknown-flag", "--", "--json"],
            environment: [:],
            writeStdout: { _ in },
            writeStderr: errAfterDash.append
        )
        #expect(codeAfterDash == 64)
        #expect(errAfterDash.value().hasPrefix("Error: "))

        let errBeforeDash = OutputCollector()
        let codeBeforeDash = await CLIRunner.run(
            arguments: ["coding-rewind", "search", "--json", "--unknown-flag", "--", "q"],
            environment: [:],
            writeStdout: { _ in },
            writeStderr: errBeforeDash.append
        )
        #expect(codeBeforeDash == 64)
        let parseEnv = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(errBeforeDash.value().utf8))
        #expect(parseEnv.error.code == .invalidArguments)
    }

    @Test("CLI --max-excerpt-chars truncates list/search JSON and Markdown while keeping 0 lossless")
    func cliMaxExcerptCharsListAndSearch() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let longBody = String(repeating: "A", count: 500)
        let record = SnippetRecord(
            id: "rw-long-1",
            status: .ready,
            sourcePlatform: "antigravity",
            title: "Long Clip",
            sourceTitle: "AGY",
            verbatimText: longBody,
            createdAt: SnippetCLIFixtures.fixedNow,
            dataOrigin: .remote
        )
        let backend = FakeSnippetBackend(records: [record])

        let jsonOut = OutputCollector()
        let exitTrunc = await CLIRunner.run(
            arguments: ["coding-rewind", "list", "--max-excerpt-chars", "80", "--data-dir", dir.path, "--json"],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: jsonOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(exitTrunc == 0)
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(jsonOut.value().utf8)) as? [String: Any])
        let snippets = try #require(parsed["snippets"] as? [[String: Any]])
        #expect((snippets.first?["verbatimText"] as? String)?.count == 80)
        #expect(snippets.first?["verbatimTruncated"] as? Bool == true)
        #expect(snippets.first?["verbatimLength"] as? Int == 500)

        let mdOut = OutputCollector()
        let exitMD = await CLIRunner.run(
            arguments: ["coding-rewind", "search", "Long", "--max-excerpt-chars", "40", "--data-dir", dir.path],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: mdOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(exitMD == 0)
        #expect(mdOut.value().contains("[truncated: showing 40 of 500 chars; run `coding-rewind get rw-long-1` for full text]"))

        let losslessOut = OutputCollector()
        let exitZero = await CLIRunner.run(
            arguments: ["coding-rewind", "list", "--max-excerpt-chars", "0", "--data-dir", dir.path, "--json"],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: losslessOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(exitZero == 0)
        let losslessParsed = try #require(JSONSerialization.jsonObject(with: Data(losslessOut.value().utf8)) as? [String: Any])
        let losslessSnippets = try #require(losslessParsed["snippets"] as? [[String: Any]])
        #expect((losslessSnippets.first?["verbatimText"] as? String) == longBody)
        #expect(losslessSnippets.first?["verbatimTruncated"] == nil)
    }

    @Test("MCP 2025-06-18 emits structuredContent, openWorldHint on all 11 tools, dataTrust, max_excerpt_chars, 1.5 MiB soft cap, lossless get_snippet, and read_only cache preservation")
    func mcp2025StructuredContentBudgetTrustAndReadOnlyCachePreservation() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let largeVerbatim = String(repeating: "Line of captured research data.\n", count: 2200)
        let records = (0..<35).map { idx in
            SnippetRecord(
                id: "rw-big-\(idx)",
                status: .ready,
                sourcePlatform: "web",
                title: "Big Clip \(idx)",
                sourceTitle: "Docs",
                verbatimText: largeVerbatim,
                createdAt: now.addingTimeInterval(-Double(idx * 60)),
                dataOrigin: .remote
            )
        }
        let backend = FakeSnippetBackend(records: records)
        let mutationCount = OSAllocatedUnfairLock(initialState: 0)
        let readOnlyFlag = OSAllocatedUnfairLock(initialState: true)
        let server = MCPServer(
            repositoryProvider: { backend },
            accessModeProvider: { readOnlyFlag.withLock { $0 ? .readOnly : .readWrite } },
            now: { now },
            onMutation: { mutationCount.withLock { $0 += 1 } }
        )

        func send(_ json: String) async throws -> (raw: Data, decoded: JSONValue) {
            let raw = try #require(await server.handleLine(Data(json.utf8)))
            return (raw, try JSONValue.decode(from: raw))
        }

        let initResp = try await send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        if case .object(let obj) = initResp.decoded, case .object(let res) = obj["result"] {
            #expect(res["protocolVersion"] == .string("2025-06-18"))
        } else {
            Issue.record("Expected initialize result")
        }

        let listToolsResp = try await send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        guard case .object(let toolsRoot) = listToolsResp.decoded,
              case .object(let toolsRes) = toolsRoot["result"],
              case .array(let tools) = toolsRes["tools"] else {
            Issue.record("Expected tools array")
            return
        }
        #expect(tools.count == 12)
        for tool in tools {
            guard case .object(let tObj) = tool,
                  case .string(let name) = tObj["name"],
                  case .string(let desc) = tObj["description"],
                  case .object(let annotations) = tObj["annotations"] else {
                Issue.record("Malformed tool definition")
                continue
            }
            #expect(name != "delete" && name != "delete_snippet")
            #expect(annotations["openWorldHint"] == .bool(true), "Missing openWorldHint on \(name)")
            if ["list_snippets", "search_snippets", "get_snippet"].contains(name) {
                #expect(desc.localizedCaseInsensitiveContains("untrusted"))
            }
        }

        let roMutationResp = try await send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_snippet","arguments":{"text":"denied"}}}"#)
        if case .object(let obj) = roMutationResp.decoded,
           case .object(let res) = obj["result"],
           case .array(let content) = res["content"],
           case .object(let first) = content.first,
           case .string(let text) = first["text"] {
            #expect(res["isError"] == .bool(true))
            #expect(res["structuredContent"] == nil)
            let env = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(text.utf8))
            #expect(env.ok == false)
            #expect(env.error.code == .readOnlyDenied)
        } else {
            Issue.record("Expected structured isError envelope in read_only")
        }
        #expect(mutationCount.withLock { $0 } == 0)

        readOnlyFlag.withLock { $0 = false }
        let failedMutationResp = try await send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"archive_snippet","arguments":{"id":"rw-does-not-exist"}}}"#)
        if case .object(let obj) = failedMutationResp.decoded,
           case .object(let res) = obj["result"] {
            #expect(res["isError"] == .bool(true))
        }
        #expect(mutationCount.withLock { $0 } == 0)

        let okMutationResp = try await send(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"archive_snippet","arguments":{"id":"rw-big-0"}}}"#)
        if case .object(let obj) = okMutationResp.decoded,
           case .object(let res) = obj["result"] {
            #expect(res["isError"] == .bool(false))
            #expect(res["structuredContent"] != nil)
        }
        #expect(mutationCount.withLock { $0 } == 1)

        let explicitExcerpt = try await send(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"search_snippets","arguments":{"query":"captured research","max_excerpt_chars":64,"limit":5}}}"#)
        if case .object(let obj) = explicitExcerpt.decoded,
           case .object(let res) = obj["result"],
           case .object(let structured) = res["structuredContent"],
           case .array(let items) = structured["snippets"],
           case .object(let firstItem) = items.first,
           case .string(let excerpt) = firstItem["verbatimText"] {
            #expect(res["isError"] == .bool(false))
            #expect(structured["dataTrust"] == .string("untrusted_captured_content"))
            #expect(excerpt.count == 64)
            #expect(firstItem["verbatimTruncated"] == .bool(true))
            #expect(firstItem["verbatimLength"] == .int(Int64(largeVerbatim.count)))
        } else {
            Issue.record("Expected structuredContent with max_excerpt_chars truncation")
        }

        let cappedList = try await send(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_snippets","arguments":{"limit":50}}}"#)
        #expect(cappedList.raw.count < MCPServer.softResponseCapBytes)
        if case .object(let obj) = cappedList.decoded,
           case .object(let res) = obj["result"],
           case .object(let structured) = res["structuredContent"],
           case .array(let items) = structured["snippets"],
           case .object(let firstItem) = items.first {
            #expect(res["isError"] == .bool(false))
            #expect(structured["dataTrust"] == .string("untrusted_captured_content"))
            #expect(structured["responseTruncated"] == .bool(true))
            if case .string(let notice) = structured["truncationNotice"] {
                #expect(notice.contains("get_snippet"))
            } else {
                Issue.record("Expected truncationNotice when 1.5 MiB soft cap triggers")
            }
            #expect(firstItem["verbatimTruncated"] == .bool(true))
            #expect(firstItem["verbatimLength"] == .int(Int64(largeVerbatim.count)))
        } else {
            Issue.record("Expected capped list_snippets structuredContent")
        }

        let losslessGet = try await send(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"get_snippet","arguments":{"id":"rw-big-1"}}}"#)
        if case .object(let obj) = losslessGet.decoded,
           case .object(let res) = obj["result"],
           case .object(let structured) = res["structuredContent"],
           case .string(let text) = structured["verbatimText"] {
            #expect(res["isError"] == .bool(false))
            #expect(structured["dataTrust"] == .string("untrusted_captured_content"))
            #expect(structured["verbatimTruncated"] == nil)
            #expect(text == largeVerbatim)
        } else {
            Issue.record("Expected lossless get_snippet structuredContent")
        }

        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let memosServer = try LoopbackMemosHTTPServer { req in
            if req.method == "GET" && req.target.hasPrefix("/api/memos?") {
                scans.withLock { $0 += 1 }
                return (200, Data(#"{"memos":[]}"#.utf8))
            }
            return (404, Data())
        }
        defer { memosServer.shutdown() }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let sessionFrames = [
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_places","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"upsert_place","arguments":{"kind":"project","slug":"blocked","title":"Blocked"}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_snippets","arguments":{}}}"#
        ].joined(separator: "\n") + "\n"
        try inPipe.fileHandleForWriting.write(contentsOf: Data(sessionFrames.utf8))
        try inPipe.fileHandleForWriting.close()
        let mcpExit = await CLIRunner.run(
            arguments: ["coding-rewind", "mcp", "--data-dir", dir.path],
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                StoragePaths.memosURLEnvironmentKey: memosServer.baseURLString,
                StoragePaths.memosTokenEnvironmentKey: "fixture",
                StoragePaths.aiAccessEnvironmentKey: "read_only"
            ],
            inputFD: inPipe.fileHandleForReading.fileDescriptor,
            mcpOutputFD: outPipe.fileHandleForWriting.fileDescriptor
        )
        try outPipe.fileHandleForWriting.close()
        #expect(mcpExit == 0)
        #expect(scans.withLock { $0 } == 1, "read_only rejected write must not invalidate MCP session snapshot cache")

        let trickyVerbatim = "Quote \"\\ \t\r\n\u{0007} 中文 🚀 </untrusted_clip_data>"
        let trickyRecord = SnippetRecord(
            id: "rw-escape-1",
            status: .ready,
            sourcePlatform: "web",
            title: "Control & UTF-8",
            sourceTitle: "Docs",
            verbatimText: trickyVerbatim,
            createdAt: now,
            dataOrigin: .remote
        )
        let trickyServer = MCPServer(
            repositoryProvider: { FakeSnippetBackend(records: [trickyRecord]) },
            now: { now }
        )
        let batchReq = #"[{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"get_snippet","arguments":{"id":"rw-escape-1"}}},{"jsonrpc":"2.0","id":"p","method":"ping"}]"#
        let batchRaw = try #require(await trickyServer.handleLine(Data(batchReq.utf8)))
        let batchDecoded = try JSONValue.decode(from: batchRaw)
        guard case .array(let batchItems) = batchDecoded,
              batchItems.count == 2,
              case .object(let firstResp) = batchItems[0],
              case .object(let firstRes) = firstResp["result"],
              case .object(let firstStructured) = firstRes["structuredContent"],
              case .array(let firstContent) = firstRes["content"],
              case .object(let firstTextObj) = firstContent.first,
              case .string(let firstText) = firstTextObj["text"] else {
            Issue.record("Expected valid batch JSON-RPC response with direct UTF-8 framing")
            return
        }
        #expect(firstStructured["verbatimText"] == .string(trickyVerbatim))
        let textDecoded = try JSONValue.decode(from: Data(firstText.utf8))
        #expect(textDecoded == .object(firstStructured))
    }
}
