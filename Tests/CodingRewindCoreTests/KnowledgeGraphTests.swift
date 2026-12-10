// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation
import os
import Testing

private final class KnowledgeGraphMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data) throws -> (Int, Data)

    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(suiteID: String, handler: @escaping Handler) {
        handlers.withLock { $0[suiteID] = handler }
    }

    static func unregister(suiteID: String) {
        _ = handlers.withLock { $0.removeValue(forKey: suiteID) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".kg.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".kg.mock.local", with: "")
        guard let handler = Self.handlers.withLock({ $0[suiteID] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let bodyData = Self.readBody(from: request)
        do {
            let (statusCode, data) = try handler(request, bodyData)
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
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

private final class KnowledgeGraphMockServer: @unchecked Sendable {
    private let lock = NSLock()
    private var memos: [String: MemoWireDTO]
    private let isoNow: String

    init(memos: [String: MemoWireDTO], isoNow: String) {
        self.memos = memos
        self.isoNow = isoNow
    }

    func memoContent(id: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return memos[id]?.content
    }

    func allMemoIDs() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(memos.keys)
    }

    func handle(_ req: URLRequest, _ body: Data) -> (Int, Data) {
        lock.lock()
        defer { lock.unlock() }
        let path = req.url?.path ?? ""
        let method = req.httpMethod ?? "GET"
        let comps = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]

        if method == "GET" && path == "/api/memos" {
            return (200, (try? enc.encode(["memos": Array(memos.values)])) ?? Data())
        }
        if method == "POST" && path == "/api/memos" {
            let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-synth-\(memos.count + 1)"
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let content = obj["content"] as? String ?? ""
            let dto = MemoWireDTO(name: "memos/\(memoID)", content: content, createTime: isoNow)
            memos[memoID] = dto
            return (200, (try? enc.encode(dto)) ?? Data())
        }
        if path.hasPrefix("/api/memos/") && path.hasSuffix("/comments") {
            return (200, (try? enc.encode(["memos": [MemoWireDTO]()])) ?? Data())
        }
        if path.hasPrefix("/api/memos/") {
            let mid = String(path.dropFirst("/api/memos/".count))
            if method == "GET", let dto = memos[mid] {
                return (200, (try? enc.encode(dto)) ?? Data())
            }
            if method == "PATCH", let existing = memos[mid],
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let content = obj["content"] as? String {
                let updated = MemoWireDTO(name: existing.name, content: content, createTime: existing.createTime)
                memos[mid] = updated
                return (200, (try? enc.encode(updated)) ?? Data())
            }
        }
        return (404, Data())
    }
}

private struct KnowledgeGraphUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.ioError("Unused")
    }
}

@Suite("Knowledge Graph, Wire Format & Deterministic Tensions")
struct KnowledgeGraphTests {
    @Test("Role tags and Link header lines round-trip with 100% verbatim body preservation")
    func wireFormatRoundTripPreservesVerbatimBody() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let verbatim = """
        > **Link:** supports `rw-body-fake` · must stay in body
        #role/decision inside body stays untouched

        ```swift
        let example = "> **Link:** contradicts `rw-code-fake`"
        ```
        """
        let created = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: verbatim,
            sourcePlatform: "agent",
            sourceTitle: "Active Reading Synthesis",
            capturedAt: now,
            title: "Wire-level Links",
            sessionTopic: "Architecture",
            contextSummary: "Keep relations in top blockquote.",
            keywords: ["links", "memos"],
            tags: ["project/coding-rewind", "custom-note"],
            color: .blue,
            role: .claim,
            links: [
                SnippetLink(kind: .supports, targetID: "rw-1001", rationale: "零额外 N+1 请求；支持中文“引号”与冒号:OK"),
                SnippetLink(kind: .derivesFrom, targetID: "rw-1002", rationale: nil)
            ]
        )

        let parsed = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: "rw-claim-1",
                rawContent: created,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(parsed.role == .claim)
        #expect(parsed.color == .blue)
        #expect(parsed.places.map(\.tag) == ["project/coding-rewind"])
        #expect(parsed.links == [
            SnippetLink(kind: .supports, targetID: "rw-1001", rationale: "零额外 N+1 请求；支持中文“引号”与冒号:OK"),
            SnippetLink(kind: .derivesFrom, targetID: "rw-1002", rationale: nil)
        ])
        #expect(parsed.verbatimText == verbatim)

        let updated = MemosWireFormat.updatingSnippetMetadata(
            rawContent: created,
            addTags: ["role/decision"],
            addLinks: [
                SnippetLink(kind: .supports, targetID: "rw-1001", rationale: "Updated rationale"),
                SnippetLink(kind: .contradicts, targetID: "rw-claim-1", rationale: "Self loop must be dropped")
            ],
            removeLinks: [SnippetLinkRemoval(kind: .derivesFrom, targetID: "rw-1002")],
            selfID: "rw-claim-1"
        )
        let reparsed = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: "rw-claim-1",
                rawContent: updated,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(reparsed.role == .decision)
        #expect(reparsed.tags.filter(SnippetRole.isRoleNamespaceTag) == ["role/decision"])
        #expect(reparsed.links == [
            SnippetLink(kind: .supports, targetID: "rw-1001", rationale: "Updated rationale")
        ])
        #expect(reparsed.verbatimText == verbatim)
    }

    @Test("Deterministic tension detector finds all six tension classes and deduplicates contradictions")
    func tensionDetectorFindsAllSixClasses() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let nodes: [KnowledgeNodeSnapshot] = [
            KnowledgeNodeSnapshot(
                id: "rw-a",
                title: "Use Memos blockquote links",
                status: .ready,
                role: .claim,
                links: [
                    SnippetLink(kind: .contradicts, targetID: "rw-b", rationale: "Opposite storage choice"),
                    SnippetLink(kind: .derivesFrom, targetID: "rw-ev", rationale: nil)
                ],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-3600)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-b",
                title: "Use second SQLite DB",
                status: .ready,
                role: .claim,
                links: [SnippetLink(kind: .contradicts, targetID: "rw-a", rationale: "Mirror link")],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-7200)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-ev",
                title: "Memos proto inspection",
                status: .ready,
                role: .evidence,
                links: [],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-3600)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-q-open",
                title: "How should compare bench persist?",
                status: .ready,
                role: .question,
                links: [],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-1800)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-q-ans",
                title: "Does Memos 26.11 support typed relations?",
                status: .ready,
                role: .question,
                links: [],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-1800)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-ans",
                title: "No, REFERENCE only",
                status: .ready,
                role: .evidence,
                links: [SnippetLink(kind: .answers, targetID: "rw-q-ans", rationale: "Checked memo_service.proto")],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-1500)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-old",
                title: "Old lock strategy",
                status: .ready,
                role: nil,
                links: [],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-10_000)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-new",
                title: "New lock-free strategy",
                status: .ready,
                role: .decision,
                links: [
                    SnippetLink(kind: .supersedes, targetID: "rw-old", rationale: "Eliminates deadlock"),
                    SnippetLink(kind: .derivesFrom, targetID: "rw-ev", rationale: nil)
                ],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-1000)
            ),
            KnowledgeNodeSnapshot(
                id: "rw-expiring",
                title: "Unprocessed 55h clip",
                status: .ready,
                role: nil,
                links: [],
                places: [],
                noteCount: 0,
                createdAt: now.addingTimeInterval(-55 * 3600)
            )
        ]

        let analysis = KnowledgeTensionDetector.analyze(nodes: nodes, now: now)
        let kinds = analysis.tensions.map(\.kind)
        #expect(kinds == [
            .contradiction,
            .answeredOpenQuestion,
            .openQuestion,
            .unsupportedClaim,
            .supersededActive,
            .expiringHot
        ])
        #expect(analysis.tensions[0].involvedClipIDs == ["rw-a", "rw-b"])
        #expect(analysis.tensions[1].primaryClipID == "rw-q-ans")
        #expect(analysis.tensions[2].primaryClipID == "rw-q-open")
        #expect(analysis.tensions[3].primaryClipID == "rw-b")
        #expect(analysis.tensions[4].primaryClipID == "rw-old")
        #expect(analysis.tensions[5].primaryClipID == "rw-expiring")
        #expect(analysis.supersedingLink(for: "rw-old")?.peerID == "rw-new")

        let supersededClaim = KnowledgeNodeSnapshot(
            id: "rw-old-claim",
            title: "Superseded claim",
            status: .ready,
            role: .claim,
            links: [],
            places: [],
            noteCount: 0,
            createdAt: now.addingTimeInterval(-9000)
        )
        let supersedingDecision = KnowledgeNodeSnapshot(
            id: "rw-new-dec",
            title: "Superseding decision",
            status: .ready,
            role: .decision,
            links: [
                SnippetLink(kind: .supersedes, targetID: "rw-old-claim", rationale: "Replaced"),
                SnippetLink(kind: .derivesFrom, targetID: "rw-ev", rationale: nil)
            ],
            places: [],
            noteCount: 0,
            createdAt: now.addingTimeInterval(-500)
        )
        let supersededAnalysis = KnowledgeTensionDetector.analyze(
            nodes: [supersededClaim, supersedingDecision, nodes[2]],
            now: now
        )
        #expect(supersededAnalysis.tensions.map(\.kind) == [.supersededActive])
    }

    @Test("LibraryProjector projects tensions scope, bidirectional links, search filters, and draft prompt modes")
    func libraryProjectorAndPromptIntegration() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let clipA = SnippetRecord(
            id: "rw-1",
            status: .ready,
            sourcePlatform: "antigravity",
            title: "Claim A",
            sourceTitle: "Antigravity",
            verbatimText: "Use blockquote links.",
            createdAt: now.addingTimeInterval(-1200),
            dataOrigin: .remote,
            tags: ["role/claim", "project/coding-rewind"],
            links: [SnippetLink(kind: .contradicts, targetID: "rw-2", rationale: "Conflicts with SQLite")]
        )
        let clipB = SnippetRecord(
            id: "rw-2",
            status: .ready,
            sourcePlatform: "dsh",
            title: "Claim B",
            sourceTitle: "DSH",
            verbatimText: "Use second SQLite.",
            createdAt: now.addingTimeInterval(-2400),
            dataOrigin: .remote,
            tags: ["role/claim", "project/coding-rewind"]
        )

        let projection = LibraryProjector.project(
            hotCards: [],
            libraryRecords: [clipA, clipB],
            activePlaces: [],
            scope: .tensions,
            now: now
        )
        #expect(projection.scopeCounts[.tensions] == 3)
        #expect(projection.highSeverityTensionCount == 1)
        #expect(projection.visibleItems.map(\.id) == ["rw-1", "rw-2"])
        let itemB = try #require(projection.visibleItems.first(where: { $0.id == "rw-2" }))
        let hasIncomingContradiction = itemB.resolvedLinks.contains { link in
            link.direction == .incoming && link.kind == .contradicts && link.peerID == "rw-1"
        }
        #expect(hasIncomingContradiction)

        let roleFiltered = LibraryProjector.project(
            hotCards: [],
            libraryRecords: [clipA, clipB],
            activePlaces: [],
            scope: .all,
            searchText: "role:claim has:links",
            now: now
        )
        #expect(roleFiltered.visibleItems.map(\.id) == ["rw-1", "rw-2"])

        let cardA = LibraryProjector.synthesizeRewindCard(from: clipA)
        let activePrompt = ConversationPrompt.buildPrompt(
            for: [cardA],
            language: .zhHans,
            aiAccessMode: .readWrite,
            mode: .activeReading
        )
        #expect(activePrompt.contains("主动式阅读与知识梳理"))
        #expect(activePrompt.contains("#role/claim"))
        #expect(activePrompt.contains("contradicts `rw-2`"))
        #expect(activePrompt.contains("apply_knowledge_graph"))

        let readOnlyPrompt = ConversationPrompt.buildPrompt(
            for: [cardA],
            language: .en,
            aiAccessMode: .readOnly,
            mode: .activeReading
        )
        #expect(!readOnlyPrompt.contains("apply_knowledge_graph"))

        let initialDraft = SnippetMetadataDraft(item: itemB)
        #expect(initialDraft.role == .claim)
        var editedDraft = initialDraft
        editedDraft.role = .decision
        let patch = try #require(try editedDraft.diffPatch(against: initialDraft))
        #expect(patch.addTags.contains("role/decision"))
        #expect(patch.removeTags.contains("role/claim"))
    }

    @Test("LibraryProjector builds Compare Bench projection with internal links, shared places, clamping, and inactive < 2 guard")
    func compareBenchProjectionInvariants() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let projectRef = try #require(PlaceRef(tag: "project/coding-rewind"))
        let topicRef = try #require(PlaceRef(tag: "topic/active-reading"))
        let otherRef = try #require(PlaceRef(tag: "topic/other"))

        let records: [SnippetRecord] = [
            SnippetRecord(
                id: "rw-1",
                status: .ready,
                sourcePlatform: "antigravity",
                title: "Claim One",
                sourceTitle: "Antigravity",
                verbatimText: "First clip.",
                createdAt: now.addingTimeInterval(-100),
                dataOrigin: .remote,
                tags: ["role/claim", projectRef.tag, topicRef.tag],
                links: [
                    SnippetLink(kind: .contradicts, targetID: "rw-2", rationale: "Direct tension"),
                    SnippetLink(kind: .supports, targetID: "rw-5", rationale: "Outside bench")
                ]
            ),
            SnippetRecord(
                id: "rw-2",
                status: .ready,
                sourcePlatform: "dsh",
                title: "Claim Two",
                sourceTitle: "DSH",
                verbatimText: "Second clip.",
                createdAt: now.addingTimeInterval(-200),
                dataOrigin: .remote,
                tags: ["role/claim", topicRef.tag, projectRef.tag],
                links: [SnippetLink(kind: .answers, targetID: "rw-3", rationale: "Resolves Q")]
            ),
            SnippetRecord(
                id: "rw-3",
                status: .ready,
                sourcePlatform: "gemini",
                title: "Question Three",
                sourceTitle: "Gemini",
                verbatimText: "Third clip.",
                createdAt: now.addingTimeInterval(-300),
                dataOrigin: .remote,
                tags: ["role/question", projectRef.tag, otherRef.tag]
            ),
            SnippetRecord(
                id: "rw-4",
                status: .ready,
                sourcePlatform: "chatgpt",
                title: "Evidence Four",
                sourceTitle: "ChatGPT",
                verbatimText: "Fourth clip.",
                createdAt: now.addingTimeInterval(-400),
                dataOrigin: .remote,
                tags: ["role/evidence", projectRef.tag]
            ),
            SnippetRecord(
                id: "rw-5",
                status: .ready,
                sourcePlatform: "macos",
                title: "Fifth Overflow",
                sourceTitle: "macOS",
                verbatimText: "Fifth clip.",
                createdAt: now.addingTimeInterval(-500),
                dataOrigin: .remote,
                tags: [projectRef.tag]
            )
        ]

        let singleBench = LibraryProjector.project(
            hotCards: [],
            libraryRecords: records,
            activePlaces: [],
            compareBenchClipIDs: ["rw-1", "rw-1", "missing"],
            now: now
        )
        #expect(singleBench.compareBench.isActive == false)
        #expect(singleBench.compareBench.items.isEmpty)
        #expect(singleBench.compareBench.sharedPlaces.isEmpty)

        let pairBench = LibraryProjector.project(
            hotCards: [],
            libraryRecords: records,
            activePlaces: [],
            compareBenchClipIDs: ["rw-1", "rw-2"],
            now: now
        )
        #expect(pairBench.compareBench.isActive == true)
        #expect(pairBench.compareBench.items.map(\.id) == ["rw-1", "rw-2"])
        #expect(pairBench.compareBench.sharedPlaces == [projectRef, topicRef])
        #expect(pairBench.compareBench.internalLinks == [
            LibraryBenchLink(sourceID: "rw-1", targetID: "rw-2", kind: .contradicts, rationale: "Direct tension")
        ])

        let clampedBench = LibraryProjector.project(
            hotCards: [],
            libraryRecords: records,
            activePlaces: [],
            compareBenchClipIDs: ["rw-2", "rw-1", "rw-3", "rw-4", "rw-5"],
            now: now
        )
        #expect(clampedBench.compareBench.items.map(\.id) == ["rw-2", "rw-1", "rw-3", "rw-4"])
        #expect(clampedBench.compareBench.sharedPlaces == [projectRef])
        #expect(clampedBench.compareBench.internalLinks.map(\.id) == [
            "rw-2:answers:rw-3",
            "rw-1:contradicts:rw-2"
        ])
    }

    @Test("AppCoordinator manages Compare Bench lifecycle, in-bench link additions, and multi-referent synthesis creation")
    @MainActor
    func coordinatorCompareBenchAndSynthesisLifecycle() async throws {
        let now = Date()
        let isoNow = MemosWireFormat.formatISO8601UTC(now)
        let t1 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-600))
        let t2 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1200))
        let t3 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1800))

        let projectRef = try #require(PlaceRef(tag: "project/knovum"))
        let topicRef = try #require(PlaceRef(tag: "topic/reading"))
        let memos: [String: MemoWireDTO] = [
            "rw-c1": MemoWireDTO(
                name: "memos/rw-c1",
                content: "#rewind/ready #source/antigravity #project/knovum #topic/reading #role/claim\n\n> **Title:** Clip One\n> **Source:** [Antigravity](conversation://s1) · \(t1)\n\nVerbatim one.",
                createTime: t1
            ),
            "rw-c2": MemoWireDTO(
                name: "memos/rw-c2",
                content: "#rewind/ready #source/dsh #project/knovum #role/evidence\n\n> **Title:** Clip Two\n> **Source:** [DSH](dsh-session://s2) · \(t2)\n\nVerbatim two.",
                createTime: t2
            ),
            "rw-c3": MemoWireDTO(
                name: "memos/rw-c3",
                content: "#rewind/ready #source/gemini #project/knovum #role/question\n\n> **Title:** Clip Three\n> **Source:** [Gemini](https://gemini.google.com/app/s3) · \(t3)\n\nVerbatim three.",
                createTime: t3
            )
        ]

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = repoRoot.appendingPathComponent(".build/test-kg-bench-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteID = UUID().uuidString.lowercased()
        let server = KnowledgeGraphMockServer(memos: memos, isoNow: isoNow)
        KnowledgeGraphMockURLProtocol.register(suiteID: suiteID) { req, body in
            server.handle(req, body)
        }
        defer { KnowledgeGraphMockURLProtocol.unregister(suiteID: suiteID) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [KnowledgeGraphMockURLProtocol.self]
        let client = MemosClient(session: URLSession(configuration: config))
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let env: [String: String] = [
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1",
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).kg.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "qa-kg-token"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: KnowledgeGraphUnusedCapturer(),
            language: .en
        )

        await coordinator.refreshLibraryWorkspace()
        await coordinator.handleLibraryIntent(.focusClip("rw-c1"))

        await coordinator.handleLibraryIntent(.addToCompareBench("rw-c2"))
        #expect(coordinator.libraryCompareBenchClipIDs == ["rw-c1", "rw-c2"])
        #expect(coordinator.libraryProjection.compareBench.isActive == true)
        #expect(coordinator.libraryProjection.compareBench.sharedPlaces == [projectRef])

        await coordinator.handleLibraryIntent(.addToCompareBench("rw-c3"))
        #expect(coordinator.libraryCompareBenchClipIDs == ["rw-c1", "rw-c2", "rw-c3"])

        await coordinator.handleLibraryIntent(.removeFromCompareBench("rw-c3"))
        #expect(coordinator.libraryCompareBenchClipIDs == ["rw-c1", "rw-c2"])

        await coordinator.handleLibraryIntent(.addLink(
            sourceID: "rw-c2",
            targetID: "rw-c1",
            kind: .supports,
            rationale: "Benchmark confirms latency"
        ))
        #expect(coordinator.libraryProjection.compareBench.internalLinks == [
            LibraryBenchLink(sourceID: "rw-c2", targetID: "rw-c1", kind: .supports, rationale: "Benchmark confirms latency")
        ])
        #expect(server.memoContent(id: "rw-c2")?.contains("> **Link:** supports `rw-c1` · Benchmark confirms latency") == true)
        #expect(server.memoContent(id: "rw-c2")?.hasSuffix("Verbatim two.") == true)

        let existingIDs = server.allMemoIDs()
        await coordinator.handleLibraryIntent(.createSynthesisClip(
            title: "Bench Verdict",
            text: "Keep blockquote links in Memos as single source of truth.",
            role: .decision,
            sourceClipIDs: ["rw-c1", "rw-c2"]
        ))

        let newIDs = server.allMemoIDs().subtracting(existingIDs)
        let synthID = try #require(newIDs.first)
        #expect(coordinator.libraryFocusedClipID == synthID)
        let synthItem = try #require(coordinator.libraryProjection.visibleItems.first(where: { $0.id == synthID }))
        #expect(synthItem.role == .decision)
        #expect(synthItem.title == "Bench Verdict")
        #expect(synthItem.places == [projectRef])
        #expect(!synthItem.places.contains(topicRef))
        #expect(synthItem.links == [
            SnippetLink(kind: .derivesFrom, targetID: "rw-c1", rationale: nil),
            SnippetLink(kind: .derivesFrom, targetID: "rw-c2", rationale: nil)
        ])
        #expect(synthItem.verbatimMarkdown == "Keep blockquote links in Memos as single source of truth.")

        let clipOneItem = try #require(coordinator.libraryProjection.visibleItems.first(where: { $0.id == "rw-c1" }))
        let hasIncomingDerivation = clipOneItem.resolvedLinks.contains { link in
            link.direction == .incoming && link.kind == .derivesFrom && link.peerID == synthID
        }
        #expect(hasIncomingDerivation)

        let rawSynth = try #require(server.memoContent(id: synthID))
        #expect(rawSynth.contains("#role/decision"))
        #expect(rawSynth.contains("#project/knovum"))
        #expect(rawSynth.contains("> **Link:** derives-from `rw-c1`"))
        #expect(rawSynth.contains("> **Link:** derives-from `rw-c2`"))
        #expect(rawSynth.hasSuffix("Keep blockquote links in Memos as single source of truth."))

        await coordinator.handleLibraryIntent(.removeFromCompareBench("rw-c2"))
        #expect(coordinator.libraryCompareBenchClipIDs.isEmpty)
        #expect(coordinator.libraryProjection.compareBench.isActive == false)
    }
}
