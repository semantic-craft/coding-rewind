// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Darwin
import Foundation
import Testing

@Suite("AI Write Surface CLI & 9-Tool MCP Suite")
struct AIWriteSurfaceCLIMCPTests {
    @Test("MCPServer exposes 9 tools, enforces readOnly across all 5 mutating tools while keeping 4 read tools active, and reacts live to config.json toggles")
    func mcpNineToolsAndReadOnlyLiveEnforcement() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        try paths.saveAIAccessMode(.readOnly)

        let backend = FakeSnippetBackend(records: SnippetCLIFixtures.makeSampleRecords())
        let server = MCPServer(
            repositoryProvider: { backend },
            accessModeProvider: { paths.resolveAIAccessMode(environment: [:]) },
            now: { SnippetCLIFixtures.fixedNow }
        )

        func callTool(_ id: Int, name: String, argsJSON: String) async throws -> (isError: Bool, text: String) {
            let payload = #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(name)","arguments":\#(argsJSON)}}"#
            let respData = try #require(await server.handleLine(Data(payload.utf8)))
            guard case .object(let root) = try JSONValue.decode(from: respData),
                  case .object(let result) = root["result"],
                  case .bool(let isErr) = result["isError"],
                  case .array(let content) = result["content"],
                  case .object(let first) = content.first,
                  case .string(let text) = first["text"] else {
                Issue.record("Unexpected MCP tool response for \(name)")
                return (true, "")
            }
            return (isErr, text)
        }

        let listRead = try await callTool(1, name: "list_snippets", argsJSON: "{}")
        #expect(!listRead.isError)
        let searchRead = try await callTool(2, name: "search_snippets", argsJSON: #"{"query":"actor"}"#)
        #expect(!searchRead.isError)
        let getRead = try await callTool(3, name: "get_snippet", argsJSON: #"{"id":"rw-recent-ready"}"#)
        #expect(!getRead.isError)
        let placesRead = try await callTool(4, name: "list_places", argsJSON: "{}")
        #expect(!placesRead.isError)

        let expectedWriteBlockedText = try #require(RewindError.aiWriteDisabled.errorDescription)
        for (idx, mutatingCall) in [
            ("create_snippet", #"{"text":"blocked draft"}"#),
            ("update_snippet_metadata", #"{"id":"rw-recent-ready","title":"Blocked"}"#),
            ("append_snippet_note", #"{"id":"rw-recent-ready","note":"blocked note"}"#),
            ("archive_snippet", #"{"id":"rw-recent-ready"}"#),
            ("upsert_place", #"{"kind":"project","slug":"swift","title":"Swift"}"#)
        ].enumerated() {
            let outcome = try await callTool(10 + idx, name: mutatingCall.0, argsJSON: mutatingCall.1)
            #expect(outcome.isError)
            let envelope = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(outcome.text.utf8))
            #expect(envelope.ok == false)
            #expect(envelope.error.code == .readOnlyDenied)
            #expect(envelope.error.message == expectedWriteBlockedText)
            #expect(envelope.error.retryable == false)
        }

        #expect(await backend.recordedCreateInputs.isEmpty)
        #expect(await backend.recordedUpdateCalls.isEmpty)
        #expect(await backend.recordedNoteCalls.isEmpty)
        #expect(await backend.recordedArchiveIDs.isEmpty)

        try paths.saveAIAccessMode(.readWrite)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let created = try await callTool(
            20,
            name: "create_snippet",
            argsJSON: ##"{"text":"  verbatim code\nlet x = 1","title":"Synthesized Draft","tags":["#draft","ch1"]}"##
        )
        #expect(!created.isError)
        let createdRecord = try decoder.decode(SnippetRecord.self, from: Data(created.text.utf8))
        #expect(createdRecord.status == .ready)
        #expect(createdRecord.sourcePlatform == "agent")
        #expect(createdRecord.tags == ["draft", "ch1"])
        #expect(createdRecord.verbatimText == "  verbatim code\nlet x = 1")

        let updated = try await callTool(
            21,
            name: "update_snippet_metadata",
            argsJSON: #"{"id":"\#(createdRecord.id)","session_topic":"AI Write Loop","add_tags":["reviewed"],"remove_tags":["draft"]}"#
        )
        #expect(!updated.isError)
        let updatedRecord = try decoder.decode(SnippetRecord.self, from: Data(updated.text.utf8))
        #expect(updatedRecord.sessionTopic == "AI Write Loop")
        #expect(updatedRecord.tags == ["ch1", "reviewed"])
        #expect(updatedRecord.verbatimText == "  verbatim code\nlet x = 1")

        let noted = try await callTool(
            22,
            name: "append_snippet_note",
            argsJSON: #"{"id":"\#(createdRecord.id)","note":"Key takeaway verified.","author":"Codex"}"#
        )
        #expect(!noted.isError)
        let notedRecord = try decoder.decode(SnippetRecord.self, from: Data(noted.text.utf8))
        #expect(notedRecord.notes.count == 1)
        #expect(notedRecord.notes[0].author == "Codex")
        #expect(notedRecord.notes[0].content == "Key takeaway verified.")

        let emptyPatchErr = try await callTool(
            23,
            name: "update_snippet_metadata",
            argsJSON: #"{"id":"\#(createdRecord.id)"}"#
        )
        #expect(emptyPatchErr.isError)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let runTask = Task {
            await CLIRunner.run(
                arguments: ["coding-rewind", "mcp", "--data-dir", paths.dataDirectoryURL.path],
                environment: [StoragePaths.aiAccessEnvironmentKey: "corrupted_mode_value"],
                now: { SnippetCLIFixtures.fixedNow },
                inputFD: inPipe.fileHandleForReading.fileDescriptor,
                mcpOutputFD: outPipe.fileHandleForWriting.fileDescriptor,
                repositoryFactory: { _, _, _ in backend }
            )
        }
        let failClosedCalls = [
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_snippets","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_snippet","arguments":{"text":"must fail closed"}}}"#
        ].joined(separator: "\n") + "\n"
        _ = CLIRunner.writeUTF8(failClosedCalls, to: inPipe.fileHandleForWriting.fileDescriptor)
        try? inPipe.fileHandleForWriting.close()
        let runnerExit = await runTask.value
        try? outPipe.fileHandleForWriting.close()
        try? inPipe.fileHandleForReading.close()
        #expect(runnerExit == 0)

        let respLines = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
        #expect(respLines.count == 2)
        if case .object(let firstObj) = try JSONValue.decode(from: Data(respLines[0].utf8)),
           case .object(let firstRes) = firstObj["result"] {
            #expect(firstRes["isError"] == .bool(false))
        } else {
            Issue.record("Expected read tool to succeed under fail-closed env")
        }
        if case .object(let secondObj) = try JSONValue.decode(from: Data(respLines[1].utf8)),
           case .object(let secondRes) = secondObj["result"] {
            #expect(secondRes["isError"] == .bool(true))
        } else {
            Issue.record("Expected write tool to fail closed under unrecognized CODING_REWIND_AI_ACCESS")
        }
    }

    @Test("CLIParser and CLIRunner support create, update, and note with --text, --stdin, --json, and human Markdown")
    func cliCreateUpdateAndNoteParsingAndExecution() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let parsedCreate = try CLIParser.parse(arguments: [
            "coding-rewind", "create",
            "--text", "Inline body",
            "--title", "Draft Title",
            "--session", "Session A",
            "--context", "Ctx A",
            "--keywords", "swift, mcp",
            "--tag", "#draft",
            "--tag", "v1",
            "--source", "agent",
            "--source-title", "Claude Synthesis",
            "--source-url", "conversation://abc-1",
            "--json"
        ])
        #expect(parsedCreate == .create(
            textSource: .inline("Inline body"),
            input: SnippetCreateInput(
                text: "Inline body",
                title: "Draft Title",
                sessionTopic: "Session A",
                contextSummary: "Ctx A",
                keywords: ["swift", "mcp"],
                tags: ["draft", "v1"],
                sourcePlatform: "agent",
                sourceTitle: "Claude Synthesis",
                sourceURL: "conversation://abc-1"
            ),
            dataDir: nil,
            json: true
        ))

        let parsedUpdate = try CLIParser.parse(arguments: [
            "coding-rewind", "update", "memos/rw-42",
            "--title", "Updated Title",
            "--add-tag", "keep",
            "--remove-tag", "#old",
            "--unarchive",
            "--json"
        ])
        #expect(parsedUpdate == .update(
            id: "rw-42",
            patch: SnippetMetadataPatch(
                title: "Updated Title",
                addTags: ["keep"],
                removeTags: ["old"],
                archived: false
            ),
            dataDir: nil,
            json: true
        ))

        let parsedNote = try CLIParser.parse(arguments: [
            "coding-rewind", "note", "memos/rw-42", "--stdin", "--author", "Antigravity"
        ])
        #expect(parsedNote == .note(
            id: "rw-42",
            textSource: .stdin,
            author: "Antigravity",
            dataDir: nil,
            json: false
        ))

        for invalidArgs in [
            ["coding-rewind", "create"],
            ["coding-rewind", "create", "--text", "a", "--stdin"],
            ["coding-rewind", "create", "--text", "   "],
            ["coding-rewind", "create", "--text", "ok", "--tag", "rewind/ready"],
            ["coding-rewind", "create", "--text", "ok", "--tag", "source/macos"],
            ["coding-rewind", "update", "rw-1"],
            ["coding-rewind", "update", "rw-1", "--archive", "--unarchive"],
            ["coding-rewind", "note", "rw-1"],
            ["coding-rewind", "note", "rw-1", "--text", "a", "--stdin"]
        ] {
            #expect(throws: CLIValidationError.self) {
                _ = try CLIParser.parse(arguments: invalidArgs)
            }
        }

        let backend = FakeSnippetBackend(records: SnippetCLIFixtures.makeSampleRecords())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let stdinMarkdown = "  Indented line\n\n```swift\nlet exact = \"汉字\"\n```"
        let createPipe = Pipe()
        _ = CLIRunner.writeUTF8(stdinMarkdown, to: createPipe.fileHandleForWriting.fileDescriptor)
        try createPipe.fileHandleForWriting.close()

        let createOut = OutputCollector()
        let createErr = OutputCollector()
        let createExit = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create", "--stdin",
                "--tag", "loop",
                "--data-dir", dir.path,
                "--json"
            ],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            inputFD: createPipe.fileHandleForReading.fileDescriptor,
            writeStdout: createOut.append,
            writeStderr: createErr.append,
            repositoryFactory: { _, _, _ in backend }
        )
        try? createPipe.fileHandleForReading.close()
        #expect(createExit == 0)
        #expect(createErr.value().isEmpty)
        let createdRecord = try decoder.decode(SnippetRecord.self, from: Data(createOut.value().utf8))
        #expect(createdRecord.status == .pending)
        #expect(createdRecord.sourcePlatform == "agent")
        #expect(createdRecord.tags == ["loop"])
        #expect(createdRecord.verbatimText == stdinMarkdown)

        let updateOut = OutputCollector()
        let updateExit = await CLIRunner.run(
            arguments: [
                "coding-rewind", "update", createdRecord.id,
                "--title", "Promoted Ready",
                "--keywords", "k1, k2",
                "--add-tag", "ready-tag",
                "--data-dir", dir.path,
                "--json"
            ],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: updateOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(updateExit == 0)
        let updatedRecord = try decoder.decode(SnippetRecord.self, from: Data(updateOut.value().utf8))
        #expect(updatedRecord.status == .ready)
        #expect(updatedRecord.title == "Promoted Ready")
        #expect(updatedRecord.keywords == ["k1", "k2"])
        #expect(updatedRecord.tags == ["loop", "ready-tag"])
        #expect(updatedRecord.verbatimText == stdinMarkdown)

        let notePipe = Pipe()
        _ = CLIRunner.writeUTF8("Conclusion via --stdin", to: notePipe.fileHandleForWriting.fileDescriptor)
        try notePipe.fileHandleForWriting.close()
        let noteHumanOut = OutputCollector()
        let noteExit = await CLIRunner.run(
            arguments: [
                "coding-rewind", "note", createdRecord.id,
                "--stdin", "--author", "Claude",
                "--data-dir", dir.path
            ],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            inputFD: notePipe.fileHandleForReading.fileDescriptor,
            writeStdout: noteHumanOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        try? notePipe.fileHandleForReading.close()
        #expect(noteExit == 0)
        #expect(noteHumanOut.value().contains("Appended note to snippet \(createdRecord.id)"))
        #expect(noteHumanOut.value().contains("### Notes"))
        #expect(noteHumanOut.value().contains("Conclusion via --stdin"))
    }

    @Test("CLIRunner enforces AI read_only gate (and fail-closed invalid env) across create, update, note, archive, delete, and place add while keeping list/search/get/place list active")
    func cliEnforcesReadOnlyAndFailClosedGateAcrossAllMutatingAndDeletingCommands() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let paths = try StoragePaths(
            dataDirectoryURL: dataDir,
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        try paths.saveAIAccessMode(.readOnly)

        let backend = FakeSnippetBackend(records: SnippetCLIFixtures.makeSampleRecords())
        let expectedMsg = try #require(RewindError.aiWriteDisabled.errorDescription)

        for readArgs in [
            ["coding-rewind", "list", "--data-dir", dataDir.path, "--json"],
            ["coding-rewind", "search", "actor", "--data-dir", dataDir.path, "--json"],
            ["coding-rewind", "get", "rw-recent-ready", "--data-dir", dataDir.path, "--json"],
            ["coding-rewind", "place", "list", "--data-dir", dataDir.path, "--json"]
        ] {
            let out = OutputCollector()
            let err = OutputCollector()
            let code = await CLIRunner.run(
                arguments: readArgs,
                environment: [:],
                now: { SnippetCLIFixtures.fixedNow },
                writeStdout: out.append,
                writeStderr: err.append,
                repositoryFactory: { _, _, _ in backend }
            )
            #expect(code == 0, "Expected \(readArgs) to succeed in read_only mode")
            #expect(err.value().isEmpty)
        }

        let blockedCommands: [[String]] = [
            ["coding-rewind", "create", "--text", "blocked", "--git-file", "missing.swift", "--git-root", dir.path, "--data-dir", dataDir.path],
            ["coding-rewind", "link", "add", "rw-11", "answers", "rw-10", "--data-dir", dataDir.path],
            ["coding-rewind", "link", "remove", "rw-11", "answers", "rw-10", "--data-dir", dataDir.path],
            ["coding-rewind", "create", "--text", "blocked", "--data-dir", dataDir.path],
            ["coding-rewind", "create", "--stdin", "--data-dir", dataDir.path],
            ["coding-rewind", "update", "rw-recent-ready", "--title", "Blocked", "--data-dir", dataDir.path],
            ["coding-rewind", "note", "rw-recent-ready", "--text", "blocked", "--data-dir", dataDir.path],
            ["coding-rewind", "note", "rw-recent-ready", "--stdin", "--data-dir", dataDir.path],
            ["coding-rewind", "archive", "rw-recent-ready", "--data-dir", dataDir.path],
            ["coding-rewind", "delete", "rw-recent-ready", "--prepare", "--data-dir", dataDir.path],
            ["coding-rewind", "delete", "rw-recent-ready", "--yes", "--data-dir", dataDir.path],
            ["coding-rewind", "place", "add", "--kind", "project", "--slug", "blocked", "--title", "Blocked", "--data-dir", dataDir.path]
        ]

        let pipe = Pipe()
        let unread = Data("must remain unread".utf8)
        try pipe.fileHandleForWriting.write(contentsOf: unread)
        try pipe.fileHandleForWriting.close()
        defer { try? pipe.fileHandleForReading.close() }

        for args in blockedCommands {
            let out = OutputCollector()
            let err = OutputCollector()
            let code = await CLIRunner.run(
                arguments: args,
                environment: [:],
                now: { SnippetCLIFixtures.fixedNow },
                inputFD: pipe.fileHandleForReading.fileDescriptor,
                writeStdout: out.append,
                writeStderr: err.append,
                repositoryFactory: { _, _, _ in
                    Issue.record("Read-only denial must precede repository initialization")
                    return backend
                }
            )
            #expect(code == 3, "Expected \(args) to fail closed with exit 3 in read_only mode before reading stdin")
            #expect(out.value().isEmpty)
            #expect(err.value().contains(expectedMsg))
        }

        #expect(try pipe.fileHandleForReading.readToEnd() == unread)

        try paths.saveAIAccessMode(.readWrite)
        for envVal in ["read_only", "corrupted_unexpected_mode"] {
            let err = OutputCollector()
            let code = await CLIRunner.run(
                arguments: ["coding-rewind", "delete", "rw-recent-ready", "--yes", "--data-dir", dataDir.path],
                environment: [StoragePaths.aiAccessEnvironmentKey: envVal],
                now: { SnippetCLIFixtures.fixedNow },
                writeStdout: { _ in },
                writeStderr: err.append,
                repositoryFactory: { _, _, _ in backend }
            )
            #expect(code == 3, "Expected \(envVal) environment override to fail closed with exit 3 even when config.json is read_write")
            #expect(err.value().contains(expectedMsg))
        }

        #expect(await backend.recordedCreateInputs.isEmpty)
        #expect(await backend.recordedUpdateCalls.isEmpty)
        #expect(await backend.recordedNoteCalls.isEmpty)
        #expect(await backend.recordedArchiveIDs.isEmpty)
        #expect(await backend.recordedUpsertPlaces.isEmpty)
    }

    @Test("CLIParser and CLIRunner support --color, --clear-color, --step-index, --turn-index, and --role across list, search, create, and update")
    func cliColorAndAnchorFlagsParsingValidationAndEndToEnd() async throws {
        #expect(try SnippetFilterParser.parseColor("amber") == .amber)
        #expect(try SnippetFilterParser.parseColor("BLUE") == .blue)
        #expect(try SnippetFilterParser.parseColor("#color/rose") == .rose)
        #expect(try SnippetFilterParser.parseNonNegativeInt("0", fieldName: "--step-index") == 0)
        #expect(try SnippetFilterParser.parseNonNegativeInt("12", fieldName: "--step-index") == 12)
        #expect(try SnippetFilterParser.parseMessageRole("USER") == .user)
        #expect(try SnippetFilterParser.parseMessageRole("assistant") == .assistant)

        let listColor = try CLIParser.parse(arguments: ["coding-rewind", "list", "--color", "amber", "--json"])
        #expect(listColor == .list(
            query: SnippetQuery(windowHours: 72, status: .active, color: .amber, limit: 50),
            dataDir: nil,
            json: true
        ))

        let searchColor = try CLIParser.parse(arguments: ["coding-rewind", "search", "actor", "--color=green"])
        #expect(searchColor == .search(
            query: SnippetQuery(windowHours: nil, status: .active, searchText: "actor", color: .green, limit: 50),
            dataDir: nil,
            json: false
        ))

        let createAnchoredColor = try CLIParser.parse(arguments: [
            "coding-rewind", "create",
            "--text", "Anchored clip body",
            "--color", "amber",
            "--step-index", "12",
            "--turn-index", "3",
            "--role", "assistant",
            "--source", "antigravity",
            "--source-title", "AGY Chat",
            "--source-url", "conversation://canvas-1",
            "--json"
        ])
        #expect(createAnchoredColor == .create(
            textSource: .inline("Anchored clip body"),
            input: SnippetCreateInput(
                text: "Anchored clip body",
                color: .amber,
                sourcePlatform: "antigravity",
                sourceTitle: "AGY Chat",
                sourceURL: "conversation://canvas-1",
                messageAnchor: MessageAnchor(stepIndex: 12, turnIndex: 3, role: .assistant)
            ),
            dataDir: nil,
            json: true
        ))

        let updateSetColor = try CLIParser.parse(arguments: [
            "coding-rewind", "update", "rw-1", "--color", "purple", "--json"
        ])
        #expect(updateSetColor == .update(
            id: "rw-1",
            patch: SnippetMetadataPatch(
                addTags: ["color/purple"],
                removeTags: ["color/amber", "color/blue", "color/green", "color/rose"]
            ),
            dataDir: nil,
            json: true
        ))

        let updateClearColor = try CLIParser.parse(arguments: [
            "coding-rewind", "update", "rw-1", "--clear-color", "--json"
        ])
        #expect(updateClearColor == .update(
            id: "rw-1",
            patch: SnippetMetadataPatch(removeTags: SnippetColor.allTags),
            dataDir: nil,
            json: true
        ))

        for badArgs in [
            ["coding-rewind", "list", "--color", "yellow"],
            ["coding-rewind", "search", "q", "--color", ""],
            ["coding-rewind", "create", "--text", "x", "--color", "invalid"],
            ["coding-rewind", "create", "--text", "x", "--step-index", "-1"],
            ["coding-rewind", "create", "--text", "x", "--step-index", "abc"],
            ["coding-rewind", "create", "--text", "x", "--turn-index", "-2"],
            ["coding-rewind", "create", "--text", "x", "--role", "system"],
            ["coding-rewind", "update", "rw-1", "--color", "blue", "--clear-color"],
            ["coding-rewind", "update", "rw-1", "--clear-color=true"],
            ["coding-rewind", "update", "rw-1", "--color", "cyan"]
        ] {
            #expect(throws: CLIValidationError.self) {
                _ = try CLIParser.parse(arguments: badArgs)
            }
        }

        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = FakeSnippetBackend(records: SnippetCLIFixtures.makeSampleRecords())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let createOut = OutputCollector()
        let createExit = await CLIRunner.run(
            arguments: [
                "coding-rewind", "create",
                "--text", "Canvas button clip",
                "--title", "Canvas Highlight",
                "--tag", "keep-tag",
                "--color", "amber",
                "--step-index", "12",
                "--turn-index", "3",
                "--role", "assistant",
                "--source", "antigravity",
                "--source-title", "AGY Session",
                "--source-url", "conversation://canvas-99",
                "--data-dir", dir.path,
                "--json"
            ],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: createOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(createExit == 0)
        let created = try decoder.decode(SnippetRecord.self, from: Data(createOut.value().utf8))
        #expect(created.color == .amber)
        #expect(created.tags == ["keep-tag", "color/amber"])
        #expect(created.messageAnchor == MessageAnchor(stepIndex: 12, turnIndex: 3, role: .assistant))
        #expect(created.verbatimText == "Canvas button clip")

        let listAmberOut = OutputCollector()
        let listAmberExit = await CLIRunner.run(
            arguments: ["coding-rewind", "list", "--color", "amber", "--data-dir", dir.path, "--json"],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: listAmberOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(listAmberExit == 0)
        let amberResults = try decoder.decode(SnippetQueryResult.self, from: Data(listAmberOut.value().utf8))
        #expect(amberResults.snippets.map(\.id) == [created.id])

        let listBlueOut = OutputCollector()
        let listBlueExit = await CLIRunner.run(
            arguments: ["coding-rewind", "list", "--color", "blue", "--data-dir", dir.path, "--json"],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: listBlueOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(listBlueExit == 0)
        let blueResults = try decoder.decode(SnippetQueryResult.self, from: Data(listBlueOut.value().utf8))
        #expect(blueResults.snippets.isEmpty)

        let updateColorOut = OutputCollector()
        let updateColorExit = await CLIRunner.run(
            arguments: ["coding-rewind", "update", created.id, "--color", "purple", "--data-dir", dir.path, "--json"],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: updateColorOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(updateColorExit == 0)
        let switched = try decoder.decode(SnippetRecord.self, from: Data(updateColorOut.value().utf8))
        #expect(switched.color == .purple)
        #expect(switched.tags.filter { SnippetColor.isColorNamespaceTag($0) } == ["color/purple"])
        #expect(switched.tags.contains("keep-tag"))
        #expect(switched.messageAnchor == MessageAnchor(stepIndex: 12, turnIndex: 3, role: .assistant))
        #expect(SnippetFormatter.formatSnippetDetailMarkdown(switched).contains("- Color: purple"))

        let clearColorOut = OutputCollector()
        let clearColorExit = await CLIRunner.run(
            arguments: ["coding-rewind", "update", created.id, "--clear-color", "--data-dir", dir.path, "--json"],
            environment: [:],
            now: { SnippetCLIFixtures.fixedNow },
            writeStdout: clearColorOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(clearColorExit == 0)
        let cleared = try decoder.decode(SnippetRecord.self, from: Data(clearColorOut.value().utf8))
        #expect(cleared.color == nil)
        #expect(cleared.tags.filter { SnippetColor.isColorNamespaceTag($0) }.isEmpty)
        #expect(cleared.tags.contains("keep-tag"))
        #expect(!SnippetFormatter.formatSnippetDetailMarkdown(cleared).contains("- Color:"))
    }
}
