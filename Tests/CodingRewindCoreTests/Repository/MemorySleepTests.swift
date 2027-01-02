// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

private struct SleepProtocolBox<T>: @unchecked Sendable {
    let value: T
}

private final class SleepMockURLProtocol: URLProtocol {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest, Data) async -> (Int, Data)] = [:]
    nonisolated(unsafe) private static var requestsBySuite: [String: [RecordedRequest]] = [:]

    static func register(suiteID: String, handler: @escaping @Sendable (URLRequest, Data) async -> (Int, Data)) {
        lock.lock()
        defer { lock.unlock() }
        handlers[suiteID] = handler
        requestsBySuite[suiteID] = []
    }

    static func unregister(suiteID: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers.removeValue(forKey: suiteID)
        requestsBySuite.removeValue(forKey: suiteID)
    }

    static func recordedRequests(suiteID: String) -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestsBySuite[suiteID] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".sleep.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".sleep.mock.local", with: "")
        let bodyData = Self.readBody(from: request)

        Self.lock.lock()
        let handler = Self.handlers[suiteID]
        Self.requestsBySuite[suiteID, default: []].append(
            RecordedRequest(
                method: request.httpMethod ?? "GET",
                url: url,
                body: String(decoding: bodyData, as: UTF8.self)
            )
        )
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        let box = SleepProtocolBox(value: self)
        Task.detached {
            let (status, respData) = await handler(req, bodyData)
            box.value.respond(url: url, status: status, data: respData)
        }
    }

    private func respond(url: URL, status: Int, data: Data) {
        if status < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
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

private actor MockMemosServer {
    struct StoredMemo: Sendable {
        let name: String
        let content: String
        let createTime: String
        var state: String
    }

    var memos: [String: StoredMemo]
    var commentsByMemo: [String: [[String: String]]]
    var failArchiveIDs: Set<String>
    var commentRequests: [String] = []
    var originalContents: [String: String]

    init(
        memos: [StoredMemo],
        commentsByMemo: [String: [[String: String]]] = [:],
        failArchiveIDs: Set<String> = []
    ) {
        var map: [String: StoredMemo] = [:]
        var orig: [String: String] = [:]
        for memo in memos {
            let id = memo.name.replacingOccurrences(of: "memos/", with: "")
            map[id] = memo
            orig[id] = memo.content
        }
        self.memos = map
        self.commentsByMemo = commentsByMemo
        self.failArchiveIDs = failArchiveIDs
        self.originalContents = orig
    }

    func setFailArchiveIDs(_ ids: Set<String>) {
        failArchiveIDs = ids
    }

    func snapshotState(id: String) -> String? {
        memos[id]?.state
    }

    func snapshotContent(id: String) -> String? {
        memos[id]?.content
    }

    func snapshotOriginalContent(id: String) -> String? {
        originalContents[id]
    }

    func snapshotCommentRequests() -> [String] {
        commentRequests
    }

    func handle(request: URLRequest, body: Data) -> (Int, Data) {
        guard let url = request.url else { return (400, Data()) }
        let method = request.httpMethod ?? "GET"
        let path = url.path
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary(
            (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { first, _ in first }
        )

        if method == "GET" && path == "/api/memos" {
            let requestedState = query["state"]
            let filtered = memos.values
                .filter { memo in
                    guard let requestedState, !requestedState.isEmpty else { return true }
                    return memo.state == requestedState
                }
                .sorted { $0.name < $1.name }
                .map { memo in
                    [
                        "name": memo.name,
                        "content": memo.content,
                        "createTime": memo.createTime,
                        "updateTime": memo.createTime,
                        "visibility": "PRIVATE",
                        "state": memo.state
                    ]
                }
            let payload: [String: Any] = ["memos": filtered]
            return (200, (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }

        if method == "GET" && path.hasPrefix("/api/memos/") && path.hasSuffix("/comments") {
            let id = path
                .replacingOccurrences(of: "/api/memos/", with: "")
                .replacingOccurrences(of: "/comments", with: "")
            commentRequests.append(id)
            let list = commentsByMemo[id] ?? []
            let payload: [String: Any] = ["comments": list]
            return (200, (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }

        if method == "PATCH" && path.hasPrefix("/api/memos/") {
            let id = path.replacingOccurrences(of: "/api/memos/", with: "")
            guard query["updateMask"] == "state",
                  let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  json.count == 1,
                  let nextState = json["state"] as? String,
                  nextState == "NORMAL" || nextState == "ARCHIVED" else {
                return (400, Data(#"{"message":"invalid patch"}"#.utf8))
            }
            if nextState == "ARCHIVED" && failArchiveIDs.contains(id) {
                return (500, Data(#"{"message":"injected failure"}"#.utf8))
            }
            guard var memo = memos[id] else {
                return (404, Data())
            }
            memo.state = nextState
            memos[id] = memo
            let payload: [String: Any] = [
                "name": memo.name,
                "content": memo.content,
                "createTime": memo.createTime,
                "updateTime": memo.createTime,
                "visibility": "PRIVATE",
                "state": memo.state
            ]
            return (200, (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }

        return (405, Data(#"{"message":"unexpected request"}"#.utf8))
    }
}

private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(nextUInt64() % UInt64(max(1, upperBound)))
    }

    mutating func nextDouble() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }
}

private func makeSleepMockClient() -> MemosClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SleepMockURLProtocol.self]
    return MemosClient(session: URLSession(configuration: config))
}

private func makeTempDir() throws -> URL {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".test-data/sleep-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeMemoContent(
    status: String = "ready",
    source: String = "x",
    title: String? = nil,
    sourceURL: String? = nil,
    body: String,
    isoDate: String = "2026-12-01T10:00:00Z"
) -> String {
    var lines = ["#rewind/\(status) #source/\(source)", ""]
    if let title {
        lines.append("> **Title:** \(title)")
    }
    if let sourceURL {
        lines.append("> **Source:** [Post](\(sourceURL)) · \(isoDate)")
    } else {
        lines.append("> **Source:** Post · \(isoDate)")
    }
    lines.append("")
    lines.append(body)
    return lines.joined(separator: "\n")
}

private func percentile(_ sortedValues: [Double], _ p: Double) -> Double {
    guard !sortedValues.isEmpty else { return 0 }
    let idx = min(sortedValues.count - 1, max(0, Int((p * Double(sortedValues.count - 1)).rounded())))
    return sortedValues[idx]
}

@Suite("MemorySleep Lossless Triage Engine & Ledger Suite", .serialized)
struct MemorySleepTests {
    @Test("Layer 1 normalizes NFC/NFD, whitespace, and tracking URLs while keeping distinct quotes from same URL separate")
    func layer1NormalizationAndBareURLSafety() throws {
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let oldDate = now.addingTimeInterval(-96 * 3600)
        let recentDate = now.addingTimeInterval(-2 * 3600)

        let strippedA = MemorySleepEngine.normalizeURLStrippingTracking(
            "HTTPS://X.COM/User/Status/42/?utm_source=ios&utm_campaign=share&s=20&t=abc&b=2&fbclid=xyz&a=1&_hsenc=h1&_hsmi=h2&mkt_tok=m1&yclid=y1&mc_cid=c1&mc_eid=e1&spm=s1&feature=f1&igsh=i1&si=si1&ref=r1&ref_src=rs&ref_url=ru&gclid=g1"
        )
        let strippedB = MemorySleepEngine.normalizeURLStrippingTracking(
            "https://x.com/User/Status/42?a=1&b=2"
        )
        #expect(strippedA == "https://x.com/User/Status/42?a=1&b=2")
        #expect(strippedA == strippedB)
        #expect(MemorySleepEngine.normalizeURLStrippingTracking("https://EXAMPLE.com/") == "https://example.com/")

        let nfcText = "Caf\u{00E9}   Swift\n\tConcurrency  https://EXAMPLE.com/post/?utm_medium=web&s=12"
        let nfdText = "cafe\u{0301} swift concurrency https://example.com/post?t=99"
        #expect(
            MemorySleepEngine.normalizeTextForFingerprint(nfcText)
                == MemorySleepEngine.normalizeTextForFingerprint(nfdText)
        )

        let inputs: [MemorySleepInput] = [
            // Exact text dupes (NFC vs NFD + whitespace + tracking URL), anchor should be id-rich (noteCount > hasMetadata > older > id)
            MemorySleepInput(
                id: "dup-older",
                memoName: "memos/dup-older",
                sourcePlatform: "x",
                sourceURL: "https://example.com/a?utm_source=1",
                verbatimText: nfcText,
                createdAt: oldDate.addingTimeInterval(-100),
                noteCount: 0,
                hasMetadata: false
            ),
            MemorySleepInput(
                id: "dup-rich",
                memoName: "memos/dup-rich",
                title: "Rich Anchor",
                sourcePlatform: "x",
                sourceURL: "https://example.com/a?s=20",
                verbatimText: nfdText,
                createdAt: oldDate,
                noteCount: 2,
                hasMetadata: true
            ),
            MemorySleepInput(
                id: "dup-meta",
                memoName: "memos/dup-meta",
                title: "Meta Only",
                sourcePlatform: "x",
                sourceURL: "https://example.com/a",
                verbatimText: nfdText,
                createdAt: oldDate.addingTimeInterval(-500),
                noteCount: 0,
                hasMetadata: true
            ),
            // Bare URL dupes (empty body + bare URL body)
            MemorySleepInput(
                id: "bare-1",
                memoName: "memos/bare-1",
                sourcePlatform: "x",
                sourceURL: "https://x.com/author/status/999/?s=20&t=111",
                verbatimText: "https://x.com/author/status/999?utm_source=share",
                createdAt: oldDate.addingTimeInterval(-50)
            ),
            MemorySleepInput(
                id: "bare-2",
                memoName: "memos/bare-2",
                sourcePlatform: "x",
                sourceURL: "https://x.com/author/status/999?ref=home",
                verbatimText: "   \n\t  ",
                createdAt: oldDate
            ),
            // Distinct excerpts from the SAME URL must NOT merge!
            MemorySleepInput(
                id: "quote-1",
                memoName: "memos/quote-1",
                sourcePlatform: "browser",
                sourceURL: "https://blog.example.com/deep-dive?utm_source=rss",
                verbatimText: "Structured concurrency prevents detached task leaks during cancellation.",
                createdAt: oldDate
            ),
            MemorySleepInput(
                id: "quote-2",
                memoName: "memos/quote-2",
                sourcePlatform: "browser",
                sourceURL: "https://blog.example.com/deep-dive?utm_source=twitter",
                verbatimText: "Sparse inverted indexes paired with Cauchy-Schwarz bounds skip dead pairs.",
                createdAt: oldDate
            ),
            // Recent item (<72h), archived item, and place item must be excluded.
            MemorySleepInput(
                id: "too-new",
                memoName: "memos/too-new",
                sourcePlatform: "x",
                verbatimText: nfdText,
                createdAt: recentDate
            ),
            MemorySleepInput(
                id: "already-archived",
                memoName: "memos/already-archived",
                sourcePlatform: "x",
                verbatimText: nfdText,
                createdAt: oldDate,
                state: "ARCHIVED"
            ),
            MemorySleepInput(
                id: "place-item",
                memoName: "memos/place-item",
                sourcePlatform: "place",
                verbatimText: nfdText,
                createdAt: oldDate,
                isPlace: true
            )
        ]

        let report = try MemorySleepEngine.analyze(
            inputs: inputs,
            config: MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.85, maxClusterSize: 50),
            now: now,
            environment: [:]
        )

        #expect(report.readOnly)
        #expect(report.summary.scannedTotal == 10)
        #expect(report.summary.eligibleCount == 7)
        #expect(report.summary.exactClusterCount == 2)
        #expect(report.summary.approxClusterCount == 0)
        #expect(report.summary.duplicateCandidateCount == 3)
        #expect(report.summary.pruningUsed)
        #expect(!report.summary.disabled)

        let bodyCluster = try #require(report.clusters.first { $0.fingerprint?.hasPrefix("body:") == true })
        #expect(bodyCluster.anchor.id == "dup-rich")
        #expect(bodyCluster.duplicates.map(\.id) == ["dup-meta", "dup-older"])

        let urlCluster = try #require(report.clusters.first { $0.fingerprint?.hasPrefix("url:") == true })
        #expect(urlCluster.anchor.id == "bare-1")
        #expect(urlCluster.duplicates.map(\.id) == ["bare-2"])

        // Distinct quotes must never appear in any cluster.
        let clusteredIDs = Set(report.clusters.flatMap { [$0.anchor.id] + $0.duplicates.map(\.id) })
        #expect(!clusteredIDs.contains("quote-1"))
        #expect(!clusteredIDs.contains("quote-2"))
        #expect(!clusteredIDs.contains("too-new"))
        #expect(!clusteredIDs.contains("already-archived"))
        #expect(!clusteredIDs.contains("place-item"))
    }

    private func checkParity(
        _ inputs: [MemorySleepInput], threshold: Double, now: Date, maxClusterSize: Int = 50
    ) throws -> [(Int, Int, Double)] {
        let config = MemorySleepConfig(olderThanHours: 0, similarityThreshold: threshold, maxClusterSize: maxClusterSize)
        let naive = [MemorySleepEngine.disablePruneEnvironmentKey: "1"]
        let expected = MemorySleepEngine.matchedEdgesForTesting(
            inputs: inputs, threshold: threshold, usePruning: true, environment: naive
        )
        let reference = try MemorySleepEngine.analyze(inputs: inputs, config: config, now: now, environment: naive)
        #expect(!reference.summary.pruningUsed)
        for environment in [[:], [MemorySleepEngine.disableFastpathEnvironmentKey: "1"]] {
            let edges = MemorySleepEngine.matchedEdgesForTesting(
                inputs: inputs, threshold: threshold, usePruning: true, environment: environment
            )
            let identical = edges.elementsEqual(expected) { a, b in
                a.0 == b.0 && a.1 == b.1 && a.2.bitPattern == b.2.bitPattern
            }
            #expect(identical, "Edge or score mismatch at \(threshold) with \(environment)")
            let report = try MemorySleepEngine.analyze(inputs: inputs, config: config, now: now, environment: environment)
            #expect(report.summary.pruningUsed)
            #expect(report.clusters == reference.clusters)
        }
        return expected
    }

    @Test("Equal-DF term order keeps the IEEE-754 threshold edge at exactly 0.85")
    func thresholdBitParity() throws {
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let inputs = [[1, 2, 1, 1, 2, 3], [2, 2, 1, 1, 3, 1]].enumerated().map { i, counts in
            let words = counts.enumerated().flatMap { term, count in
                Array(repeating: "word\(term)", count: count)
            }
            return MemorySleepInput(
                id: "doc\(i)", memoName: "memos/doc\(i)", sourcePlatform: "x",
                verbatimText: words.joined(separator: " "), createdAt: now
            )
        }
        let boundary = 0.85
        for threshold in [boundary, boundary.nextUp, boundary.nextDown] {
            let edges = try checkParity(inputs, threshold: threshold, now: now)
            #expect(edges.map { $0.2.bitPattern } == (threshold > boundary ? [] : [boundary.bitPattern]))
        }
    }

    @Test("Layer 2 keeps case-sensitive Unicode scalars, private terms in norms and tied edges under the hub cap")
    func sharedCleaningPreservesTokenization() throws {
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let texts = [
            "AAKİbb", "aa bb", "AAkİbb", "aa bb private private", "界 東京", "東京 界",
            "CC DD", "DD CC", "cc!dd", "dd?cc", "cc~dd", "dd-cc", "cc:dd",
            "e\u{301} HtTpS://EXAMPLE.com/?s=1", "é https://example.com/"
        ]
        let inputs = texts.enumerated().map { i, text in
            MemorySleepInput(id: "doc\(i)", memoName: "memos/doc\(i)", sourcePlatform: "x",
                             verbatimText: text, createdAt: now)
        }
        _ = try checkParity(inputs, threshold: 0.85, now: now, maxClusterSize: 2)
    }

    @Test("Layer 2 pruned Bayardo + Cauchy-Schwarz matches naive O(N^2) with 0 FN and 0 FP across bilingual corpus")
    func layer2ExactParityAcrossThresholds() throws {
        var rng = SeededRNG(seed: 20261226)
        let enVocab = [
            "swift", "actor", "isolation", "memos", "archive", "ledger",
            "cosine", "prefix", "prune", "vector", "cache", "unicode",
            "sqlite", "latency", "concurrency", "snapshot", "anchor", "cluster"
        ]
        let zhVocab = [
            "架构设计", "并发安全", "归档账本", "原文不可变", "余弦相似度",
            "前缀剪枝", "知识图谱", "碎片记忆", "去重引擎", "倒排索引", "延迟优化"
        ]
        let jaVocab = ["設計方針", "全文検索", "非同期処理", "キャッシュ", "復元可能"]
        let koVocab = ["메모리", "아카이브", "중복제거", "동시성", "인덱스"]

        let now = Date(timeIntervalSince1970: 1_798_000_000)
        var corpus: [MemorySleepInput] = []
        corpus.reserveCapacity(300)

        for i in 0..<300 {
            let text: String
            if i >= 20 && rng.nextDouble() < 0.35 {
                // Near-duplicate derived from an earlier document with slight edits and tracking URL noise.
                let base = corpus[rng.nextInt(i)].verbatimText
                let extraEN = enVocab[rng.nextInt(enVocab.count)]
                let extraZH = zhVocab[rng.nextInt(zhVocab.count)]
                text = "\(base) \(extraEN) \(extraZH) https://x.com/test/status/\(i)?utm_source=s\(i)&s=20"
            } else {
                var parts: [String] = []
                for _ in 0..<(5 + rng.nextInt(5)) {
                    parts.append(enVocab[rng.nextInt(enVocab.count)])
                }
                for _ in 0..<(2 + rng.nextInt(3)) {
                    parts.append(zhVocab[rng.nextInt(zhVocab.count)])
                }
                if rng.nextDouble() < 0.5 {
                    parts.append(jaVocab[rng.nextInt(jaVocab.count)])
                }
                if rng.nextDouble() < 0.5 {
                    parts.append(koVocab[rng.nextInt(koVocab.count)])
                }
                text = parts.joined(separator: " ")
            }
            corpus.append(
                MemorySleepInput(
                    id: String(format: "doc-%03d", i),
                    memoName: String(format: "memos/doc-%03d", i),
                    sourcePlatform: i % 2 == 0 ? "x" : "antigravity",
                    verbatimText: text,
                    createdAt: now.addingTimeInterval(-Double(100 + i) * 3600)
                )
            )
        }

        for threshold in [0.80, 0.85, 0.92, 0.99] {
            _ = try checkParity(corpus, threshold: threshold, now: now)
        }
    }

    @Test("Hub protection caps both exact and approximate #source/x clusters at <= 50 with hubCapped = true")
    func hubProtectionCapsOversizedClusters() throws {
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let oldDate = now.addingTimeInterval(-120 * 3600)

        let approxHubInputs: [MemorySleepInput] = (0..<80).map { idx in
            let suffix = idx % 2 == 0 ? "alpha" : "beta"
            return MemorySleepInput(
                id: String(format: "hub-a-%02d", idx),
                memoName: String(format: "memos/hub-a-%02d", idx),
                sourcePlatform: "x",
                verbatimText: "Distributed consensus architecture notes Raft Paxos quorum replication log compaction failover state machine snapshot \(suffix) v\(idx)",
                createdAt: oldDate.addingTimeInterval(-Double(idx) * 10)
            )
        }
        let approxReport = try MemorySleepEngine.analyze(
            inputs: approxHubInputs,
            config: MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.85, maxClusterSize: 50),
            now: now,
            environment: [:]
        )
        #expect(!approxReport.clusters.isEmpty)
        #expect(approxReport.clusters.allSatisfy { $0.memberCount <= 50 && $0.hubCapped })
        #expect(approxReport.summary.hubCappedClusterCount == approxReport.clusters.count)

        let exactHubInputs: [MemorySleepInput] = (0..<80).map { idx in
            MemorySleepInput(
                id: String(format: "hub-e-%02d", idx),
                memoName: String(format: "memos/hub-e-%02d", idx),
                sourcePlatform: "x",
                verbatimText: "Identical viral thread retweeted across timeline https://x.com/hub/status/1?s=\(idx)",
                createdAt: oldDate.addingTimeInterval(-Double(idx) * 10)
            )
        }
        let exactReport = try MemorySleepEngine.analyze(
            inputs: exactHubInputs,
            config: MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.85, maxClusterSize: 50),
            now: now,
            environment: [:]
        )
        #expect(exactReport.clusters.count == 2)
        #expect(exactReport.clusters.allSatisfy { $0.memberCount <= 50 && $0.hubCapped })
        #expect(exactReport.clusters.map(\.memberCount).sorted() == [30, 50])
    }

    @Test("Dynamic env rollback switches take effect immediately without static caching")
    func dynamicEnvironmentRollbackSwitches() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = try StoragePaths(dataDirectoryURL: tempDir)

        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let oldDate = now.addingTimeInterval(-100 * 3600)
        let inputs: [MemorySleepInput] = [
            MemorySleepInput(
                id: "m1",
                memoName: "memos/m1",
                sourcePlatform: "x",
                verbatimText: "Swift structured concurrency task group cancellation propagation design pattern",
                createdAt: oldDate
            ),
            MemorySleepInput(
                id: "m2",
                memoName: "memos/m2",
                sourcePlatform: "x",
                verbatimText: "Swift structured concurrency task group cancellation propagation design notes",
                createdAt: oldDate.addingTimeInterval(-60)
            )
        ]

        // Toggle CODING_REWIND_NO_SLEEP_PRUNE dynamically in the same process.
        let prunedReport = try MemorySleepEngine.analyze(
            inputs: inputs,
            config: MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.80),
            now: now,
            environment: [:]
        )
        let naiveReport = try MemorySleepEngine.analyze(
            inputs: inputs,
            config: MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.80),
            now: now,
            environment: [MemorySleepEngine.disablePruneEnvironmentKey: "1"]
        )
        #expect(prunedReport.summary.pruningUsed)
        #expect(!naiveReport.summary.pruningUsed)
        #expect(prunedReport.clusters == naiveReport.clusters)

        // Toggle CODING_REWIND_NO_SLEEP_TRIAGE dynamically via ProcessInfo environment.
        let suiteID = "env-\(UUID().uuidString.lowercased())"
        let baseURL = URL(string: "https://\(suiteID).sleep.mock.local")!
        let isoOld = "2026-12-01T08:00:00Z"
        let server = MockMemosServer(memos: [
            .init(name: "memos/a1", content: makeMemoContent(body: "Shared duplicate content for rollback test", isoDate: isoOld), createTime: isoOld, state: "NORMAL"),
            .init(name: "memos/a2", content: makeMemoContent(body: "Shared duplicate content for rollback test", isoDate: isoOld), createTime: isoOld, state: "NORMAL")
        ])
        SleepMockURLProtocol.register(suiteID: suiteID) { req, data in
            await server.handle(request: req, body: data)
        }
        defer { SleepMockURLProtocol.unregister(suiteID: suiteID) }

        let client = makeSleepMockClient()
        let baseEnv = [
            StoragePaths.dataDirEnvironmentKey: tempDir.path,
            StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: "tok-sleep"
        ]
        let enabledRepo = SnippetRepository(paths: paths, environment: baseEnv, client: client)
        let applied = try await enabledRepo.applyDuplicateTriage(
            MemorySleepConfig(olderThanHours: 0, similarityThreshold: 0.85),
            now: now
        )
        let batchID = try #require(applied.batchID)
        #expect(applied.archivedMemoNames.count == 1)

        // Now disable triage dynamically in ProcessInfo environment and verify triage/apply disabled while undo STILL works.
        setenv(MemorySleepEngine.disableTriageEnvironmentKey, "1", 1)
        defer { unsetenv(MemorySleepEngine.disableTriageEnvironmentKey) }
        #expect(!MemorySleepEngine.isTriageEnabled())

        let disabledEnv = baseEnv.merging([MemorySleepEngine.disableTriageEnvironmentKey: "1"]) { _, new in new }
        let disabledRepo = SnippetRepository(paths: paths, environment: disabledEnv, client: client)

        let disabledReport = try await disabledRepo.triageDuplicates(
            MemorySleepConfig(olderThanHours: 0, similarityThreshold: 0.85),
            now: now
        )
        #expect(disabledReport.summary.disabled)
        #expect(disabledReport.clusters.isEmpty)

        var threwDisabled = false
        do {
            _ = try await disabledRepo.applyDuplicateTriage(
                MemorySleepConfig(olderThanHours: 0, similarityThreshold: 0.85),
                now: now
            )
        } catch RewindError.invalidMetadataUpdate {
            threwDisabled = true
        }
        #expect(threwDisabled)

        // Recovery MUST succeed even when CODING_REWIND_NO_SLEEP_TRIAGE=1.
        let boundary = now.addingTimeInterval(MemorySleepLedger.retentionSeconds)
        let expired = boundary.addingTimeInterval(1)
        let before = try Data(contentsOf: paths.sleepBatchesFileURL)
        let ledger = MemorySleepLedger(fileURL: paths.sleepBatchesFileURL)
        #expect(try disabledRepo.listSleepBatches(now: boundary).map(\.batchID) == [batchID])
        #expect(try ledger.findBatch(id: batchID, now: boundary) != nil)
        #expect(try disabledRepo.listSleepBatches(now: expired).isEmpty)
        #expect(try ledger.findBatch(id: batchID, now: expired) == nil)
        let requestCount = SleepMockURLProtocol.recordedRequests(suiteID: suiteID).count
        await #expect(throws: RewindError.snippetNotFound(batchID)) {
            try await disabledRepo.undoDuplicateTriage(batchID: batchID, now: expired)
        }
        #expect(SleepMockURLProtocol.recordedRequests(suiteID: suiteID).count == requestCount)
        #expect(try Data(contentsOf: paths.sleepBatchesFileURL) == before)

        let undoResult = try await disabledRepo.undoDuplicateTriage(batchID: batchID, now: boundary)
        #expect(undoResult.restoredMemoNames == applied.archivedMemoNames)
        #expect(!undoResult.alreadyRestored)
        #expect(undoResult.failed.isEmpty)

        unsetenv(MemorySleepEngine.disableTriageEnvironmentKey)
        #expect(MemorySleepEngine.isTriageEnabled())
    }

    @Test("Batch notes normalize aliases, merge by ID, sort and tolerate missing or damaged storage")
    func batchLocalNotes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalNotesStore(fileURL: dir.appendingPathComponent("notes.json"))
        #expect(store.loadAllNotes().isEmpty)
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let old = SnippetNote(id: "n1", author: "user", content: "old", createdAt: date)
        let updated = SnippetNote(id: "n1", author: "user", content: "new", createdAt: date)
        let early = SnippetNote(id: "n2", author: "user", content: "first", createdAt: date.addingTimeInterval(-10))
        try store.appendNote(old, for: " memos/a ")
        #expect(store.loadAllNotes()["a"] == store.loadNotes(for: "memos/a"))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode([
            "memos/a": [old, early], "a": [updated], " memos/b ": [old, updated], "bad/id": [early]
        ])
        try data.write(to: store.fileURL)
        #expect(store.loadAllNotes() == ["a": [early, updated], "b": [updated]])
        try Data("{".utf8).write(to: store.fileURL)
        #expect(store.loadAllNotes().isEmpty)
    }

    @Test("A live rollback restores per-request notes and re-enabling refreshes after the last comment await")
    func dynamicFastpathAndLateNotes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let store = LocalNotesStore(fileURL: paths.localNotesFileURL)
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let suiteID = "notes-\(UUID().uuidString.lowercased())"
        let server = MockMemosServer(memos: ["a", "b"].map { id in
            .init(name: "memos/\(id)", content: makeMemoContent(body: "same text"),
                  createTime: "2026-12-01T08:00:00Z", state: "NORMAL")
        })
        SleepMockURLProtocol.register(suiteID: suiteID) { request, data in
            if request.url?.path == "/api/memos/b/comments" {
                let note = SnippetNote(id: "late", author: "user", content: "added during fetch", createdAt: now)
                try? store.appendNote(note, for: "memos/a")
            }
            return await server.handle(request: request, body: data)
        }
        defer { SleepMockURLProtocol.unregister(suiteID: suiteID) }
        let repo = SnippetRepository(paths: paths, environment: [
            StoragePaths.qaEnvironmentKey: "1",
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).sleep.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-sleep"
        ], client: makeSleepMockClient())
        let key = MemorySleepEngine.disableFastpathEnvironmentKey
        let previous = ProcessInfo.processInfo.environment[key]
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let config = MemorySleepConfig(olderThanHours: 0)
        setenv(key, "1", 1)
        #expect(!MemorySleepEngine.isFastpathEnabled())
        let legacy = try await repo.triageDuplicates(config, now: now)
        #expect(legacy.clusters.first?.anchor.noteCount == 0)
        #expect(try store.removeNotes(for: "a"))
        unsetenv(key)
        #expect(MemorySleepEngine.isFastpathEnabled())
        let fast = try await repo.triageDuplicates(config, now: now)
        #expect(fast.clusters.first?.anchor.id == "a")
        #expect(fast.clusters.first?.anchor.noteCount == 1)
    }

    @Test("MemorySleepLedger enforces >30d rolling retention, 0600 permissions, and stores zero memo bodies")
    func ledgerRetentionAndZeroBodyStorage() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = try StoragePaths(dataDirectoryURL: tempDir)
        let ledger = MemorySleepLedger(fileURL: paths.sleepBatchesFileURL)

        #expect(try ledger.loadBatches().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: ledger.fileURL.appendingPathExtension("lock").path))

        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let day31Ago = now.addingTimeInterval(-31 * 24 * 3600)
        let day29Ago = now.addingTimeInterval(-29 * 24 * 3600)

        try ledger.recordBatch(
            batchID: "batch-31d",
            memoNames: ["memos/old-1"],
            clusterCount: 1,
            olderThanHours: 72,
            similarityThreshold: 0.85,
            now: day31Ago
        )
        try ledger.recordBatch(
            batchID: "batch-29d",
            memoNames: ["memos/recent-1"],
            clusterCount: 1,
            olderThanHours: 72,
            similarityThreshold: 0.85,
            now: day29Ago
        )
        try ledger.recordBatch(
            batchID: "batch-now",
            memoNames: ["memos/new-1", "memos/new-1"],
            clusterCount: 1,
            olderThanHours: 72,
            similarityThreshold: 0.85,
            now: now
        )

        let batches = try ledger.loadBatches(now: now)
        #expect(batches.map(\.batchID) == ["batch-now", "batch-29d"])
        #expect(batches.first?.memoNames == ["memos/new-1"])

        var st = stat()
        #expect(stat(paths.sleepBatchesFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let rawJSON = try String(contentsOf: paths.sleepBatchesFileURL, encoding: .utf8)
        #expect(!rawJSON.contains("verbatim"))
        #expect(!rawJSON.contains("content"))
    }

    @Test("Mock HTTP round-trip verifies partial failure recording, undo restoration, zero DELETE, zero content PATCH")
    func mockHTTPRoundTripStrictStateOnlyPatch() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = try StoragePaths(dataDirectoryURL: tempDir)
        let suiteID = "rt-\(UUID().uuidString.lowercased())"
        let baseURL = URL(string: "https://\(suiteID).sleep.mock.local")!
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let isoOld = "2026-12-01T08:00:00Z"
        let dupBody = "Exact lossless verbatim line\nWith preserved   spacing e\u{0301} and 汉字。"

        let memos: [MockMemosServer.StoredMemo] = [
            .init(name: "memos/c-anchor-notes", content: makeMemoContent(body: dupBody, isoDate: isoOld), createTime: "2026-12-05T08:00:00Z", state: "NORMAL"),
            .init(name: "memos/c-dup-ok", content: makeMemoContent(body: dupBody, isoDate: isoOld), createTime: "2026-12-01T08:00:00Z", state: "NORMAL"),
            .init(name: "memos/c-dup-fail", content: makeMemoContent(body: dupBody, isoDate: isoOld), createTime: "2026-12-02T08:00:00Z", state: "NORMAL"),
            .init(name: "memos/singleton-1", content: makeMemoContent(body: "Unique standalone thought that must not fetch comments.", isoDate: isoOld), createTime: isoOld, state: "NORMAL")
        ]
        let formattedNote = try MemosWireFormat.formatNoteComment(
            note: "Keep this one!",
            author: "user",
            createdAt: now.addingTimeInterval(-3600)
        )
        let comments: [String: [[String: String]]] = [
            "c-anchor-notes": [
                ["name": "memos/note-1", "content": formattedNote, "createTime": "2026-12-06T08:00:00Z"]
            ]
        ]
        let server = MockMemosServer(memos: memos, commentsByMemo: comments, failArchiveIDs: ["c-dup-fail"])
        SleepMockURLProtocol.register(suiteID: suiteID) { req, data in
            await server.handle(request: req, body: data)
        }
        defer { SleepMockURLProtocol.unregister(suiteID: suiteID) }

        // Seed hotCache so we verify archived IDs are evicted.
        let hotCache = HotCache(fileURL: paths.hotCacheFileURL)
        try hotCache.saveCards([
            RewindCard(id: "c-anchor-notes", rawContent: memos[0].content, status: .ready, sourcePlatform: "x", sourceTitle: "Post", verbatimText: dupBody, createdAt: now.addingTimeInterval(-3600)),
            RewindCard(id: "c-dup-ok", rawContent: memos[1].content, status: .ready, sourcePlatform: "x", sourceTitle: "Post", verbatimText: dupBody, createdAt: now.addingTimeInterval(-3600))
        ], now: now)

        let repo = SnippetRepository(
            paths: paths,
            environment: [
                StoragePaths.dataDirEnvironmentKey: tempDir.path,
                StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
                StoragePaths.memosTokenEnvironmentKey: "tok-rt"
            ],
            client: makeSleepMockClient()
        )

        let report = try await repo.triageDuplicates(MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.85), now: now)
        #expect(report.clusters.count == 1)
        #expect(report.clusters[0].anchor.id == "c-anchor-notes")
        #expect(report.clusters[0].anchor.noteCount == 1)
        let fetchedComments = await server.snapshotCommentRequests()
        #expect(Set(fetchedComments) == ["c-anchor-notes", "c-dup-ok", "c-dup-fail"])
        #expect(!fetchedComments.contains("singleton-1"))

        let applied = try await repo.applyDuplicateTriage(MemorySleepConfig(olderThanHours: 72, similarityThreshold: 0.85), now: now)
        let batchID = try #require(applied.batchID)
        #expect(applied.archivedMemoNames == ["memos/c-dup-ok"])
        #expect(applied.failed.map(\.memoName) == ["memos/c-dup-fail"])
        #expect(await server.snapshotState(id: "c-anchor-notes") == "NORMAL")
        #expect(await server.snapshotState(id: "c-dup-ok") == "ARCHIVED")
        #expect(await server.snapshotState(id: "c-dup-fail") == "NORMAL")
        #expect(hotCache.loadCards(now: now).map(\.id) == ["c-anchor-notes"])

        let batches = try repo.listSleepBatches(now: now)
        #expect(batches.count == 1)
        #expect(batches[0].memoNames == ["memos/c-dup-ok"])
        #expect(batches[0].undoneAt == nil)

        let undone = try await repo.undoDuplicateTriage(batchID: batchID, now: now.addingTimeInterval(60))
        #expect(undone.restoredMemoNames == ["memos/c-dup-ok"])
        #expect(!undone.alreadyRestored)
        #expect(undone.failed.isEmpty)
        #expect(await server.snapshotState(id: "c-dup-ok") == "NORMAL")

        let undoneAgain = try await repo.undoDuplicateTriage(batchID: batchID, now: now.addingTimeInterval(120))
        #expect(undoneAgain.alreadyRestored)
        #expect(undoneAgain.restoredMemoNames.isEmpty)

        // Verify zero DELETE, zero content PATCH, and 100% unchanged content on server.
        let recorded = SleepMockURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recorded.allSatisfy { $0.method != "DELETE" })
        for req in recorded where req.method == "PATCH" {
            #expect(req.url.query == "updateMask=state")
            #expect(!req.body.contains("content"))
            let json = try #require((try JSONSerialization.jsonObject(with: Data(req.body.utf8))) as? [String: String])
            #expect(json.keys.count == 1)
            #expect(json["state"] == "NORMAL" || json["state"] == "ARCHIVED")
        }
        for memo in memos {
            let id = memo.name.replacingOccurrences(of: "memos/", with: "")
            let current = await server.snapshotContent(id: id)
            let original = await server.snapshotOriginalContent(id: id)
            #expect(current == original)
        }
    }

    @Test("2,000-memo synthetic bilingual benchmark verifies 100% edge equivalence and reports T0 vs T1 p50/p95")
    func benchmark2000MemosParityAndTiming() throws {
        var rng = SeededRNG(seed: 42_2000)
        let now = Date(timeIntervalSince1970: 1_798_000_000)
        let oldDate = now.addingTimeInterval(-120 * 3600)
        let topicsEN = [
            "compiler", "memory", "scheduler", "protocol", "serialization", "throughput",
            "index", "graph", "storage", "checkpoint", "snapshot", "metadata",
            "encryption", "sandbox", "latency", "pipeline", "vector", "tokenizer",
            "benchmark", "profiling", "consensus", "replication", "partition", "recovery"
        ]
        let topicsZH = [
            "系统架构", "性能优化", "检索加速", "无损归档", "版本回滚", "中文分词",
            "双语语料", "记忆整理", "语义去重", "缓存一致性", "边界校验", "并发队列",
            "哈希指纹", "特征提取", "图谱链接", "权限隔离", "审计日志", "异常恢复"
        ]

        var inputs: [MemorySleepInput] = []
        inputs.reserveCapacity(2000)

        // 120 Hub distractors (#source/x viral thread variants).
        for i in 0..<120 {
            inputs.append(
                MemorySleepInput(
                    id: String(format: "hub-%04d", i),
                    memoName: String(format: "memos/hub-%04d", i),
                    sourcePlatform: "x",
                    sourceURL: "https://x.com/viral/status/777?utm_source=feed&s=\(i)",
                    verbatimText: "Breaking thread on Swift Memory Sleep lossless triage engine with three layer deduplication and reversible archive ledger item\(i)",
                    createdAt: oldDate.addingTimeInterval(-Double(i))
                )
            )
        }

        // 1,880 mixed bilingual memos with NFC/NFD variants and near-duplicates.
        for i in 120..<2000 {
            let text: String
            if i >= 200 && i % 10 == 0 {
                let base = inputs[120 + rng.nextInt(i - 120)].verbatimText
                let extra = topicsEN[rng.nextInt(topicsEN.count)]
                text = "\(base) \(extra) caf\u{00E9} https://x.com/note/status/\(i)?utm_campaign=c\(i)&t=\(i)"
            } else if i >= 200 && i % 10 == 1 {
                let base = inputs[120 + rng.nextInt(i - 120)].verbatimText
                text = base.replacingOccurrences(of: "caf\u{00E9}", with: "cafe\u{0301}")
            } else {
                var tokens: [String] = []
                for _ in 0..<(10 + rng.nextInt(8)) {
                    tokens.append(topicsEN[rng.nextInt(topicsEN.count)])
                }
                for _ in 0..<(3 + rng.nextInt(4)) {
                    tokens.append(topicsZH[rng.nextInt(topicsZH.count)])
                }
                tokens.append("uid\(i)")
                text = tokens.joined(separator: " ")
            }
            inputs.append(
                MemorySleepInput(
                    id: String(format: "memo-%04d", i),
                    memoName: String(format: "memos/memo-%04d", i),
                    sourcePlatform: i % 3 == 0 ? "x" : "antigravity",
                    verbatimText: text,
                    createdAt: oldDate.addingTimeInterval(-Double(i))
                )
            )
        }

        #if DEBUG
        let defaultIters = 1
        #else
        let defaultIters = 7
        #endif
        let iters = max(1, Int(ProcessInfo.processInfo.environment["CODING_REWIND_BENCH_ITERS"] ?? "") ?? defaultIters)
        let threshold = 0.85

        var naiveSamples: [Double] = []
        var prunedSamples: [Double] = []
        var naiveEdges: [(Int, Int, Double)] = []
        var prunedEdges: [(Int, Int, Double)] = []

        for _ in 0..<iters {
            let t0Dur = ContinuousClock().measure {
                naiveEdges = MemorySleepEngine.matchedEdgesForTesting(inputs: inputs, threshold: threshold, usePruning: false)
            }
            naiveSamples.append(Double(t0Dur.components.seconds) * 1000.0 + Double(t0Dur.components.attoseconds) / 1e15)

            let t1Dur = ContinuousClock().measure {
                prunedEdges = MemorySleepEngine.matchedEdgesForTesting(inputs: inputs, threshold: threshold, usePruning: true)
            }
            prunedSamples.append(Double(t1Dur.components.seconds) * 1000.0 + Double(t1Dur.components.attoseconds) / 1e15)
        }

        let naivePairs = Set(naiveEdges.map { "\($0.0)-\($0.1)" })
        let prunedPairs = Set(prunedEdges.map { "\($0.0)-\($0.1)" })
        #expect(prunedPairs == naivePairs)
        #expect(prunedEdges.count == naiveEdges.count)

        naiveSamples.sort()
        prunedSamples.sort()
        let naiveP50 = percentile(naiveSamples, 0.50)
        let naiveP95 = percentile(naiveSamples, 0.95)
        let prunedP50 = percentile(prunedSamples, 0.50)
        let prunedP95 = percentile(prunedSamples, 0.95)
        let jsonLine = String(
            format: "{\"benchmark\":\"memory_sleep_2000\",\"iters\":%d,\"edges\":%d,\"t0_naive_p50_ms\":%.2f,\"t0_naive_p95_ms\":%.2f,\"t1_pruned_p50_ms\":%.2f,\"t1_pruned_p95_ms\":%.2f,\"exact_parity\":true}",
            iters,
            prunedEdges.count,
            naiveP50,
            naiveP95,
            prunedP50,
            prunedP95
        )
        print(jsonLine)
    }
}
