// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Foundation
import os
import Testing

struct MCPParitySlice2Tests {
    private func send(_ server: MCPServer, _ request: String) async throws -> JSONValue {
        let data = try #require(await server.handleLine(Data(request.utf8)))
        return try JSONValue.decode(from: data)
    }

    private func result(_ value: JSONValue) throws -> (Bool, String) {
        guard case .object(let envelope) = value, case .object(let result) = envelope["result"],
              case .bool(let isError) = result["isError"], case .array(let content) = result["content"],
              case .object(let item) = content.first, case .string(let text) = item["text"] else {
            throw CLIValidationError("Missing tool result")
        }
        return (isError, text)
    }

    @Test
    func toolParityAndValidation() async throws {
        let backend = FakeSnippetBackend(records: SnippetCLIFixtures.makeSampleRecords())
        let server = MCPServer(repositoryProvider: { backend })
        let readonly = MCPServer(repositoryProvider: { backend }, accessModeProvider: { .readOnly })
        let tools = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        guard case .object(let envelope) = tools, case .object(let result) = envelope["result"],
              case .array(let entries) = result["tools"] else { throw CLIValidationError("Missing tool list") }
        let names = entries.compactMap { entry -> String? in
            guard case .object(let object) = entry, case .string(let name) = object["name"] else { return nil }
            return name
        }
        #expect(Set(names) == [
            "list_snippets", "search_snippets", "get_snippet", "archive_snippet", "create_snippet",
            "update_snippet_metadata", "append_snippet_note", "list_places", "upsert_place",
            "apply_knowledge_graph", "list_knowledge_tensions", "triage_duplicates"
        ])
        let blocked = try await call(readonly, "upsert_place", #"{"kind":"project","slug":"swift","title":"Swift"}"#)
        #expect(blocked.0)
        #expect(blocked.1.localizedCaseInsensitiveContains("read_only"))
        for (name, args) in [
            ("list_snippets", #"{"place":"project/swift","color":"blue","conversation_id":"example"}"#),
            ("search_snippets", #"{"query":"swift","unplaced":true,"color":"blue","conversation_id":"example"}"#),
            ("create_snippet", #"{"text":"  original\n","color":"blue","step_index":1,"turn_index":2,"role":"assistant"}"#),
            ("update_snippet_metadata", #"{"id":"rw-recent-ready","clear_color":true}"#)
        ] {
            let response = try await call(server, name, args)
            #expect(!response.0, "\(name): \(response.1)")
        }
        let queries = await backend.recordedListQueries
        #expect(queries.first?.place?.tag == "project/swift")
        #expect(queries.last?.unplaced == true)
        #expect(queries.allSatisfy { $0.color == .blue && $0.conversationID == "example" })
        let created = try #require(await backend.recordedCreateInputs.last)
        #expect(created.color == .blue)
        #expect(created.messageAnchor == MessageAnchor(stepIndex: 1, turnIndex: 2, role: .assistant))
        #expect(Array(created.text.utf8) == Array("  original\n".utf8))
        #expect(await backend.recordedUpdateCalls.last?.patch.removeTags == SnippetColor.allTags)
    }

    @Test
    func conversationFilterFindsClipSixtyBeforeLimit() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = SnippetCLIFixtures.fixedNow
        let memos = (1...60).map { index in
            MemoWireDTO(name: "memos/clip-\(index)", content: """
                #rewind/ready #source/antigravity

                > **Source:** [Chat](\(index == 60 ? "DSH-SESSION://Target" : "conversation://other"))

                swift actor
                """, createTime: ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(index))))
        }
        let payload = try JSONEncoder().encode(["memos": memos])
        let memosServer = try LoopbackMemosHTTPServer { _ in (200, payload) }
        defer { memosServer.shutdown() }
        let env = environment(memosServer)
        for arguments in [["list"], ["search", "swift actor"]] {
            let output = OSAllocatedUnfairLock(initialState: "")
            let exit = await CLIRunner.run(
                arguments: ["coding-rewind"] + arguments + ["--conversation-id", "target", "--limit", "50", "--json", "--data-dir", dir.path],
                environment: env, now: { now }, writeStdout: { value in output.withLock { $0 += value } }, writeStderr: { _ in }
            )
            #expect(exit == 0)
            if exit == 0 {
                let data = output.withLock { Data($0.utf8) }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                #expect(try decoder.decode(SnippetQueryResult.self, from: data).snippets.map(\.id) == ["clip-60"])
            }
        }
    }

    @Test
    func sessionSharesOneScanAndInvalidatesAfterWrite() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let empty = Data(#"{"memos":[]}"#.utf8)
        let place = try JSONEncoder().encode(MemoWireDTO(
            name: "memos/pl-p-swift", content: MemosWireFormat.formatPlaceMemo(PlaceRecord(
                ref: try #require(PlaceRef(tag: "project/swift")), title: "Swift", archived: true
            ))
        ))
        let memosServer = try LoopbackMemosHTTPServer { request in
            if request.target.hasPrefix("/api/memos?") && request.method == "GET" {
                requests.withLock { $0.append("scan") }
                return (200, empty)
            }
            if request.method == "POST" {
                let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                #expect(body?["visibility"] as? String == "PRIVATE")
                requests.withLock { $0.append("write") }
                return (200, place)
            }
            return (404, Data())
        }
        defer { memosServer.shutdown() }
        let input = Pipe()
        let output = Pipe()
        let frames = [
            request("list_places", "{}"), request("list_snippets", "{}"),
            request("search_snippets", #"{"query":"swift"}"#),
            request("upsert_place", #"{"kind":"project","slug":"swift","title":"Swift","aliases":["并发"],"external_ref":"ref","archived":true}"#),
            request("list_places", #"{"include_archived":true}"#)
        ]
        try input.fileHandleForWriting.write(contentsOf: Data(frames.joined(separator: "\n").appending("\n").utf8))
        try input.fileHandleForWriting.close()
        let exit = await CLIRunner.run(
            arguments: ["coding-rewind", "mcp", "--data-dir", dir.path],
            environment: environment(memosServer),
            inputFD: input.fileHandleForReading.fileDescriptor,
            mcpOutputFD: output.fileHandleForWriting.fileDescriptor
        )
        try output.fileHandleForWriting.close()
        let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        let results = try lines.map { try result(JSONValue.decode(from: Data($0.utf8))) }
        #expect(exit == 0)
        #expect(results.map { $0.0 } == Array(repeating: false, count: frames.count))
        #expect(requests.withLock { $0 } == ["scan", "write", "scan"])
    }

    private func environment(_ server: LoopbackMemosHTTPServer) -> [String: String] {
        [
            StoragePaths.qaEnvironmentKey: "1",
            StoragePaths.memosURLEnvironmentKey: server.baseURLString,
            StoragePaths.memosTokenEnvironmentKey: "fixture"
        ]
    }

    private func request(_ name: String, _ arguments: String) -> String {
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#
    }

    private func call(_ server: MCPServer, _ name: String, _ arguments: String) async throws -> (Bool, String) {
        try await result(send(server, request(name, arguments)))
    }
}

extension MCPParitySlice2Tests {
    @Test
    func conflictingWindowsAndBlankSources() async throws {
        #expect {
            try CLIParser.parse(arguments: ["coding-rewind", "list", "--status", "bad", "--window", "bad"])
        } throws: { error in
            error.localizedDescription.contains("status")
        }
        for command in [["list"], ["search", "swift"], ["tensions"]] {
            for flags in [["--window", "all", "--window-hours", "24"], ["--window-hours=24", "--window=all"]] {
                #expect(throws: CLIValidationError.self) {
                    try CLIParser.parse(arguments: ["coding-rewind"] + command + flags)
                }
            }
        }

        let backend = FakeSnippetBackend(records: [])
        let server = MCPServer(repositoryProvider: { backend })
        for (name, args) in [
            ("list_snippets", #"{"source":""}"#),
            ("search_snippets", #"{"query":"swift","source":" \t "}"#),
            ("create_snippet", #"{"text":"swift","source":" \n "}"#)
        ] {
            let (failed, text) = try await call(server, name, args)
            #expect(failed && text.contains("source"))
        }
        #expect(await backend.recordedListQueries.isEmpty)
        #expect(await backend.recordedCreateInputs.isEmpty)
    }

    @Test
    func placeFieldsNormalizedBeforePersistence() async throws {
        let command = ["coding-rewind", "place", "add", "--kind", "project", "--slug", "swift", "--title", "Swift"]
        let fields = #""kind":"project","slug":"swift","title":"Swift""#
        let backend = FakeSnippetBackend(records: [])
        let server = MCPServer(repositoryProvider: { backend })
        for (flag, field) in [("--alias", #""aliases":["ok"," \t"]"#), ("--ref", #""external_ref":" \n""#)] {
            #expect(throws: CLIValidationError.self) {
                try CLIParser.parse(arguments: command + [flag, " \t"])
            }
            let response = try await call(server, "upsert_place", "{\(fields),\(field)}")
            #expect(response.0)
        }

        let cli = try CLIParser.parse(arguments: command + ["--alias", " A ", "--alias", "B\n", "--ref", " X "])
        guard case .placeAdd(let place, _, _) = cli else { throw CLIValidationError("Expected place add") }
        #expect(place.aliases == ["A", "B"])
        #expect(place.externalRef == "X")
        let response = try await call(server, "upsert_place", #"{\#(fields),"aliases":[" A ","B\n"],"external_ref":" X "}"#)
        #expect(!response.0)
        #expect(await backend.recordedUpsertPlaces == [place])
    }

    @Test
    func declaredToolKeysAndReadOnlyGatePrecedeArgumentParsing() async throws {
        let writes: Set<String> = [
            "create_snippet", "update_snippet_metadata", "append_snippet_note",
            "archive_snippet", "upsert_place", "apply_knowledge_graph"
        ]
        let backend = FakeSnippetBackend(records: [])
        let server = MCPServer(repositoryProvider: {
            Issue.record("Rejected arguments must not initialize the repository")
            return backend
        })
        let readonly = MCPServer(repositoryProvider: {
            Issue.record("Read-only denial must precede repository initialization")
            return backend
        }, accessModeProvider: { .readOnly })

        for entry in MCPServer.toolDefinitions {
            guard case .object(let tool) = entry, case .string(let name) = tool["name"],
                  case .object(let schema) = tool["inputSchema"], case .object(let properties) = schema["properties"],
                  case .object(let annotations) = tool["annotations"] else { throw CLIValidationError("Missing schema") }
            #expect(annotations["readOnlyHint"] == .bool(!writes.contains(name)))
            // The unknown key sorts after every declared key, so a missing allowlist entry fails first.
            let keys = properties.keys.sorted() + ["zz_unknown"]
            let args = "{" + keys.map { "\"\($0)\":null" }.joined(separator: ",") + "}"
            let (failed, text) = try await call(server, name, args)
            #expect(failed && text.contains("Unknown argument 'zz_unknown'"))
            let (denied, message) = try await call(readonly, name, args)
            #expect(denied)
            #expect(message.contains(writes.contains(name) ? "read_only_denied" : "Unknown argument 'zz_unknown'"))
        }
    }
}
