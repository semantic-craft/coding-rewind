// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Foundation
import Testing

private actor SleepStubRepository: SnippetQuerying {
    private var items: [MemorySleepInput]
    private let ledger: MemorySleepLedger
    private(set) var recordedTriageConfigs: [MemorySleepConfig] = []
    private(set) var recordedApplyConfigs: [MemorySleepConfig] = []
    private(set) var recordedUndoBatchIDs: [String] = []

    init(items: [MemorySleepInput], ledgerURL: URL) {
        self.items = items
        self.ledger = MemorySleepLedger(fileURL: ledgerURL)
    }

    func itemState(for memoName: String) -> String? {
        items.first(where: { $0.memoName == memoName })?.state
    }

    func listSnippets(_ query: SnippetQuery, now: Date) async throws -> SnippetQueryResult {
        throw CLIValidationError("unused in sleep test")
    }

    func getSnippet(id: String, includeContext: Bool, now: Date) async throws -> SnippetRecord {
        throw CLIValidationError("unused in sleep test")
    }

    func createSnippet(_ input: SnippetCreateInput, now: Date) async throws -> SnippetRecord {
        throw CLIValidationError("unused in sleep test")
    }

    func updateSnippetMetadata(id: String, patch: SnippetMetadataPatch, now: Date) async throws -> SnippetRecord {
        throw CLIValidationError("unused in sleep test")
    }

    func appendSnippetNote(id: String, input: SnippetNoteInput, now: Date) async throws -> SnippetRecord {
        throw CLIValidationError("unused in sleep test")
    }

    func archiveSnippet(id: String) async throws -> SnippetRecord {
        throw CLIValidationError("unused in sleep test")
    }

    func deleteSnippet(id: String) async throws -> SnippetDeletionResult {
        throw CLIValidationError("unused in sleep test")
    }

    func listPlaces(includeArchived: Bool) async throws -> PlaceListResult {
        throw CLIValidationError("unused in sleep test")
    }

    func upsertPlace(_ place: PlaceRecord) async throws -> PlaceRecord {
        throw CLIValidationError("unused in sleep test")
    }

    func applyKnowledgeGraph(_ input: KnowledgeGraphApplyInput, now: Date) async throws -> KnowledgeGraphApplyResult {
        throw CLIValidationError("unused in sleep test")
    }

    func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        now: Date
    ) async throws -> KnowledgeTensionsResult {
        throw CLIValidationError("unused in sleep test")
    }

    func triageDuplicates(_ config: MemorySleepConfig, now: Date) async throws -> MemorySleepReport {
        recordedTriageConfigs.append(config)
        let base = try MemorySleepEngine.analyze(inputs: items, config: config, now: now, environment: [:])
        return MemorySleepReport(
            generatedAt: base.generatedAt,
            olderThanHours: base.olderThanHours,
            similarityThreshold: base.similarityThreshold,
            maxClusterSize: base.maxClusterSize,
            summary: base.summary,
            clusters: base.clusters,
            dataTrust: "local_cache",
            readOnly: true
        )
    }

    func applyDuplicateTriage(_ config: MemorySleepConfig, now: Date) async throws -> MemorySleepApplyResult {
        recordedApplyConfigs.append(config)
        let report = try await triageDuplicates(config, now: now)
        var archived: [String] = []
        for cluster in report.clusters {
            for dup in cluster.duplicates {
                if let idx = items.firstIndex(where: { $0.memoName == dup.memoName }) {
                    let old = items[idx]
                    items[idx] = MemorySleepInput(
                        id: old.id,
                        memoName: old.memoName,
                        title: old.title,
                        sourcePlatform: old.sourcePlatform,
                        sourceURL: old.sourceURL,
                        verbatimText: old.verbatimText,
                        createdAt: old.createdAt,
                        noteCount: old.noteCount,
                        hasMetadata: old.hasMetadata,
                        state: "ARCHIVED",
                        isPlace: old.isPlace
                    )
                    archived.append(old.memoName)
                }
            }
        }
        let batchID: String?
        if archived.isEmpty {
            batchID = nil
        } else {
            let batch = try ledger.recordBatch(
                batchID: "sleep-batch-001",
                memoNames: archived,
                clusterCount: report.clusters.count,
                olderThanHours: config.olderThanHours,
                similarityThreshold: config.similarityThreshold,
                now: now
            )
            batchID = batch.batchID
        }
        return MemorySleepApplyResult(
            batchID: batchID,
            archivedMemoNames: archived,
            failed: [],
            report: report
        )
    }

    func undoDuplicateTriage(batchID: String, now: Date) async throws -> MemorySleepUndoResult {
        recordedUndoBatchIDs.append(batchID)
        guard let batch = try ledger.findBatch(id: batchID, now: now) else {
            throw RewindError.snippetNotFound(batchID)
        }
        if batch.undoneAt != nil {
            return MemorySleepUndoResult(batchID: batch.batchID, restoredMemoNames: [], alreadyRestored: true, failed: [])
        }
        var restored: [String] = []
        for memoName in batch.memoNames {
            if let idx = items.firstIndex(where: { $0.memoName == memoName }) {
                let old = items[idx]
                items[idx] = MemorySleepInput(
                    id: old.id,
                    memoName: old.memoName,
                    title: old.title,
                    sourcePlatform: old.sourcePlatform,
                    sourceURL: old.sourceURL,
                    verbatimText: old.verbatimText,
                    createdAt: old.createdAt,
                    noteCount: old.noteCount,
                    hasMetadata: old.hasMetadata,
                    state: "NORMAL",
                    isPlace: old.isPlace
                )
                restored.append(memoName)
            }
        }
        _ = try ledger.markUndone(batchID: batch.batchID, now: now)
        return MemorySleepUndoResult(batchID: batch.batchID, restoredMemoNames: restored, alreadyRestored: false, failed: [])
    }

    nonisolated func listSleepBatches(now: Date) throws -> [MemorySleepBatchRecord] {
        try ledger.loadBatches(now: now)
    }
}

@Suite("Memory Sleep CLI & MCP Suite")
struct MemorySleepCLIMCPTests {
    private func makeSampleInputs(now: Date) -> [MemorySleepInput] {
        [
            MemorySleepInput(
                id: "dup-anchor",
                memoName: "memos/dup-anchor",
                title: "Actor Isolation Anchor",
                sourcePlatform: "antigravity",
                sourceURL: "https://example.com/article?utm_source=x",
                verbatimText: "Swift actors isolate mutable state cleanly across concurrent tasks.",
                createdAt: now.addingTimeInterval(-120 * 3600),
                noteCount: 2,
                hasMetadata: true,
                state: "NORMAL"
            ),
            MemorySleepInput(
                id: "dup-copy",
                memoName: "memos/dup-copy",
                title: "Actor Isolation Copy",
                sourcePlatform: "antigravity",
                sourceURL: "https://example.com/article?fbclid=123",
                verbatimText: "Swift actors isolate mutable state cleanly across concurrent tasks.",
                createdAt: now.addingTimeInterval(-96 * 3600),
                noteCount: 0,
                hasMetadata: false,
                state: "NORMAL"
            ),
            MemorySleepInput(
                id: "unique-fresh",
                memoName: "memos/unique-fresh",
                title: "Recent Unique Note",
                sourcePlatform: "dsh",
                verbatimText: "Unrelated fresh snippet captured recently.",
                createdAt: now.addingTimeInterval(-12 * 3600),
                state: "NORMAL"
            )
        ]
    }

    private func decodeISO<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(text.utf8))
    }

    private func callMCP(
        _ server: MCPServer,
        name: String,
        argumentsJSON: String
    ) async throws -> (isError: Bool, text: String, structured: [String: JSONValue]?) {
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
        let structured: [String: JSONValue]?
        if case .object(let obj) = res["structuredContent"] {
            structured = obj
        } else {
            structured = nil
        }
        return (isError, text, structured)
    }

    @Test("sleep and triage-duplicates parsing, --help, validation bounds, and mutual exclusion")
    func parsingHelpValidationAndMutualExclusion() async throws {
        for subcommand in ["sleep", "triage-duplicates"] {
            let out = OutputCollector()
            let err = OutputCollector()
            let exit = await CLIRunner.run(
                arguments: ["coding-rewind", subcommand, "--help"],
                environment: [:],
                writeStdout: out.append,
                writeStderr: err.append
            )
            #expect(exit == 0)
            #expect(err.value().isEmpty)
            #expect(out.value().contains("coding-rewind \(subcommand)"))
        }

        let defaultSleep = try CLIParser.parse(arguments: ["coding-rewind", "sleep"])
        #expect(defaultSleep == .sleep(
            action: .triage(
                config: MemorySleepConfig(
                    olderThanHours: 72,
                    similarityThreshold: 0.85,
                    maxClusterSize: 50,
                    sourceFilter: nil,
                    includeArchived: false
                ),
                apply: false
            ),
            dataDir: nil,
            json: false
        ))

        let aliasSleep = try CLIParser.parse(arguments: [
            "coding-rewind", "triage-duplicates",
            "--older-than", "7d",
            "--threshold", "0.90",
            "--max-cluster-size", "12",
            "--source", "antigravity",
            "--include-archived",
            "--json"
        ])
        #expect(aliasSleep == .sleep(
            action: .triage(
                config: MemorySleepConfig(
                    olderThanHours: 168,
                    similarityThreshold: 0.90,
                    maxClusterSize: 12,
                    sourceFilter: "antigravity",
                    includeArchived: true
                ),
                apply: false
            ),
            dataDir: nil,
            json: true
        ))

        let allAge = try CLIParser.parse(arguments: ["coding-rewind", "sleep", "--older-than", "all"])
        #expect(allAge == .sleep(
            action: .triage(config: MemorySleepConfig(olderThanHours: 0), apply: false),
            dataDir: nil,
            json: false
        ))

        let invalidInvocations: [[String]] = [
            ["coding-rewind", "sleep", "--threshold", "0.79"],
            ["coding-rewind", "sleep", "--threshold", "0.995"],
            ["coding-rewind", "sleep", "--threshold", "nan"],
            ["coding-rewind", "sleep", "--threshold", "inf"],
            ["coding-rewind", "sleep", "--max-cluster-size", "1"],
            ["coding-rewind", "sleep", "--max-cluster-size", "51"],
            ["coding-rewind", "sleep", "--older-than", "0h"],
            ["coding-rewind", "sleep", "--older-than", "-2h"],
            ["coding-rewind", "sleep", "--apply", "--undo", "sleep-batch-001"],
            ["coding-rewind", "sleep", "--apply", "--batches"],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--batches"],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--older-than", "24h"],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--threshold", "0.85"],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--max-cluster-size", "10"],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--source", "web"],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--include-archived"],
            ["coding-rewind", "sleep", "--batches", "--older-than", "all"],
            ["coding-rewind", "sleep", "--batches", "--include-archived"],
            ["coding-rewind", "sleep", "--include-archived", "--apply"],
            ["coding-rewind", "sleep", "--apply", "--apply"],
            ["coding-rewind", "sleep", "--batches", "--batches"],
            ["coding-rewind", "sleep", "--include-archived", "--include-archived"],
            ["coding-rewind", "sleep", "--threshold", "0.85", "--threshold", "0.90"],
            ["coding-rewind", "sleep", "--unknown-flag"],
            ["coding-rewind", "sleep", "unexpected-positional"]
        ]
        for args in invalidInvocations {
            #expect(throws: CLIValidationError.self, "Expected validation error for \(args)") {
                try CLIParser.parse(arguments: args)
            }
        }
    }

    @Test("read_only allows sleep triage and --batches, while denying --apply and --undo with exit 3")
    func readOnlyAccessEnforcement() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledgerURL = dir.appendingPathComponent("sleep-batches.json")
        let repo = SleepStubRepository(items: makeSampleInputs(now: now), ledgerURL: ledgerURL)
        let roEnv = ["CODING_REWIND_AI_ACCESS": "read_only"]

        let triageOut = OutputCollector()
        let triageErr = OutputCollector()
        let triageExit = await CLIRunner.run(
            arguments: ["coding-rewind", "sleep", "--json", "--data-dir", dir.path],
            environment: roEnv,
            now: { now },
            writeStdout: triageOut.append,
            writeStderr: triageErr.append,
            repositoryFactory: { _, _, _ in repo }
        )
        #expect(triageExit == 0, "stderr: \(triageErr.value())")
        let triageJSON = try JSONValue.decode(from: Data(triageOut.value().utf8))
        guard case .object(let reportObj) = triageJSON else {
            Issue.record("Expected JSON object report")
            return
        }
        #expect(reportObj["dataTrust"] == nil, "CLI JSON must omit dataTrust")
        #expect(reportObj["readOnly"] == .bool(true))

        let batchesOut = OutputCollector()
        let batchesExit = await CLIRunner.run(
            arguments: ["coding-rewind", "sleep", "--batches", "--json", "--data-dir", dir.path],
            environment: roEnv,
            now: { now },
            writeStdout: batchesOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in repo }
        )
        #expect(batchesExit == 0)

        for writeArgs in [
            ["coding-rewind", "sleep", "--apply", "--json", "--data-dir", dir.path],
            ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--json", "--data-dir", dir.path]
        ] {
            let errOut = OutputCollector()
            let exit = await CLIRunner.run(
                arguments: writeArgs,
                environment: roEnv,
                now: { now },
                writeStdout: { _ in },
                writeStderr: errOut.append,
                repositoryFactory: { _, _, _ in repo }
            )
            #expect(exit == 3, "Expected exit 3 for \(writeArgs), got \(exit)")
            let envelope = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(errOut.value().utf8))
            #expect(envelope.error.code == .readOnlyDenied)
        }
        #expect(await repo.recordedApplyConfigs.isEmpty)
        #expect(await repo.recordedUndoBatchIDs.isEmpty)
    }

    @Test("Full CLI flow: sleep -> sleep --apply -> sleep --batches -> sleep --undo")
    func fullCLILifecycle() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledgerURL = dir.appendingPathComponent("sleep-batches.json")
        let repo = SleepStubRepository(items: makeSampleInputs(now: now), ledgerURL: ledgerURL)

        // 1. Read-only triage markdown
        let triageMD = OutputCollector()
        let triageExit = await CLIRunner.run(
            arguments: ["coding-rewind", "sleep", "--data-dir", dir.path],
            environment: [:],
            now: { now },
            writeStdout: triageMD.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in repo }
        )
        #expect(triageExit == 0)
        #expect(triageMD.value().contains("READ-ONLY"))
        #expect(triageMD.value().contains("dup-anchor"))
        #expect(triageMD.value().contains("dup-copy"))
        #expect(triageMD.value().contains("1.000"))
        #expect(await repo.itemState(for: "memos/dup-copy") == "NORMAL")

        // 2. Apply markdown prints batchID and exact undo command
        let applyMD = OutputCollector()
        let applyExit = await CLIRunner.run(
            arguments: ["coding-rewind", "sleep", "--apply", "--data-dir", dir.path],
            environment: [:],
            now: { now },
            writeStdout: applyMD.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in repo }
        )
        #expect(applyExit == 0)
        #expect(applyMD.value().contains("sleep-batch-001"))
        #expect(applyMD.value().contains("coding-rewind sleep --undo sleep-batch-001"))
        #expect(await repo.itemState(for: "memos/dup-copy") == "ARCHIVED")
        #expect(await repo.itemState(for: "memos/dup-anchor") == "NORMAL")

        // 3. List batches JSON
        let batchesOut = OutputCollector()
        let batchesExit = await CLIRunner.run(
            arguments: ["coding-rewind", "sleep", "--batches", "--json", "--data-dir", dir.path],
            environment: [:],
            now: { now },
            writeStdout: batchesOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in repo }
        )
        #expect(batchesExit == 0)
        let batches = try decodeISO([MemorySleepBatchRecord].self, from: batchesOut.value())
        #expect(batches.count == 1)
        #expect(batches[0].batchID == "sleep-batch-001")
        #expect(batches[0].memoNames == ["memos/dup-copy"])
        #expect(batches[0].undoneAt == nil)

        // 4. Undo batch restores memo state
        let undoOut = OutputCollector()
        let undoExit = await CLIRunner.run(
            arguments: ["coding-rewind", "sleep", "--undo", "sleep-batch-001", "--json", "--data-dir", dir.path],
            environment: [:],
            now: { now },
            writeStdout: undoOut.append,
            writeStderr: { _ in },
            repositoryFactory: { _, _, _ in repo }
        )
        #expect(undoExit == 0)
        let undoResult = try decodeISO(MemorySleepUndoResult.self, from: undoOut.value())
        #expect(undoResult.batchID == "sleep-batch-001")
        #expect(undoResult.restoredMemoNames == ["memos/dup-copy"])
        #expect(undoResult.alreadyRestored == false)
        #expect(await repo.itemState(for: "memos/dup-copy") == "NORMAL")
    }

    @Test("MCP exposes read-only triage_duplicates with untrusted trust marker and rejects apply/undo keys")
    func mcpTriageDuplicatesContract() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledgerURL = dir.appendingPathComponent("sleep-batches.json")
        let repo = SleepStubRepository(items: makeSampleInputs(now: now), ledgerURL: ledgerURL)
        let roServer = MCPServer(
            repositoryProvider: { repo },
            accessModeProvider: { .readOnly },
            now: { now }
        )

        let listRaw = try #require(await roServer.handleLine(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)))
        let listJSON = try JSONValue.decode(from: listRaw)
        guard case .object(let root) = listJSON,
              case .object(let res) = root["result"],
              case .array(let tools) = res["tools"] else {
            Issue.record("Expected tools/list result")
            return
        }
        let triageTool = tools.compactMap { entry -> [String: JSONValue]? in
            guard case .object(let obj) = entry, obj["name"] == .string("triage_duplicates") else { return nil }
            return obj
        }.first
        let toolObj = try #require(triageTool)
        guard case .string(let description) = toolObj["description"],
              case .object(let annotations) = toolObj["annotations"],
              case .object(let schema) = toolObj["inputSchema"],
              case .object(let properties) = schema["properties"] else {
            Issue.record("Malformed triage_duplicates schema")
            return
        }
        #expect(description.localizedCaseInsensitiveContains("untrusted"))
        #expect(annotations["readOnlyHint"] == .bool(true))
        #expect(annotations["destructiveHint"] == .bool(false))
        #expect(annotations["idempotentHint"] == .bool(true))
        #expect(annotations["openWorldHint"] == .bool(true))
        #expect(schema["additionalProperties"] == .bool(false))
        #expect(Set(properties.keys) == ["older_than", "older_than_hours", "threshold", "max_cluster_size", "source"])

        let ok = try await callMCP(
            roServer,
            name: "triage_duplicates",
            argumentsJSON: #"{"older_than":"72h","threshold":0.85,"max_cluster_size":50,"source":"antigravity"}"#
        )
        #expect(!ok.isError, "Unexpected error: \(ok.text)")
        let report = try decodeISO(MemorySleepReport.self, from: ok.text)
        #expect(report.dataTrust == SnippetFormatter.untrustedDataTrustValue)
        #expect(report.readOnly == true)
        #expect(report.summary.exactClusterCount == 1)
        #expect(report.clusters.first?.anchor.id == "dup-anchor")
        #expect(ok.structured?["dataTrust"] == .string(SnippetFormatter.untrustedDataTrustValue))

        for badArgs in [
            #"{"apply":true}"#,
            #"{"undo":"sleep-batch-001"}"#,
            #"{"threshold":0.79}"#,
            #"{"threshold":1.0}"#,
            #"{"max_cluster_size":51}"#,
            #"{"older_than":"72h","older_than_hours":24}"#
        ] {
            let err = try await callMCP(roServer, name: "triage_duplicates", argumentsJSON: badArgs)
            #expect(err.isError, "Expected rejection for \(badArgs)")
        }
    }
}
