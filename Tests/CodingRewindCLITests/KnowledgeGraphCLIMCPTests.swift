// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Foundation
import Testing

@Suite("Knowledge Graph CLI & MCP Suite")
struct KnowledgeGraphCLIMCPTests {
    private func callMCP(
        _ server: MCPServer,
        name: String,
        argumentsJSON: String
    ) async throws -> (isError: Bool, text: String) {
        let req = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(argumentsJSON)}}"#
        let data = try #require(await server.handleLine(Data(req.utf8)))
        let decoded = try JSONValue.decode(from: data)
        guard case .object(let env) = decoded,
              case .object(let res) = env["result"],
              case .bool(let isError) = res["isError"],
              case .array(let content) = res["content"],
              case .object(let first) = content.first,
              case .string(let text) = first["text"] else {
            throw CLIValidationError("Unexpected MCP response: \(decoded)")
        }
        return (isError, text)
    }

    @Test("MCP apply_knowledge_graph validates atomically, enforces read_only, and list_knowledge_tensions stays readable")
    func mcpKnowledgeGraphAndTensionsEndToEnd() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let records = [
            SnippetRecord(
                id: "rw-q1",
                status: .ready,
                sourcePlatform: "antigravity",
                title: "Should links live in blockquote?",
                sourceTitle: "Antigravity",
                verbatimText: "Where should directed links live?",
                createdAt: now.addingTimeInterval(-3600),
                dataOrigin: .remote,
                tags: ["project/coding-rewind"]
            ),
            SnippetRecord(
                id: "rw-c1",
                status: .ready,
                sourcePlatform: "dsh",
                title: "Blockquote links avoid N+1",
                sourceTitle: "DSH",
                verbatimText: "Store > **Link:** in the top blockquote.",
                createdAt: now.addingTimeInterval(-1800),
                dataOrigin: .remote,
                tags: ["project/coding-rewind"]
            )
        ]
        let backend = FakeSnippetBackend(records: records)
        let rwServer = MCPServer(repositoryProvider: { backend }, accessModeProvider: { .readWrite }, now: { now })
        let roServer = MCPServer(repositoryProvider: { backend }, accessModeProvider: { .readOnly }, now: { now })

        let badCall = try await callMCP(
            rwServer,
            name: "apply_knowledge_graph",
            argumentsJSON: #"{"set_roles":[{"clip_id":"rw-q1","role":"question"}],"add_links":[{"source_id":"rw-c1","target_id":"rw-ghost","kind":"answers"}]}"#
        )
        #expect(badCall.isError)
        #expect(try await backend.getSnippet(id: "rw-q1", includeContext: false, now: now).role == nil)

        let selfLoop = try await callMCP(
            rwServer,
            name: "apply_knowledge_graph",
            argumentsJSON: #"{"add_links":[{"source_id":"rw-c1","target_id":"rw-c1","kind":"supports"}]}"#
        )
        #expect(selfLoop.isError)

        let roBlocked = try await callMCP(
            roServer,
            name: "apply_knowledge_graph",
            argumentsJSON: #"{"set_roles":[{"clip_id":"rw-q1","role":"question"}]}"#
        )
        #expect(roBlocked.isError)
        #expect(roBlocked.text.localizedCaseInsensitiveContains("read_only"))

        let okApply = try await callMCP(
            rwServer,
            name: "apply_knowledge_graph",
            argumentsJSON: #"{"set_roles":[{"clip_id":"rw-q1","role":"question"},{"clip_id":"rw-c1","role":"claim"}],"add_links":[{"source_id":"rw-c1","target_id":"rw-q1","kind":"answers","rationale":"Confirmed via Memos proto"}]}"#
        )
        #expect(!okApply.isError, "\(okApply.text)")

        let updatedQ = try await backend.getSnippet(id: "rw-q1", includeContext: false, now: now)
        let updatedC = try await backend.getSnippet(id: "rw-c1", includeContext: false, now: now)
        #expect(updatedQ.role == .question)
        #expect(updatedC.role == .claim)
        #expect(updatedC.links == [SnippetLink(kind: .answers, targetID: "rw-q1", rationale: "Confirmed via Memos proto")])

        let tensionsCall = try await callMCP(
            roServer,
            name: "list_knowledge_tensions",
            argumentsJSON: #"{"place":"project/coding-rewind"}"#
        )
        #expect(!tensionsCall.isError, "\(tensionsCall.text)")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tensionsResult = try decoder.decode(KnowledgeTensionsResult.self, from: Data(tensionsCall.text.utf8))
        #expect(tensionsResult.tensions.map(\.kind) == [.answeredOpenQuestion, .unsupportedClaim])

        let createSynth = try await callMCP(
            rwServer,
            name: "create_snippet",
            argumentsJSON: #"{"text":"Synthesized architecture decision.","title":"Synthesis","snippet_role":"decision","links":[{"target_id":"rw-c1","kind":"derives-from","rationale":"Based on blockquote analysis"}]}"#
        )
        #expect(!createSynth.isError, "\(createSynth.text)")
        let synthRecord = try decoder.decode(SnippetRecord.self, from: Data(createSynth.text.utf8))
        #expect(synthRecord.role == .decision)
        #expect(synthRecord.links == [SnippetLink(kind: .derivesFrom, targetID: "rw-c1", rationale: "Based on blockquote analysis")])
    }

    @Test("CLI link add/remove, tensions, and --snippet-role options work and honor read_only")
    func cliLinkAndTensionsSubcommands() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let records = [
            SnippetRecord(
                id: "rw-10",
                status: .ready,
                sourcePlatform: "antigravity",
                title: "Question 10",
                sourceTitle: "Antigravity",
                verbatimText: "How fast?",
                createdAt: now.addingTimeInterval(-1000),
                dataOrigin: .remote,
                tags: ["role/question"]
            ),
            SnippetRecord(
                id: "rw-11",
                status: .ready,
                sourcePlatform: "dsh",
                title: "Evidence 11",
                sourceTitle: "DSH",
                verbatimText: "Under 1ms locally.",
                createdAt: now.addingTimeInterval(-500),
                dataOrigin: .remote,
                tags: ["role/evidence"]
            )
        ]
        let backend = FakeSnippetBackend(records: records)

        let stdout = OutputCollector()
        let stderr = OutputCollector()
        let addExit = await CLIRunner.run(
            arguments: [
                "coding-rewind", "link", "add", "rw-11", "answers", "rw-10",
                "--rationale", "Benchmarked", "--json", "--data-dir", dir.path
            ],
            environment: [:],
            now: { now },
            writeStdout: { stdout.append($0) },
            writeStderr: { stderr.append($0) },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(addExit == 0, "stderr: \(stderr.value())")
        let linked = try await backend.getSnippet(id: "rw-11", includeContext: false, now: now)
        #expect(linked.links == [SnippetLink(kind: .answers, targetID: "rw-10", rationale: "Benchmarked")])

        let roErr = OutputCollector()
        let blockedRemove = await CLIRunner.run(
            arguments: [
                "coding-rewind", "link", "remove", "rw-11", "answers", "rw-10",
                "--data-dir", dir.path
            ],
            environment: ["CODING_REWIND_AI_ACCESS": "read_only"],
            now: { now },
            writeStdout: { _ in },
            writeStderr: { roErr.append($0) },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(blockedRemove == 1)
        #expect(roErr.value().localizedCaseInsensitiveContains("read_only"))

        let tensionsOut = OutputCollector()
        let tensionsExit = await CLIRunner.run(
            arguments: ["coding-rewind", "tensions", "--json", "--data-dir", dir.path],
            environment: ["CODING_REWIND_AI_ACCESS": "read_only"],
            now: { now },
            writeStdout: { tensionsOut.append($0) },
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in backend }
        )
        #expect(tensionsExit == 0)
        #expect(tensionsOut.value().contains("answered_open_question"))
    }
}
