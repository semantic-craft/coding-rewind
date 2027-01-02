// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

private final class BenchOfflineURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}

private struct BenchRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(nextUInt64() % UInt64(upperBound))
    }
    mutating func nextDouble() -> Double {
        Double(nextUInt64() >> 11) * (1.0 / Double(1 << 53))
    }
}

private struct BenchStats {
    let samplesMs: [Double]
    var p50: Double { percentile(0.50) }
    var p95: Double { percentile(0.95) }
    var minMs: Double { samplesMs.min() ?? 0 }
    var maxMs: Double { samplesMs.max() ?? 0 }

    private func percentile(_ q: Double) -> Double {
        guard !samplesMs.isEmpty else { return 0 }
        let sorted = samplesMs.sorted()
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * q)))
        return sorted[idx]
    }
}

private func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: ContinuousClock.now)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
}

private func measureMs(warmup: Int = 1, iterations: Int, _ body: () throws -> Void) rethrows -> BenchStats {
    for _ in 0..<warmup { try body() }
    var samples: [Double] = []
    samples.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let t0 = ContinuousClock.now
        try body()
        samples.append(elapsedMs(t0))
    }
    return BenchStats(samplesMs: samples)
}

private func measureAsyncMs(warmup: Int = 1, iterations: Int, _ body: () async throws -> Void) async rethrows -> BenchStats {
    for _ in 0..<warmup { try await body() }
    var samples: [Double] = []
    samples.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let t0 = ContinuousClock.now
        try await body()
        samples.append(elapsedMs(t0))
    }
    return BenchStats(samplesMs: samples)
}

private func formatBench(_ name: String, _ s: BenchStats, extra: String = "") -> String {
    let base = String(
        format: "BENCH %-42s n=%2d p50=%8.3fms p95=%8.3fms min=%8.3fms max=%8.3fms",
        (name as NSString).utf8String!,
        s.samplesMs.count, s.p50, s.p95, s.minMs, s.maxMs
    )
    return extra.isEmpty ? base : "\(base) | \(extra)"
}

private func makeSleepCorpus(count: Int, seed: UInt64, now: Date) -> [MemorySleepInput] {
    var rng = BenchRNG(seed: seed)
    let commonEN = [
        "swift", "concurrency", "actor", "isolation", "async", "await", "memos", "cache",
        "snapshot", "latency", "bandwidth", "memory", "layout", "appkit", "vector", "cosine",
        "index", "query", "protocol", "contract", "ledger", "archive", "triage", "cluster"
    ]
    let rareEN = (0..<600).map { "term\($0)x" }
    let commonZH = [
        "架构设计", "并发安全", "内存带宽", "向量相似度", "前缀剪枝", "知识图谱",
        "原样保留", "离线队列", "单事实源", "延迟优化", "缓存一致", "归档账本"
    ]
    let rareZH = [
        "异构并行", "零拷贝切片", "无锁队列", "确定性回放", "词项重排", "局部性优化",
        "页表抖动", "缓存行对齐", "原子替换", "故障关闭", "增量差分", "视口虚拟化",
        "热路径剖面", "分支预测", "边界条件", "语义保真", "索引倒排", "动态回滚"
    ]
    let jaTokens = ["設計方針", "全文検索", "非同期処理", "キャッシュ", "並列計算", "最適化"]

    var items: [MemorySleepInput] = []
    items.reserveCapacity(count)

    for i in 0..<count {
        let roll = rng.nextDouble()
        let text: String
        let sourceURL: String?
        if i >= 40 && roll < 0.15 {
            // Exact duplicate with whitespace/URL tracking variation
            let src = items[rng.nextInt(i)]
            text = "  \(src.verbatimText)   https://x.com/user/status/\(i % 20)?utm_source=feed&s=\(i)  "
            sourceURL = "https://x.com/user/status/\(i % 20)?s=\(i)&utm_medium=share"
        } else if i >= 40 && roll < 0.40 {
            // Near duplicate: tweak 1-2 tail tokens so cosine stays around 0.85..0.96
            let src = items[rng.nextInt(i)]
            let extra = rareEN[rng.nextInt(rareEN.count)]
            text = "\(src.verbatimText) \(extra)"
            sourceURL = "https://chatgpt.com/c/session-\(i % 80)"
        } else {
            var parts: [String] = []
            parts.reserveCapacity(24)
            for _ in 0..<(6 + rng.nextInt(8)) {
                parts.append(commonEN[rng.nextInt(commonEN.count)])
            }
            for _ in 0..<(4 + rng.nextInt(6)) {
                parts.append(rareEN[rng.nextInt(rareEN.count)])
            }
            for _ in 0..<(3 + rng.nextInt(5)) {
                parts.append(commonZH[rng.nextInt(commonZH.count)])
            }
            for _ in 0..<(2 + rng.nextInt(4)) {
                parts.append(rareZH[rng.nextInt(rareZH.count)])
            }
            if rng.nextDouble() < 0.25 {
                parts.append(jaTokens[rng.nextInt(jaTokens.count)])
            }
            if rng.nextDouble() < 0.20 {
                parts.append("https://example.com/articles/\(i)?utm_campaign=w3&ref=timeline")
            }
            text = parts.joined(separator: " ")
            sourceURL = i % 3 == 0 ? "conversation://conv-\(i % 60)" : "https://example.com/doc/\(i)"
        }
        items.append(
            MemorySleepInput(
                id: String(format: "rw-s-%05d", i),
                memoName: String(format: "memos/rw-s-%05d", i),
                title: "Title \(i)",
                sourcePlatform: i % 3 == 0 ? "antigravity" : (i % 3 == 1 ? "x" : "chatgpt"),
                sourceURL: sourceURL,
                verbatimText: text,
                createdAt: now.addingTimeInterval(-Double(100 + i) * 3600),
                noteCount: i % 17 == 0 ? 1 : 0,
                hasMetadata: i % 4 == 0,
                state: "NORMAL",
                isPlace: false
            )
        )
    }
    return items
}

private func makeSyntheticLibrary(
    snippetCount: Int,
    placeCount: Int,
    seed: UInt64,
    now: Date
) -> (places: [PlaceRecord], snippets: [SnippetRecord], memos: [MemoWireDTO]) {
    var rng = BenchRNG(seed: seed)
    let places: [PlaceRecord] = (0..<placeCount).map { idx in
        let kind: PlaceKind = idx % 3 == 0 ? .project : (idx % 3 == 1 ? .topic : .person)
        let ref = PlaceRef(kind: kind, slug: PlaceSlug("p-\(idx)")!)
        return PlaceRecord(
            ref: ref,
            title: "Project Area \(idx)",
            aliases: ["area\(idx)", "领域\(idx)"],
            externalRef: "https://github.com/org/repo-\(idx)",
            archived: false
        )
    }
    let platforms = ["antigravity", "chatgpt", "claude", "gemini", "x", "web", "macos"]
    let roles: [SnippetRole?] = [.claim, .question, .evidence, .decision, nil, nil]
    let colors: [SnippetColor?] = [.amber, .blue, .green, .purple, .rose, nil, nil]
    let topics = [
        "Swift Concurrency & Actor Isolation",
        "AppKit Frame Time Virtualization",
        "Sparse Cosine Vector Similarity",
        "Memos Wire Contract & Single Source of Truth",
        "架构设计与性能边界分析"
    ]
    let isoBase = now
    var snippets: [SnippetRecord] = []
    var memos: [MemoWireDTO] = []
    snippets.reserveCapacity(snippetCount)
    memos.reserveCapacity(snippetCount + placeCount)

    for place in places {
        memos.append(
            MemoWireDTO(
                name: "memos/\(place.ref.memoID)",
                content: MemosWireFormat.formatPlaceMemo(place),
                createTime: MemosWireFormat.formatISO8601UTC(isoBase.addingTimeInterval(-86400 * 30))
            )
        )
    }

    for i in 0..<snippetCount {
        let id = String(format: "rw-lib-%05d", i)
        let platform = platforms[i % platforms.count]
        let createdAt = isoBase.addingTimeInterval(-Double(i) * 1800)
        let status: SnippetStatus = i % 10 == 0 ? .synthesized : (i % 7 == 0 ? .pending : .ready)
        let assignedPlaces: [PlaceRef] = i % 5 == 0 ? [] : [places[i % places.count].ref]
        let role = roles[i % roles.count]
        let color = colors[i % colors.count]
        let topic = topics[i % topics.count]
        let hasCode = i % 3 == 0
        let rareNeedle = i == snippetCount / 2 ? " zstdframe-unique-marker" : ""
        let body: String
        if hasCode {
            body = """
            Discussion about \(topic) and swift concurrency architecture 架构 设计 #\(i)\(rareNeedle).
            ```swift
            func processBatch_\(i)(items: [Int]) -> Int {
                var sum = 0
                for x in items { sum &+= x }
                return sum
            }
            ```
            Additional benchmark notes for card \(i) covering bandwidth, cache locality, and deterministic testing.
            """
        } else {
            body = "Detailed note #\(i) on \(topic). Covers swift concurrency, 架构 设计, memory layout, and zero-tamper verbatim preservation\(rareNeedle). Extra payload \(rng.nextInt(10_000))."
        }
        var links: [SnippetLink] = []
        if i > 0 && i % 10 == 0 {
            let target = String(format: "rw-lib-%05d", i - 1)
            let kind: SnippetLinkKind = i % 30 == 0 ? .contradicts : (i % 20 == 0 ? .answers : .supports)
            links.append(SnippetLink(kind: kind, targetID: target, rationale: "linked-\(i)"))
        }
        var tags: [String] = [
            status == .synthesized ? "#rewind/synthesized" : (status == .pending ? "#rewind/pending" : "#rewind/ready"),
            "#source/\(platform)"
        ]
        tags.append(contentsOf: assignedPlaces.map { "#\($0.tag)" })
        if let color { tags.append("#\(color.tag)") }
        if let role { tags.append("#\(role.tag)") }
        tags.append("#custom-\(i % 12)")

        let sourceURL: String? = platform == "antigravity"
            ? "conversation://conv-\(i % 80)"
            : (platform == "chatgpt" ? "https://chatgpt.com/c/chat-\(i % 80)" : "https://example.com/item/\(i)")

        let record = SnippetRecord(
            id: id,
            status: status,
            sourcePlatform: platform,
            title: "Card \(i): \(topic)",
            sessionTopic: topic,
            contextSummary: "Context summary for \(topic) item \(i)",
            keywords: ["swift", "perf", "kw\(i % 25)", "架构"],
            sourceTitle: platform == "antigravity" ? "Antigravity" : "Source \(i % 20)",
            sourceURL: sourceURL,
            verbatimText: body,
            createdAt: createdAt,
            dataOrigin: .remote,
            tags: tags,
            links: links
        )
        snippets.append(record)

        let iso = MemosWireFormat.formatISO8601UTC(createdAt)
        var headerLines: [String] = [
            "> **Title:** \(record.title ?? "")",
            "> **Session:** \(topic)",
            "> **Context:** \(record.contextSummary ?? "")",
            "> **Keywords:** \(record.keywords.joined(separator: ", "))"
        ]
        for link in links {
            headerLines.append(MemosWireFormat.formatLinkLine(link))
        }
        headerLines.append(
            MemosWireFormat.formatSourceLine(
                sourceTitle: record.sourceTitle,
                sourcePlatform: platform,
                sourceURL: sourceURL,
                capturedAt: createdAt
            )
        )
        let rawContent = "\(tags.joined(separator: " "))\n\n\(headerLines.joined(separator: "\n"))\n\n\(body)"
        memos.append(MemoWireDTO(name: "memos/\(id)", content: rawContent, createTime: iso))
    }
    return (places, snippets, memos)
}

@Suite("PerfHotpathBenchmarks - Core")
struct PerfHotpathCoreBenchmarks {
    private var enabled: Bool {
        ProcessInfo.processInfo.environment["CODING_REWIND_BENCH"] == "1"
    }

    private func makeBenchDir(_ tag: String) throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/bench-\(tag)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Bench M1/M2/M3: MemorySleep deduplication hotpath")
    func benchMemorySleep() async throws {
        guard enabled else { return }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // M1: N=2000 bilingual corpus
        let corpus2k = makeSleepCorpus(count: 2_000, seed: 20270102, now: now)
        let config = MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.85, maxClusterSize: 50)
        var lastReport2k: MemorySleepReport?
        let m1Pruned = try measureMs(warmup: 1, iterations: 10) {
            lastReport2k = try MemorySleepEngine.analyze(inputs: corpus2k, config: config, now: now, environment: [:])
        }
        let r2k = try #require(lastReport2k)
        print(formatBench(
            "M1_MemorySleep_Analyze_Pruned_N2000",
            m1Pruned,
            extra: "exact=\(r2k.summary.exactClusterCount) approx=\(r2k.summary.approxClusterCount) dups=\(r2k.summary.duplicateCandidateCount)"
        ))

        // Naive control on N=2000 (1 iteration)
        let m1Naive = try measureMs(warmup: 0, iterations: 1) {
            _ = try MemorySleepEngine.analyze(
                inputs: corpus2k,
                config: config,
                now: now,
                environment: [MemorySleepEngine.disablePruneEnvironmentKey: "1"]
            )
        }
        print(formatBench("M1_MemorySleep_Analyze_Naive_N2000", m1Naive))

        // M1b: Layer 2 matchedEdgesForTesting on 1500 unique/approx items
        let singletons1500 = Array(corpus2k.prefix(1500))
        var edgeCount = 0
        let m1bEdges = measureMs(warmup: 1, iterations: 10) {
            edgeCount = MemorySleepEngine.matchedEdgesForTesting(inputs: singletons1500, threshold: 0.85, usePruning: true).count
        }
        print(formatBench("M1b_MemorySleep_Layer2Edges_N1500", m1bEdges, extra: "edges=\(edgeCount)"))

        // M2: N=5000 bilingual corpus
        let corpus5k = makeSleepCorpus(count: 5_000, seed: 20270103, now: now)
        var lastReport5k: MemorySleepReport?
        let m2Pruned = try measureMs(warmup: 1, iterations: 5) {
            lastReport5k = try MemorySleepEngine.analyze(inputs: corpus5k, config: config, now: now, environment: [:])
        }
        let r5k = try #require(lastReport5k)
        print(formatBench(
            "M2_MemorySleep_Analyze_Pruned_N5000",
            m2Pruned,
            extra: "exact=\(r5k.summary.exactClusterCount) approx=\(r5k.summary.approxClusterCount) dups=\(r5k.summary.duplicateCandidateCount)"
        ))

        // M3: LocalNotesStore O(N) reload inside SnippetRepository.triageDuplicates (N=1000 + 400 notes ~200KB JSON)
        let dir = try makeBenchDir("m3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let notesStore = LocalNotesStore(fileURL: paths.localNotesFileURL)
        let (places1k, snippets1k, _) = makeSyntheticLibrary(snippetCount: 1_000, placeCount: 10, seed: 20270104, now: now)
        let longNoteBody = String(repeating: "Architecture review note covering root causes and benchmarks. ", count: 6)
        for i in 0..<400 {
            try notesStore.appendNote(
                SnippetNote(id: "note-\(i)", author: "user", content: "\(longNoteBody) #\(i)", createdAt: now),
                for: snippets1k[i].id
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BenchOfflineURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let baseURL = URL(string: "https://offline.invalid")!
        let libCache = LibraryCache(fileURL: paths.libraryCacheFileURL)
        try libCache.save(
            snippets: snippets1k,
            places: places1k,
            baseURL: baseURL,
            token: "bench-token",
            syncedAt: now
        )
        let offlineRepo = SnippetRepository(
            paths: paths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
                StoragePaths.memosTokenEnvironmentKey: "bench-token"
            ],
            client: MemosClient(session: session)
        )
        var offlineReport: MemorySleepReport?
        let m3 = try await measureAsyncMs(warmup: 1, iterations: 5) {
            offlineReport = try await offlineRepo.triageDuplicates(
                MemorySleepConfig(olderThanHours: 0, similarityThreshold: 0.85),
                now: now
            )
        }
        #expect(offlineReport?.dataTrust?.hasPrefix("offline_cache:") == true)
        #expect(offlineReport?.summary.scannedTotal == snippets1k.count)
        print(formatBench("M3_TriageLocalNotes_Offline_N1000", m3, extra: "notes=400"))
    }

    @Test("Bench Q1/Q2/Q3/Q4: Wire parsing, Snapshot hydration, Search query, Outbox original")
    func benchQueryCore() async throws {
        guard enabled else { return }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Q1a parses mixed timestamps. Q1b formats the pre-parsed dates independently.
        let isoStrings: [String] = (0..<2_000).map { i in
            let d = now.addingTimeInterval(-Double(i) * 60)
            let base = MemosWireFormat.formatISO8601UTC(d)
            return i % 2 == 0 ? base.replacingOccurrences(of: "Z", with: ".123Z") : base
        }
        let dates = isoStrings.compactMap(MemosWireFormat.parseISO8601)
        #expect(dates.count == 2_000)

        func benchmarkParse(_ label: String, timestamps: [String], iterations: Int) {
            var parsedCount = 0
            let stats = measureMs(warmup: 2, iterations: iterations) {
                var count = 0
                for value in timestamps {
                    if MemosWireFormat.parseISO8601(value) != nil { count += 1 }
                }
                parsedCount = count
            }
            #expect(parsedCount == 2_000)
            print(formatBench(label, stats, extra: "ok=\(parsedCount)"))
        }
        benchmarkParse("Q1a_ParseISO8601_N2000", timestamps: isoStrings, iterations: 15)

        var formattedBytes = 0
        let q1Fmt = measureMs(warmup: 2, iterations: 15) {
            var b = 0
            for d in dates { b += MemosWireFormat.formatISO8601UTC(d).utf8.count }
            formattedBytes = b
        }
        print(formatBench("Q1b_FormatISO8601_N2000", q1Fmt, extra: "bytes=\(formattedBytes)"))

        // Q2 control uses the same whole-second createTime values as the full wire pass.
        let (places2k, snippets2k, memos2k) = makeSyntheticLibrary(snippetCount: 2_000, placeCount: 30, seed: 20270105, now: now)
        let plainTimes = memos2k.dropFirst(places2k.count).compactMap(\.createTime)
        benchmarkParse("Q2_ParseISO8601_PlainOnly_N2000", timestamps: plainTimes, iterations: 10)

        // Full Q2 includes place detection across 30 places and 2,000 snippets.
        var parsedSnippets = 0
        let q2Parse = measureMs(warmup: 2, iterations: 10) {
            var c = 0
            for dto in memos2k {
                if MemosWireFormat.parsePlaceMemo(dto.content)?.place != nil { continue }
                if let date = dto.createTime.flatMap(MemosWireFormat.parseISO8601),
                   MemosWireFormat.parseSnippetRecord(id: dto.name, rawContent: dto.content, createdAt: date, dataOrigin: .remote) != nil {
                    c += 1
                }
            }
            parsedSnippets = c
        }
        #expect(parsedSnippets == 2_000)
        print(formatBench("Q2_ParseMemosWire_N2000", q2Parse, extra: "snippets=\(parsedSnippets)"))

        // Q3: SnippetRepository.listSnippets search & filter (memory cache hit + disk library_cache.json cold load)
        let dir = try makeBenchDir("q3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let baseURL = URL(string: "https://cache.invalid")!
        let token = "bench-q3-token"
        let wallNow = Date()
        try LibraryCache(fileURL: paths.libraryCacheFileURL).save(
            snippets: snippets2k,
            places: places2k,
            baseURL: baseURL,
            token: token,
            syncedAt: wallNow
        )
        let env = [
            StoragePaths.qaEnvironmentKey: "1",
            StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: token
        ]
        let snapCache = LibrarySnapshotCache(initialState: nil)
        let provider = MemosCredentialProvider(paths: paths, environment: env)
        let warmRepo = SnippetRepository(provider: provider, snapshotCache: snapCache)
        let primed = try await warmRepo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: wallNow)
        #expect(primed.resolution == .online)
        #expect(!primed.snippets.isEmpty)

        let queries: [(String, SnippetQuery, Int)] = [
            ("Q3a_Search_EN2Words_Warm_N2000", SnippetQuery(windowHours: nil, status: .all, searchText: "swift concurrency"), 50),
            ("Q3b_Search_ZH2Words_Warm_N2000", SnippetQuery(windowHours: nil, status: .all, searchText: "架构 设计"), 50),
            ("Q3c_Search_RareMiss_Warm_N2000", SnippetQuery(windowHours: nil, status: .all, searchText: "zstdframe-unique-marker"), 1),
            ("Q3d_Filter_ConvID_Warm_N2000", SnippetQuery(windowHours: nil, status: .all, conversationID: "conv-42"), 1)
        ]
        for (label, query, minHits) in queries {
            var hitCount = 0
            let stat = try await measureAsyncMs(warmup: 2, iterations: 20) {
                let res = try await warmRepo.listSnippets(query, now: wallNow)
                hitCount = res.snippets.count
            }
            #expect(hitCount >= minHits, "\(label) expected >=\(minHits) hits, got \(hitCount)")
            print(formatBench(label, stat, extra: "hits=\(hitCount)"))
        }

        // Q3e: Disk cold CLI invocation (snapshotCache == nil, reads library_cache.json each time)
        let coldRepo = SnippetRepository(paths: paths, environment: env)
        let q3Disk = try await measureAsyncMs(warmup: 1, iterations: 10) {
            let res = try await coldRepo.listSnippets(
                SnippetQuery(windowHours: nil, status: .all, searchText: "swift concurrency"),
                now: wallNow
            )
            #expect(res.resolution == .online)
            #expect(res.snippets.count == 50)
        }
        print(formatBench("Q3e_Search_DiskCache_ColdCLI_N2000", q3Disk))

        // Q4: Outbox with 2x 2MiB ClipOriginal attachments present during disk cache read
        let outbox = OfflineOutbox(fileURL: paths.outboxFileURL)
        let blob = Data(repeating: 0xAB, count: 2 * 1024 * 1024)
        for idx in 0..<2 {
            let orig = try ClipOriginal(filename: "shot-\(idx).png", data: blob)
            try outbox.enqueue(OutboxEntry(
                clientClipId: "rw-orig-\(idx)",
                memoContent: "#rewind/pending #source/macos #rewind/original\n\n> **Source:** [Mac](https://example.com) · \(MemosWireFormat.formatISO8601UTC(wallNow))\n\nOriginal screenshot \(idx)",
                commentContent: nil,
                createdAt: wallNow,
                original: orig
            ))
        }
        let q4 = try await measureAsyncMs(warmup: 1, iterations: 10) {
            let res = try await coldRepo.listSnippets(
                SnippetQuery(windowHours: nil, status: .all),
                now: wallNow
            )
            #expect(res.resolution == .online)
            #expect(res.pendingOutboxCount == 2)
        }
        print(formatBench("Q4_List_DiskCache_With4MiBOutbox_N2000", q4))
    }

    @Test("Bench R1: LibraryProjector & AppCoordinator projection hotpath (N=1000)")
    @MainActor
    func benchLibraryProjection() async throws {
        guard enabled else { return }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (places, snippets, _) = makeSyntheticLibrary(snippetCount: 1_000, placeCount: 25, seed: 20270106, now: now)
        let hotCards = snippets.prefix(120).map(LibraryProjector.synthesizeRewindCard(from:))

        let r1Cold = measureMs(warmup: 1, iterations: 5) {
            _ = LibraryProjector.project(
                hotCards: hotCards,
                libraryRecords: snippets,
                activePlaces: places,
                scope: .all,
                searchText: "",
                focusedClipID: snippets.first?.id,
                now: now
            )
        }
        print(formatBench("R1a_LibraryProjector_Cold_N1000", r1Cold))

        let dir = try makeBenchDir("r1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        struct UnusedCapturer: SelectionCapturing {
            func captureFrontmostSelection() async throws -> CapturedSelection { throw RewindError.emptySelection }
        }
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: UnusedCapturer(),
            language: .zhHans
        )
        coordinator.places = places
        coordinator.cards = hotCards
        coordinator.libraryRecords = snippets
        _ = coordinator.libraryProjection

        // R1b: Focus stepping across 50 clips
        var focusIdx = 0
        let r1Focus = measureMs(warmup: 2, iterations: 50) {
            focusIdx = (focusIdx + 1) % 200
            coordinator.libraryFocusedClipID = snippets[focusIdx].id
            _ = coordinator.libraryProjection
        }
        print(formatBench("R1b_Coordinator_Projection_FocusStep_N1000", r1Focus))

        // R1c: Detail state load completion x 20
        var detailIdx = 0
        let r1Detail = measureMs(warmup: 1, iterations: 20) {
            detailIdx += 1
            let id = snippets[detailIdx].id
            let detail = CardDetail(
                context: nil,
                notes: [SnippetNote(id: "n-\(detailIdx)", author: "a", content: "note", createdAt: now)],
                isCompleteFromServer: true
            )
            coordinator.cachedCardDetails[id] = detail
            coordinator.cardDetailStates[id] = .loaded(detail)
            _ = coordinator.libraryProjection
        }
        print(formatBench("R1c_Coordinator_Projection_DetailLoad_N1000", r1Detail))

        // R1d: Incremental search typing
        let prefixes = ["s", "sw", "swi", "swif", "swift", "swift ", "swift c", "swift co", "swift con", "swift conc"]
        var pIdx = 0
        let r1Search = measureMs(warmup: 1, iterations: 10) {
            coordinator.librarySearchText = prefixes[pIdx % prefixes.count]
            pIdx += 1
            _ = coordinator.libraryProjection
        }
        coordinator.librarySearchText = ""
        print(formatBench("R1d_Coordinator_Projection_SearchType_N1000", r1Search))

        // R1e: checkedActionableCardIDs when 0 checked (called every render!)
        let r1Checked = measureMs(warmup: 2, iterations: 100) {
            _ = coordinator.checkedActionableCardIDs
        }
        print(formatBench("R1e_Coordinator_CheckedIDs_Empty_N1000", r1Checked))

        // R1f: HUD filteredCards in .allHistory (called 3-5x per HUD render!)
        coordinator.hudSection = .allHistory
        let r1HUDFiltered = measureMs(warmup: 2, iterations: 20) {
            _ = coordinator.filteredCards
        }
        print(formatBench("R1f_Coordinator_HUDFilteredCards_N1000", r1HUDFiltered))
    }
}
