// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import os
import Testing

private final class CorePerfMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data) -> (Int, [String: String], Data)

    struct RecordedCall: Sendable {
        let method: String
        let url: URL
        let rangeHeader: String?
        let authorization: String?
        let body: Data
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]
    private nonisolated(unsafe) static var calls: [String: [RecordedCall]] = [:]

    static func register(suiteID: String, handler: @escaping Handler) {
        lock.lock()
        handlers[suiteID] = handler
        calls[suiteID] = []
        lock.unlock()
    }

    static func unregister(suiteID: String) {
        lock.lock()
        handlers.removeValue(forKey: suiteID)
        calls.removeValue(forKey: suiteID)
        lock.unlock()
    }

    static func recordedCalls(suiteID: String) -> [RecordedCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls[suiteID] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".coreperf.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host,
              let suiteID = host.components(separatedBy: ".coreperf.mock.local").first else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let bodyData = Self.readBody(from: request)
        Self.lock.lock()
        let handler = Self.handlers[suiteID]
        Self.calls[suiteID, default: []].append(
            RecordedCall(
                method: request.httpMethod ?? "GET",
                url: url,
                rangeHeader: request.value(forHTTPHeaderField: "Range"),
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                body: bodyData
            )
        )
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        let (status, headers, payload) = handler(request, bodyData)
        if status < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }

        var mergedHeaders = headers
        if mergedHeaders["Content-Type"] == nil {
            mergedHeaders["Content-Type"] = "application/json"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: mergedHeaders
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct CorePerfStubCapturer: SelectionCapturing {
    let selection: CapturedSelection
    func captureFrontmostSelection() async throws -> CapturedSelection { selection }
}

@Suite("Core Perf & Resilience Regression Suite")
struct CorePerfAndResilienceTests {
    private func makeScratchDir() throws -> URL {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".test-data/test-coreperf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMockClient() -> MemosClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CorePerfMockURLProtocol.self]
        return MemosClient(session: URLSession(configuration: config))
    }

    @Test("RFC3339 matches Foundation down to Date bits and UTC rounding across the epoch")
    func wireDateEquivalence() {
        let key = "CODING_REWIND_NO_FAST_ISO8601"
        let original = ProcessInfo.processInfo.environment[key]
        defer {
            if let original { setenv(key, original, 1) } else { unsetenv(key) }
        }
        let fractions = (1...9).map { String("123999999".prefix($0)) }
        var values = [
            "2026-01-02t03:04:05Z", "2024-02-29t12:34:56.789z",
            "0001-01-01T00:00:00Z", "1500-03-01T12:00:00Z", "1582-10-04T23:59:59Z",
            "1582-10-10T00:00:00Z", "1582-10-15T00:00:00Z", "9999-12-31T23:59:59Z",
            "2000-02-29T00:00:00+08:00", "2024-02-29T23:59:59-23:59", "1970-01-01T00:00:00z",
            "1900-02-29T00:00:00Z", "2024-04-31T00:00:00Z", "2024-13-00T24:60:60Z",
            "2024-01-01T00:00:00+24:00", "2024-01-01T00:00:00+07:60", "2024-01-01T00:00:00-0700",
            "2024-01-01T00:00:00.1234567890Z", "2024-01-01T00:00:00.", "2024-01-01T00:00:00.Z",
            "2024-01-01T00:00:00.1", "2024-01-01T00:00:00.9Zjunk", "0000-00-00T00:00:00Z", "", "bad"
        ]
        for fraction in fractions {
            values += ["1969-12-31T23:59:59.\(fraction)Z", "2001-01-01T00:00:00.\(fraction)Z",
                       "2024-03-01T00:01:02.\(fraction)+08:00", "2024-02-29T23:59:59.\(fraction)-04:30"]
        }
        setenv(key, "1", 1)
        let expected = values.map(MemosWireFormat.parseISO8601)
        var dates = expected.compactMap { $0 }
        for epoch: Double in [-62_135_769_600, -12_219_292_800, -5_359_564_801, -1, 0, 1, 978_307_200, 1_800_000_000, 253_402_300_800] {
            for delta in [-1.0, -0.9999, -0.5001, -0.00051, -0.0005, -0.00049, 0, 0.99999] {
                dates.append(Date(timeIntervalSince1970: epoch + delta))
            }
        }
        dates += [Double.nan, .infinity, -.infinity].map(Date.init(timeIntervalSince1970:))
        let formatted = dates.map(MemosWireFormat.formatISO8601UTC)
        unsetenv(key)
        for (raw, date) in zip(values, expected) {
            let actual = MemosWireFormat.parseISO8601(raw)
            #expect(actual?.timeIntervalSinceReferenceDate.bitPattern == date?.timeIntervalSinceReferenceDate.bitPattern, "\(raw)")
        }
        for (date, reference) in zip(dates, formatted) {
            #expect(MemosWireFormat.formatISO8601UTC(date) == reference, "\(date.timeIntervalSince1970)")
        }
    }

    @Test("Wire scanning preserves tag rules, URL validation, mixed line endings and verbatim bytes")
    func wireScanning() throws {
        for tag in ["#ReWinD", "##SOURCE/foo", " #source ", "#a\u{7F}", "中文\u{200B}标签"] {
            #expect(ClipTags.sanitizeCustomTag(tag) == nil)
        }
        #expect(ClipTags.sanitizeCustomTag("##SourceCode") == "SourceCode")
        #expect(ClipTags.sanitizeCustomTag(" #自\0定义 ") == "自定义")
        #expect(MemosWireFormat.trimTrailingHorizontalWhitespace("  label"[...]) == "  label")
        let body = "  e\u{301}\r\n> **Source:** unchanged\r\n\n"
        for separator in ["\r\n", "\n", "\r"] {
            for space in [" ", "\t", "\u{3000}"] {
                let header = ["#rewind/ready\(space)#source/web\(space)#Tag\(space)#tag", "",
                              "> **Title:** 中文", "> **Source:** [Site](https://example.org/a-b/2) · 2026-01-02T03:04:05Z", "", ""]
                let raw = header.joined(separator: separator) + body
                let record = try #require(MemosWireFormat.parseSnippetRecord(
                    id: "memos/rw-scan", rawContent: raw, createdAt: Date(), dataOrigin: .remote
                ))
                #expect(record.tags == ["Tag"])
                #expect(record.title == "中文")
                #expect(record.sourceURL == "https://example.org/a-b/2")
                #expect(record.verbatimText.utf8.elementsEqual(body.utf8))
            }
        }
        for link in ["https:///missing", "http://", "https://e.org/\u{200B}", "https://x y", "https://e.org:bad"] {
            #expect(MemosWireFormat.parseSourceLine("[Site](\(link))").url == nil)
        }
    }

    @Test("Search, ranking, literal and parsed session URLs, bounded and unbounded filters agree")
    func queryFastPathParity() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let url = try #require(URL(string: "https://query.coreperf.mock.local"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ref = try #require(PlaceRef(tag: "project/fast"))
        let place = PlaceRecord(ref: ref, title: "Swift 资料库", aliases: ["Café"])
        let sources = ["conversation://Case-42", "dsh-session://case-42", "conversation:///Case-42/",
                       "conversation://case%2D42", "https://chatgpt.com/c/Case-42",
                       "conversation://other/Case-42", "dsh-session://Case-42?tab=1", "https://example.com"]
        let unicodeBody = "aBcD EF Straße ς ſ dottedİ Kelvin xe\u{0301} 神社 架構\u{FE00} 東京-42 한글 テスト Mixed中文ABC か\u{3099} 가 丽 tail\u{212A}"
        let records = sources.enumerated().map { i, source in
            SnippetRecord(id: "rw-\(i)", status: i == 0 ? .synthesized : .ready, sourcePlatform: "Mac",
                          title: i == 2 ? "SWIFT" : nil, sessionTopic: i == 3 ? "swift" : nil,
                          contextSummary: "search Summary", keywords: i == 4 ? ["Swift"] : [],
                          sourceTitle: "Source", sourceURL: source,
                          verbatimText: i == 6 ? unicodeBody : "Swift 设计 e\u{301} 🧑🏽‍💻",
                          createdAt: now.addingTimeInterval(-Double(i / 2)), dataOrigin: .remote,
                          conversationContext: i == 7 ? CaptureContext(sessionTitle: "s", sessionID: "case-42", prompt: "p") : nil,
                          tags: i == 5 ? ["#project/fast"] : [])
        }
        try LibraryCache(fileURL: paths.libraryCacheFileURL).save(snippets: records.reversed(), places: [place],
                                                                 baseURL: url, token: "fixture", syncedAt: now)
        func repository(_ rollback: Bool) -> SnippetRepository {
            SnippetRepository(paths: paths, environment: [
                StoragePaths.memosURLEnvironmentKey: url.absoluteString, StoragePaths.memosTokenEnvironmentKey: "fixture",
                StoragePaths.qaEnvironmentKey: "1", "CODING_REWIND_NO_QUERY_FASTPATH": rollback ? "1" : "0"
            ], client: makeMockClient())
        }
        let fast = repository(false), legacy = repository(true)
        var queries = ["swift 设计", "sWiFt", "cafe\u{301}", "资料库", "é 🧑🏽‍💻", "BCD ef", "strasse", "Σ", "summary", "project/fast", "missing",
                       "İ", "dottedi", "kelvin", "tailk", "straße", "ss", "xe", "xé", "神社", "架構", "東京-42", "한글", "テスト", "中文abc", "mixed",
                       "が", "가", "丽"]
            .map { SnippetQuery(searchText: $0) }
        queries += [SnippetQuery(conversationID: "CASE-42"), SnippetQuery(conversationID: "conversation://case-42"),
                    SnippetQuery(sourcePlatform: "mac", limit: 2), SnippetQuery(place: ref, limit: 1),
                    SnippetQuery(status: .all, resultLimit: .unbounded)]
        for query in queries {
            let a = try await fast.listSnippets(query, now: now)
            let b = try await legacy.listSnippets(query, now: now)
            #expect(a == b, "\(query)")
            #expect(a.resolution == .online)
        }
        let ranked = try await fast.listSnippets(SnippetQuery(searchText: "swift"), now: now)
        #expect(ranked.snippets.prefix(4).map(\.id) == ["rw-2", "rw-4", "rw-5", "rw-3"])
    }

    @Test("Outbox metadata rejects damaged JSON, fields and originals without decoding attachment bytes")
    func outboxMetadataParity() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let empty = try ClipOriginal(filename: "empty.txt", data: Data())
        try outbox.enqueue(OutboxEntry(clientClipId: "rw-empty", memoContent: "empty attachment",
                                       commentContent: nil, original: empty))
        let queued = try String(contentsOf: outbox.fileURL, encoding: .utf8)
        let fields = #""clientClipId":"rw-1","memoContent":"body","createdAt":"2024-01-01T00:00:00Z""#
        let good = #"{"filename":"f","data":"\/w=="}"#
        let alphabet = #"{"filename":"f","data":"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"}"#
        let invalid = "@[`{.:*,-_".map { #"{"filename":"f","data":"\#($0)AAA"}"# }
        let rows = ([good, "null", alphabet, #"{"filename":"","data":"AA=="}"#, "{}", "true", #"{"filename":1,"data":"AA=="}"#,
                    #"{"filename":"f","data":1}"#, #"{"filename":"f","data":"!bad"}"#,
                    #"{"filename":"f","data":"==="}"#, #"{"data":"AA=="}"#,
                    #"{"filename":"f","data":"AA"}"#, #"{"filename":"f"}"#] + invalid)
            .enumerated().map { index, original in
                let row = fields.replacingOccurrences(of: "rw-1", with: "rw-row-\(index)")
                return "{\(row),\"original\":\(original)}"
            }
            + ["{\(fields),\"remoteMemoID\":3}", "{\(fields),\"originalUploadAttempted\":0}", "{\(fields)", "{}"]
        try AtomicFile.writeUTF8(queued + rows.joined(separator: "\n"), to: outbox.fileURL)
        let full = outbox.loadEntries()
        #expect(full.map(\.clientClipId) == ["rw-empty", "rw-row-0", "rw-row-1", "rw-row-2", "rw-row-3"])
        #expect(full.first?.original == empty)
        #expect(full.last?.original?.filename == "")
        for flag in ["0", "1"] {
            let metadata = outbox.loadMetadataEntries(environment: ["CODING_REWIND_NO_QUERY_FASTPATH": flag])
            #expect(metadata.count == full.count)
            #expect(metadata.map(\.clientClipId) == full.map(\.clientClipId))
            #expect(metadata.map(\.createdAt) == full.map(\.createdAt))
            #expect(metadata.map(\.memoContent) == full.map(\.memoContent))
        }
    }

    @Test("Only ENOENT skips the tombstone lock, dangling symlinks remain unsafe")
    func tombstoneFastPath() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let url = dir.appendingPathComponent("pending-remote-deletes.json")
        let fast = PendingRemoteDeleteStore(paths: paths, environment: ["CODING_REWIND_NO_QUERY_FASTPATH": "0"])
        let legacy = PendingRemoteDeleteStore(paths: paths, environment: ["CODING_REWIND_NO_QUERY_FASTPATH": "1"])
        #expect(try fast.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("lock").path))
        #expect(try legacy.load().isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("lock").path))
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: dir.appendingPathComponent("missing"))
        #expect(throws: RewindError.self) { try fast.load() }
        #expect(throws: RewindError.self) { try legacy.load() }
    }

    @Test("Slim snapshots never satisfy hot-card readers, including rollback within five seconds")
    func hotCardIsolation() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let suite = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suite) }
        let url = try #require(URL(string: "https://\(suite).coreperf.mock.local"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let iso = MemosWireFormat.formatISO8601UTC(now)
        let memo = MemoWireDTO(name: "memos/rw-hot", content: "#rewind/ready #source/macos\n\n> **Source:** [Mac](macos://mac) · \(iso)\n\nBody", createTime: iso)
        let body = try JSONEncoder().encode(["memos": [memo]])
        CorePerfMockURLProtocol.register(suiteID: suite) { _, _ in (200, [:], body) }
        let cache = LibrarySnapshotCache(initialState: nil)
        func repo(_ flag: String) -> SnippetRepository {
            let provider = MemosCredentialProvider(paths: paths, environment: [
                StoragePaths.qaEnvironmentKey: "1", StoragePaths.memosURLEnvironmentKey: url.absoluteString,
                StoragePaths.memosTokenEnvironmentKey: "fixture", "CODING_REWIND_NO_QUERY_FASTPATH": flag
            ])
            return SnippetRepository(provider: provider, client: makeMockClient(), snapshotCache: cache)
        }
        let fast = repo("0")
        _ = try await fast.listSnippets(now: now)
        #expect(cache.withLock { $0?.snapshot.includesHotCards } == false)
        #expect(fast.libraryCache.load()?.syncedAt == now)
        let full = try await fast.loadLibrarySnapshot(now: now)
        #expect(full.includesHotCards)
        #expect(full.hotCards.map(\.id) == ["rw-hot"])
        #expect(CorePerfMockURLProtocol.recordedCalls(suiteID: suite).count == 1)
        fast.invalidateSnapshotCache()
        _ = try await fast.listSnippets(now: now)
        #expect(cache.withLock { $0?.snapshot.includesHotCards } == false)
        _ = try await repo("1").listSnippets(now: now)
        #expect(cache.withLock { $0?.snapshot.hotCards.map(\.id) } == ["rw-hot"])
        fast.invalidateSnapshotCache()
        _ = try await fast.listKnowledgeTensions(now: now)
        #expect(cache.withLock { $0?.snapshot.includesHotCards } == false)
        fast.invalidateSnapshotCache()
        _ = try await fast.listPlaces()
        #expect(cache.withLock { $0?.snapshot.includesHotCards } == false)
        let empty = try await fast.loadLibrarySnapshot(now: Date())
        #expect(empty.hotCards.isEmpty)
        #expect(empty.includesHotCards)
        let deadline = cache.withLock { $0?.expires }
        _ = try await fast.loadLibrarySnapshot(now: Date())
        #expect(cache.withLock { $0?.expires } == deadline)
    }

    @Test("Offline detail reads use credential-scoped old records only after local misses, never for mutations")
    func offlineDetailBoundary() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let suite = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suite) }
        let url = try #require(URL(string: "https://\(suite).coreperf.mock.local"))
        let status = OSAllocatedUnfairLock(initialState: -1)
        CorePerfMockURLProtocol.register(suiteID: suite) { _, _ in (status.withLock { $0 }, [:], Data()) }
        let env = [StoragePaths.qaEnvironmentKey: "1", StoragePaths.memosURLEnvironmentKey: url.absoluteString,
                   StoragePaths.memosTokenEnvironmentKey: "fixture"]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())
        let old = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 14 * 86400)
        let context = CaptureContext(sessionTitle: "Session", sessionID: "old", prompt: "Question")
        let cached = SnippetNote(id: "cached", author: "server", content: "Only cached", createdAt: old)
        let shared = SnippetNote(id: "shared", author: "me", content: "Both", createdAt: old.addingTimeInterval(2))
        let added = SnippetNote(id: "added", author: "me", content: "Local", createdAt: old.addingTimeInterval(1))
        let record = SnippetRecord(id: "rw-old", status: .ready, sourcePlatform: "macos", sourceTitle: "Mac",
                                   verbatimText: "中文\r\nBody", createdAt: old, dataOrigin: .remote,
                                   conversationContext: context, notes: [cached, shared])
        try repo.libraryCache.save(snippets: [record], places: [], baseURL: url, token: "fixture", syncedAt: old)
        try repo.localNotesStore.appendNote(shared, for: record.id)
        try repo.localNotesStore.appendNote(added, for: record.id)
        let detail = try await repo.getSnippet(id: "memos/rw-old")
        #expect(detail.dataOrigin == .localCache)
        #expect(detail.notes == [cached, added, shared])
        #expect(detail.conversationContext == context)
        #expect(detail.verbatimText.utf8.elementsEqual(record.verbatimText.utf8))
        #expect(throws: RewindError.snippetNotFound(record.id)) {
            try repo.loadLocalSnippet(id: record.id, includeContext: true, now: Date())
        }
        await #expect(throws: RewindError.self) {
            try await repo.updateSnippetMetadata(id: record.id, patch: SnippetMetadataPatch(title: "denied"))
        }
        #expect(CorePerfMockURLProtocol.recordedCalls(suiteID: suite).allSatisfy { $0.method == "GET" })
        status.withLock { $0 = 503 }
        let withoutContext = try await repo.getSnippet(id: record.id, includeContext: false)
        #expect(withoutContext.conversationContext == nil)
        #expect(withoutContext.notes == detail.notes)
        await #expect(throws: RewindError.self) { try await repo.appendSnippetNote(id: record.id, content: "denied") }
        let local = SnippetRepository(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], client: makeMockClient())
        await #expect(throws: RewindError.self) { try await local.appendSnippetNote(id: record.id, content: "denied") }
        #expect(repo.localNotesStore.loadNotes(for: record.id) == [added, shared])
        var wrong = env
        wrong[StoragePaths.memosTokenEnvironmentKey] = "different"
        let other = SnippetRepository(paths: paths, environment: wrong, client: makeMockClient())
        await #expect(throws: RewindError.self) { try await other.getSnippet(id: record.id) }
        try repo.pendingRemoteDeletes.record(record.id)
        await #expect(throws: RewindError.self) { try await repo.getSnippet(id: record.id) }
        try repo.pendingRemoteDeletes.clear(record.id)
        for code in [404, 401] {
            status.withLock { $0 = code }
            do {
                _ = try await repo.getSnippet(id: record.id)
                Issue.record("Unexpected library fallback on HTTP \(code)")
            } catch RewindError.httpError(let actual, _) {
                #expect(actual == code)
            }
        }
        #expect(repo.libraryCache.load() == nil)
    }

    @Test("A configuration change in flight cannot relabel the source of a completed interval")
    func intervalUsesTheEndpointThatProducedTheSnapshot() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"))
        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }
        let original = try #require(URL(string: "https://\(suiteID).coreperf.mock.local"))
        let next = "https://other.invalid"
        try paths.saveMemosURLString(original.absoluteString)
        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            guard req.httpMethod == "GET", req.url?.path == "/api/memos" else { return (404, [:], Data()) }
            do { try paths.saveMemosURLString(next) } catch { return (500, [:], Data()) }
            return (200, [:], Data(#"{"memos":[]}"#.utf8))
        }
        let env = [StoragePaths.qaEnvironmentKey: "1", StoragePaths.memosTokenEnvironmentKey: "fixture"]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let interval = SnippetInterval(start: start, end: start.addingTimeInterval(60))
        var query = SnippetQuery()
        query.interval = interval
        let result = try await repo.listSnippets(query)
        let expected = try interval.page([], limit: 500, status: query.status, resolution: .online,
                                         pending: 0, baseURL: original)
        #expect(paths.readConfiguredMemosURLString(environment: env) == next)
        #expect(result.coverage == "complete")
        #expect(result.sourceInstance == expected.sourceInstance)
    }

    // MARK: - Deliverable 2B: ContextCommentWireFormat 7,680 UTF-8 Byte Budget

    @Test("ContextCommentWireFormat enforces strict 7680 UTF-8 byte budget on CJK and emoji, truncating Recent Turns first")
    func contextCommentEnforcesUTF8ByteBudgetPreservingMetadataAndLead() throws {
        // 3,200 CJK chars = 9,600 UTF-8 bytes (< 4,000 characters, but > 8,192 bytes!)
        let cjkTurn1 = "早期轮次：" + String(repeating: "汉", count: 1_600)
        let cjkTurn2 = "近期代码：\n```swift\n" + String(repeating: "文", count: 1_500) + "\n```"
        let emojiTurn = "尾部表情：" + String(repeating: "🚀", count: 500) // 2,000 UTF-8 bytes

        let context = CaptureContext(
            sessionTitle: "UTF-8 字节预算回归测试",
            sessionID: "conv-utf8-budget-001",
            lead: .sessionOpening("这是会话开场白，必须完整保留，不能被 Recent Turns 挤掉。"),
            prompt: "请分析 Memos 8192 字节内容上限与 UTF-8 截断策略。",
            recentTurns: [
                ConversationTurn(role: "User", text: cjkTurn1),
                ConversationTurn(role: "Assistant", text: cjkTurn2),
                ConversationTurn(role: "User", text: emojiTurn)
            ],
            messageAnchor: MessageAnchor(stepIndex: 14, turnIndex: 3, role: .assistant)
        )

        let formatted = MemosWireFormat.formatContextComment(context)
        #expect(formatted.utf8.count <= 7_680)
        #expect(formatted.hasPrefix(MemosWireFormat.contextCommentMarker))

        let parsed = try #require(MemosWireFormat.parseContextComment(formatted))
        #expect(parsed.sessionID == "conv-utf8-budget-001")
        #expect(parsed.sessionTitle == "UTF-8 字节预算回归测试")
        #expect(parsed.prompt == "请分析 Memos 8192 字节内容上限与 UTF-8 截断策略。")
        #expect(parsed.sessionOpening == "这是会话开场白，必须完整保留，不能被 Recent Turns 挤掉。")
        #expect(parsed.messageAnchor == MessageAnchor(stepIndex: 14, turnIndex: 3, role: .assistant))
        #expect(!parsed.recentTurns.isEmpty)

        // Even when Prompt + Page Lead alone exceed 7,680 UTF-8 bytes with unbalanced code fence,
        // output MUST stay <= 7,680 UTF-8 bytes, preserve Session ID, and remain valid parseable UTF-8.
        let giantPrompt = "```markdown\n" + String(repeating: "语", count: 2_600) // 7,800+ UTF-8 bytes, unclosed fence
        let giantLead = String(repeating: "导", count: 1_000) // 3,000 UTF-8 bytes
        let extremeContext = CaptureContext(
            sessionTitle: "Extreme Overflow",
            sessionID: "conv-extreme-002",
            lead: .pageLead(giantLead),
            prompt: giantPrompt,
            recentTurns: [ConversationTurn(role: "User", text: String(repeating: "丢", count: 500))]
        )
        let extremeFormatted = MemosWireFormat.formatContextComment(extremeContext)
        #expect(extremeFormatted.utf8.count <= 7_680)
        let extremeParsed = try #require(MemosWireFormat.parseContextComment(extremeFormatted))
        #expect(extremeParsed.sessionID == "conv-extreme-002")
        #expect(!extremeParsed.prompt.isEmpty)
        #expect(extremeParsed.pageLead != nil)
        #expect(extremeParsed.recentTurns.isEmpty)
    }

    // MARK: - Deliverable 2A: Outbox 4xx/429 Dead-Letter Quarantine

    @Test("OfflineOutbox.flush quarantines deterministic 4xx/429 RESOURCE_EXHAUSTED to 0600 dead-letter while retaining transient errors")
    func outboxFlushQuarantinesDeterministicFailuresAndKeepsTransientRetries() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let outbox = OfflineOutbox(fileURL: paths.outboxFileURL)
        let now = Date(timeIntervalSince1970: 1_763_200_000)

        func makeEntry(_ id: String, body: String, comment: String? = nil) -> OutboxEntry {
            OutboxEntry(
                clientClipId: id,
                memoContent: "#rewind/pending #source/macos\n\n\(body)",
                commentContent: comment,
                createdAt: now
            )
        }

        try outbox.enqueue(makeEntry("rw-poison-400", body: "bad request poison"))
        try outbox.enqueue(makeEntry("rw-poison-429-len", body: "oversize poison", comment: "<!-- rewind-context-v1 -->\nPrompt: huge"))
        try outbox.enqueue(makeEntry("rw-transient-429", body: "rate limited transient"))
        try outbox.enqueue(makeEntry("rw-transient-401", body: "auth expired transient"))
        try outbox.enqueue(makeEntry("rw-transient-403", body: "proxy acl transient"))
        try outbox.enqueue(makeEntry("rw-transient-408", body: "timeout transient"))
        try outbox.enqueue(makeEntry("rw-transient-503", body: "server busy transient"))
        try outbox.enqueue(makeEntry("rw-transient-net", body: "offline transient"))
        try outbox.enqueue(makeEntry("rw-ok", body: "healthy clip"))

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            let components = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
            let memoId = components?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
            let path = req.url?.path ?? ""

            if path == "/api/memos", req.httpMethod == "POST" {
                switch memoId {
                case "rw-poison-400":
                    return (400, [:], Data(#"{"code":3,"message":"content too long"}"#.utf8))
                case "rw-poison-429-len":
                    let dto = MemoWireDTO(name: "memos/rw-poison-429-len", content: "#rewind/pending #source/macos\n\noversize poison", visibility: "PRIVATE")
                    return (200, [:], try! JSONEncoder().encode(dto))
                case "rw-transient-429":
                    return (429, [:], Data(#"{"message":"Too Many Requests - rate limit exceeded"}"#.utf8))
                case "rw-transient-401":
                    return (401, [:], Data(#"{"message":"unauthorized"}"#.utf8))
                case "rw-transient-403":
                    return (403, [:], Data(#"{"message":"forbidden by temporary proxy ACL"}"#.utf8))
                case "rw-transient-408":
                    return (408, [:], Data(#"{"message":"request timeout"}"#.utf8))
                case "rw-transient-503":
                    return (503, [:], Data(#"{"message":"service unavailable"}"#.utf8))
                case "rw-transient-net":
                    return (-1, [:], Data())
                case "rw-ok":
                    let dto = MemoWireDTO(name: "memos/rw-ok", content: "#rewind/pending #source/macos\n\nhealthy clip", visibility: "PRIVATE")
                    return (200, [:], try! JSONEncoder().encode(dto))
                default:
                    return (404, [:], Data())
                }
            }
            if path == "/api/memos/rw-poison-429-len/comments", req.httpMethod == "POST" {
                return (429, [:], Data(#"{"code":8,"status":"RESOURCE_EXHAUSTED","message":"content length exceeds limit of 8192 bytes"}"#.utf8))
            }
            return (404, [:], Data())
        }

        let client = makeMockClient()
        let baseURL = URL(string: "https://\(suiteID).coreperf.mock.local")!

        let first = try await outbox.flush(using: client, baseURL: baseURL, token: "tok")
        #expect(first.flushed.map(\.clientClipId) == ["rw-ok"])

        let remainingIDs = Set(first.remaining.map(\.clientClipId))
        #expect(remainingIDs == [
            "rw-transient-429",
            "rw-transient-401",
            "rw-transient-403",
            "rw-transient-408",
            "rw-transient-503",
            "rw-transient-net"
        ])

        let deadLetters = outbox.loadDeadLetterEntries()
        #expect(deadLetters.map(\.entry.clientClipId) == ["rw-poison-400", "rw-poison-429-len"])
        #expect(deadLetters[0].statusCode == 400)
        #expect(deadLetters[0].reason.contains("content too long"))
        #expect(deadLetters[1].statusCode == 429)
        #expect(deadLetters[1].reason.contains("RESOURCE_EXHAUSTED"))

        var st = stat()
        #expect(lstat(paths.outboxDeadLetterFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Second flush MUST NOT hit the network for quarantined poison pills!
        let callCountBeforeSecond = CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID).count
        _ = try await outbox.flush(using: client, baseURL: baseURL, token: "tok")
        let secondCalls = Array(CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID).dropFirst(callCountBeforeSecond))
        let secondMemoIDs = secondCalls.compactMap {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "memoId" })?.value
        }
        #expect(!secondMemoIDs.contains("rw-poison-400"))
        #expect(!secondMemoIDs.contains("rw-poison-429-len"))
    }

    @Test("AppCoordinator.captureSelection quarantines deterministic 429 RESOURCE_EXHAUSTED instead of poisoning outbox")
    @MainActor
    func coordinatorCaptureQuarantinesDeterministicFailure() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                return (429, [:], Data(#"{"code":8,"status":"RESOURCE_EXHAUSTED","message":"content length limit exceeded"}"#.utf8))
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-qa",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: makeMockClient(),
            capturer: CorePerfStubCapturer(
                selection: CapturedSelection(
                    text: "Oversized clip body",
                    bundleIdentifier: "com.apple.Notes",
                    appName: "Notes"
                )
            ),
            language: .en
        )

        let outcome = await coordinator.captureSelection()
        if case .failed(.httpError(let statusCode, _)) = outcome {
            #expect(statusCode == 429)
        } else {
            Issue.record("Expected .failed(.httpError(429, ...)), got \(outcome)")
        }
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.outbox.loadDeadLetterEntries().count == 1)
        #expect(coordinator.outbox.loadDeadLetterEntries().first?.statusCode == 429)
        #expect(coordinator.cards.isEmpty)
    }

    // MARK: - Deliverable 4: AppCoordinator.libraryProjection Memoization

    @Test("AppCoordinator.libraryProjection memoizes O(1) across repeated reads and invalidates on every input mutation")
    @MainActor
    func libraryProjectionMemoizesAndInvalidatesOnInputMutations() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC(now)
        let ref = try #require(PlaceRef(tag: "project/swift"))
        let placeMemo = MemoWireDTO(
            name: "memos/\(ref.memoID)",
            content: MemosWireFormat.formatPlaceMemo(PlaceRecord(ref: ref, title: "Swift")),
            createTime: iso
        )
        let clip1 = MemoWireDTO(
            name: "memos/rw-memo-1",
            content: "#rewind/ready #source/antigravity #project/swift #role/claim\n\n> **Title:** Claim One\n> **Source:** [AGY](conversation://c1) · \(iso)\n\nClaim body one",
            createTime: iso
        )
        let clip2 = MemoWireDTO(
            name: "memos/rw-memo-2",
            content: "#rewind/ready #source/chatgpt #role/question\n\n> **Title:** Question Two\n> **Source:** [ChatGPT](https://chatgpt.com/c/c2) · \(iso)\n\nQuestion body two",
            createTime: iso
        )

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }
        let listPayload = try JSONEncoder().encode(["memos": [placeMemo, clip1, clip2]])
        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "GET", req.url?.path == "/api/memos" {
                return (200, [:], listPayload)
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-qa",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: makeMockClient(),
            capturer: CorePerfStubCapturer(
                selection: CapturedSelection(text: "x", bundleIdentifier: "com.apple.Notes", appName: "Notes")
            ),
            language: .en
        )

        // Single unified refresh(includeLibrary: true) populates both cards & libraryRecords in 1 scan
        await coordinator.refresh(includeLibrary: true)
        #expect(CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID).filter { $0.url.path == "/api/memos" }.count == 1)
        #expect(coordinator.cards.count == 2)
        #expect(coordinator.libraryRecords?.count == 2)
        #expect(coordinator.places.count == 1)

        let first = coordinator.libraryProjection
        let baselineComputes = coordinator.libraryProjectionComputeCount
        #expect(baselineComputes == 1)
        #expect(first.visibleItems.count == 2)

        // Repeated reads during view updates must be O(1) with ZERO recomputation
        for _ in 0..<25 {
            let repeated = coordinator.libraryProjection
            #expect(repeated == first)
        }
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes)

        // Search text change invalidates cache
        coordinator.librarySearchText = "Question"
        let searched = coordinator.libraryProjection
        #expect(searched.visibleItems.map(\.id) == ["rw-memo-2"])
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 1)
        _ = coordinator.libraryProjection
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 1)

        // Scope change invalidates cache
        coordinator.librarySearchText = ""
        coordinator.libraryScope = .place(ref)
        let scoped = coordinator.libraryProjection
        #expect(scoped.visibleItems.map(\.id) == ["rw-memo-1"])
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 2)

        // Focused clip change invalidates cache
        coordinator.libraryScope = .all
        coordinator.libraryFocusedClipID = "rw-memo-2"
        let focused = coordinator.libraryProjection
        #expect(focused.inspectedItem?.id == "rw-memo-2")
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 3)

        // Detail state & cached detail changes invalidate cache
        let loadedDetail = CardDetail(context: nil, notes: [SnippetNote(id: "n1", author: "a", content: "note", createdAt: now)], isCompleteFromServer: true)
        coordinator.cachedCardDetails["rw-memo-2"] = loadedDetail
        coordinator.cardDetailStates["rw-memo-2"] = .loaded(loadedDetail)
        let withDetail = coordinator.libraryProjection
        #expect(withDetail.inspectedDetailState == .loaded(loadedDetail))
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 4)

        // Compare bench change invalidates cache
        coordinator.libraryCompareBenchClipIDs = ["rw-memo-1", "rw-memo-2"]
        let withBench = coordinator.libraryProjection
        #expect(withBench.compareBench.isActive)
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 5)

        // Archived clip set & triage count changes invalidate cache
        coordinator.triagedInSessionCount += 1
        let withTriage = coordinator.libraryProjection
        #expect(withTriage.triageProgress.triagedInSessionCount == 1)
        #expect(coordinator.libraryProjectionComputeCount == baselineComputes + 6)
    }

    // MARK: - Deliverable 5: MemosClient.uploadOriginal Fast Verification

    @Test("MemosClient.uploadOriginal skips preflight 404 GET on brand-new upload and verifies 64-byte Range 206")
    func uploadOriginalBrandNewSkipsPreflightAndUsesRangePrefixVerification() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))

        let payload = Data((0..<(256 * 1024)).map { UInt8($0 & 0xFF) })
        let original = try ClipOriginal(filename: "diagram.png", data: payload)
        let clipID = "rw-orig-fast-206"
        let attachmentID = ClipOriginal.attachmentID(for: clipID)
        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let content = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "Diagram excerpt",
            sourcePlatform: "macos",
            sourceTitle: original.filename,
            sourceURL: nil,
            capturedAt: now,
            hasContext: false,
            hasOriginal: true
        )
        try outbox.enqueue(OutboxEntry(
            clientClipId: clipID,
            memoContent: content,
            commentContent: nil,
            createdAt: now,
            original: original
        ))

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if method == "POST", path == "/api/memos" {
                let dto = MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE")
                return (200, [:], try! JSONEncoder().encode(dto))
            }
            if method == "POST", path == "/api/attachments" {
                let meta: [String: String] = [
                    "name": "attachments/\(attachmentID)",
                    "memo": "memos/\(clipID)",
                    "type": "application/octet-stream",
                    "filename": original.storedFilename,
                    "size": String(original.envelope.count)
                ]
                return (200, [:], try! JSONEncoder().encode(meta))
            }
            if method == "GET", path == "/file/attachments/\(attachmentID)" {
                if req.value(forHTTPHeaderField: "Range") == "bytes=0-63" {
                    let prefix = Data(original.envelope.prefix(64))
                    return (206, ["Content-Range": "bytes 0-63/\(original.envelope.count)"], prefix)
                }
                return (200, [:], original.envelope)
            }
            return (404, [:], Data())
        }

        let client = makeMockClient()
        let baseURL = URL(string: "https://\(suiteID).coreperf.mock.local")!
        let result = try await outbox.flush(using: client, baseURL: baseURL, token: "tok")
        #expect(result.flushed.map(\.clientClipId) == [clipID])
        #expect(result.remaining.isEmpty)

        let calls = CorePerfMockURLProtocol.recordedCalls(suiteID: suiteID)
        let preflightMetaGets = calls.filter { $0.method == "GET" && $0.url.path == "/api/attachments/\(attachmentID)" }
        #expect(preflightMetaGets.isEmpty, "Brand-new upload must skip preflight GET /api/attachments/<id>")

        let fileGets = calls.filter { $0.method == "GET" && $0.url.path == "/file/attachments/\(attachmentID)" }
        #expect(fileGets.count == 1)
        #expect(fileGets.first?.rangeHeader == "bytes=0-63")
    }

    @Test("MemosClient.uploadOriginal keeps full read-back verification on 409 conflict and rejects mismatched Range prefix")
    func uploadOriginalKeepsFullReadBackOn409AndRejectsCorruptRangePrefix() async throws {
        let payload = Data("exact original bytes for 409 integrity check".utf8)
        let original = try ClipOriginal(filename: "spec.txt", data: payload)
        let clipID = "rw-orig-409-full"
        let attachmentID = ClipOriginal.attachmentID(for: clipID)
        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let content = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "Spec excerpt",
            sourcePlatform: "macos",
            sourceTitle: original.filename,
            sourceURL: nil,
            capturedAt: now,
            hasContext: false,
            hasOriginal: true
        )

        // 1) 409 conflict must perform full downloadOriginal (GET /api/attachments/<id> + full GET /file/attachments/<id> without Range).
        let suite409 = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suite409) }
        CorePerfMockURLProtocol.register(suiteID: suite409) { req, _ in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if method == "POST", path == "/api/memos" {
                let dto = MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE")
                return (200, [:], try! JSONEncoder().encode(dto))
            }
            if method == "POST", path == "/api/attachments" {
                return (409, [:], Data())
            }
            if method == "GET", path == "/api/attachments/\(attachmentID)" {
                let meta: [String: String] = [
                    "name": "attachments/\(attachmentID)",
                    "memo": "memos/\(clipID)",
                    "type": "application/octet-stream",
                    "filename": original.storedFilename,
                    "size": String(original.envelope.count)
                ]
                return (200, [:], try! JSONEncoder().encode(meta))
            }
            if method == "GET", path == "/file/attachments/\(attachmentID)" {
                return (200, [:], original.envelope)
            }
            return (404, [:], Data())
        }

        let client = makeMockClient()
        let base409 = URL(string: "https://\(suite409).coreperf.mock.local")!
        _ = try await client.createClip(
            clientClipId: clipID,
            content: content,
            contextComment: nil,
            baseURL: base409,
            token: "tok",
            fallbackCreatedAt: now,
            original: original
        )
        let calls409 = CorePerfMockURLProtocol.recordedCalls(suiteID: suite409)
        #expect(calls409.filter { $0.method == "GET" && $0.url.path == "/api/attachments/\(attachmentID)" }.count == 1)
        let fileGets409 = calls409.filter { $0.method == "GET" && $0.url.path == "/file/attachments/\(attachmentID)" }
        #expect(fileGets409.count == 1)
        #expect(fileGets409.first?.rangeHeader == nil)

        // 2) Corrupt 206 prefix on brand-new 200 POST must fail with invalidServerResponse.
        let suiteCorrupt = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteCorrupt) }
        CorePerfMockURLProtocol.register(suiteID: suiteCorrupt) { req, _ in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if method == "POST", path == "/api/memos" {
                let dto = MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE")
                return (200, [:], try! JSONEncoder().encode(dto))
            }
            if method == "POST", path == "/api/attachments" {
                let meta: [String: String] = [
                    "name": "attachments/\(attachmentID)",
                    "memo": "memos/\(clipID)",
                    "type": "application/octet-stream",
                    "filename": original.storedFilename,
                    "size": String(original.envelope.count)
                ]
                return (200, [:], try! JSONEncoder().encode(meta))
            }
            if method == "GET", path == "/file/attachments/\(attachmentID)" {
                return (206, [:], Data("corrupted-header-bytes".utf8))
            }
            return (404, [:], Data())
        }

        let baseCorrupt = URL(string: "https://\(suiteCorrupt).coreperf.mock.local")!
        await #expect(throws: RewindError.invalidServerResponse) {
            _ = try await client.createClip(
                clientClipId: clipID,
                content: content,
                contextComment: nil,
                baseURL: baseCorrupt,
                token: "tok",
                fallbackCreatedAt: now,
                original: original
            )
        }
    }

    // MARK: - Deliverable 1: Full Atomic Read-Only Library Snapshot Cache (library_cache.json)

    @Test("LibraryCache persists all >72h snippets and places at 0600, serves list/search/places/tensions with 0 WAN calls, honors fresh:true, and never resurrects deletes")
    func librarySnapshotCacheServesReadsHonorsFreshAndPreventsDeleteResurrection() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC
        let oldDate = now.addingTimeInterval(-14 * 24 * 3600) // 14 days old (> 72h!)
        let recentDate = now.addingTimeInterval(-2 * 3600)
        let placeRef = try #require(PlaceRef(tag: "project/helios"))

        let serverMemos = OSAllocatedUnfairLock<[MemoWireDTO]>(initialState: [
            MemoWireDTO(
                name: "memos/\(placeRef.memoID)",
                content: MemosWireFormat.formatPlaceMemo(PlaceRecord(ref: placeRef, title: "Helios")),
                createTime: iso(oldDate)
            ),
            MemoWireDTO(
                name: "memos/rw-old-active",
                content: "#rewind/ready #source/claude #project/helios #role/claim\n\n> **Title:** Ancient Claim\n> **Source:** [Claude](https://claude.ai/chat/old1) · \(iso(oldDate))\n\nOlder than 72h active body.",
                createTime: iso(oldDate)
            ),
            MemoWireDTO(
                name: "memos/rw-old-archived",
                content: "#rewind/synthesized #source/web #project/helios\n\n> **Title:** Ancient Archived\n> **Source:** [Web](https://example.com/old2) · \(iso(oldDate))\n\nOlder than 72h archived body.",
                createTime: iso(oldDate)
            ),
            MemoWireDTO(
                name: "memos/rw-recent-1",
                content: "#rewind/ready #source/antigravity #role/question\n\n> **Title:** Open Question\n> **Source:** [AGY](conversation://conv-1) · \(iso(recentDate))\n\nRecent active body.",
                createTime: iso(recentDate)
            )
        ])
        let scanCount = OSAllocatedUnfairLock(initialState: 0)

        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET", path == "/api/memos" {
                scanCount.withLock { $0 += 1 }
                let list = serverMemos.withLock { $0 }
                return (200, [:], try! JSONEncoder().encode(["memos": list]))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/rw-old-active" {
                serverMemos.withLock { $0.removeAll { $0.name == "memos/rw-old-active" } }
                return (200, [:], Data("{}".utf8))
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "secret-cache-token-must-never-appear-on-disk",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())

        // 1) Cold read populates 0600 library_cache.json with ALL memos (>72h active, archived, places)
        //    without touching hot_cache.json and without writing plaintext token!
        let initial = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(initial.resolution == .online)
        #expect(Set(initial.snippets.map(\.id)) == ["rw-old-active", "rw-old-archived", "rw-recent-1"])
        #expect(scanCount.withLock { $0 } == 1)
        #expect(!FileManager.default.fileExists(atPath: paths.hotCacheFileURL.path))

        var st = stat()
        #expect(lstat(paths.libraryCacheFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        let rawCacheText = try String(contentsOf: paths.libraryCacheFileURL, encoding: .utf8)
        #expect(!rawCacheText.contains("secret-cache-token-must-never-appear-on-disk"))

        // 2) Subsequent reads across NEW repository instances (simulating separate CLI invocations!)
        //    for list (>72h), search, place list, and tensions MUST hit library_cache.json with 0 WAN calls!
        let cliRepo2 = SnippetRepository(paths: paths, environment: env, client: makeMockClient())
        let cachedList = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(Set(cachedList.snippets.map(\.id)) == ["rw-old-active", "rw-old-archived", "rw-recent-1"])

        let cachedSearch = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all, searchText: "Ancient"), now: now)
        #expect(Set(cachedSearch.snippets.map(\.id)) == ["rw-old-active", "rw-old-archived"])

        let cachedPlaces = try await cliRepo2.listPlaces(includeArchived: false, fresh: false)
        #expect(cachedPlaces.places.map(\.ref) == [placeRef])

        let cachedTensions = try await cliRepo2.listKnowledgeTensions(place: nil, windowHours: nil, kinds: nil, fresh: false, now: now)
        #expect(cachedTensions.tensions.contains { $0.kind == .unsupportedClaim && $0.primaryClipID == "rw-old-active" })
        #expect(scanCount.withLock { $0 } == 1, "All 4 read operations must be served from library_cache.json with 0 network scans")

        // 3) Live outbox entries are overlaid on cached reads immediately!
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(
            clientClipId: "rw-outbox-live",
            memoContent: "#rewind/pending #source/macos\n\nLive pending overlay",
            commentContent: nil,
            createdAt: now
        ))
        let withOutbox = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(withOutbox.snippets.contains { $0.id == "rw-outbox-live" && $0.dataOrigin == .offlinePending })
        #expect(scanCount.withLock { $0 } == 1)

        // 4) Explicit fresh: true forces remote sync & atomic replacement!
        serverMemos.withLock { list in
            list.append(MemoWireDTO(
                name: "memos/rw-remote-new",
                content: "#rewind/ready #source/web\n\n> **Title:** Fresh Arrival\n\nArrived on server.",
                createTime: iso(now)
            ))
        }
        let refreshed = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all, fresh: true), now: now)
        #expect(refreshed.snippets.contains { $0.id == "rw-remote-new" })
        #expect(scanCount.withLock { $0 } == 2)

        // 5) Deleting a snippet removes it immediately and marks cache stale (zero delete resurrection even if server goes offline!).
        _ = try await cliRepo2.deleteSnippet(id: "rw-old-active")
        CorePerfMockURLProtocol.unregister(suiteID: suiteID)
        let afterDeleteOffline = try await cliRepo2.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        if case .offlineFallback = afterDeleteOffline.resolution {
            #expect(!afterDeleteOffline.snippets.contains { $0.id == "rw-old-active" })
            #expect(afterDeleteOffline.snippets.contains { $0.id == "rw-old-archived" })
        } else {
            Issue.record("Expected offlineFallback after delete invalidated cache while offline, got \(afterDeleteOffline.resolution)")
        }

        // 6) QA isolation: missing token fails closed and never reads library_cache.json!
        let qaNoTokenEnv = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).coreperf.mock.local",
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let qaRepo = SnippetRepository(paths: paths, environment: qaNoTokenEnv, client: makeMockClient())
        await #expect(throws: RewindError.missingCredentials) {
            _ = try await qaRepo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        }
    }

    // MARK: - Deliverable 3 (Core): Credential Generation File

    @Test("KeychainTokenStore credential generation file writes atomically at 0600 and changes on every bump")
    func credentialGenerationFileBumpsAtomically() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"))

        #expect(KeychainTokenStore.readCredentialGeneration(at: paths.credentialGenerationFileURL) == nil)
        try KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        let firstGen = try #require(KeychainTokenStore.readCredentialGeneration(at: paths.credentialGenerationFileURL))
        var st = stat()
        #expect(lstat(paths.credentialGenerationFileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        try KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        let secondGen = try #require(KeychainTokenStore.readCredentialGeneration(at: paths.credentialGenerationFileURL))
        #expect(firstGen != secondGen)
    }

    @Test("createSnippet and updateSnippetMetadata invalidate fresh library_cache.json written mid-flight")
    func postWriteInvalidationMarksMidFlightFreshCacheStale() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"))
        let suiteID = UUID().uuidString.lowercased()
        defer { CorePerfMockURLProtocol.unregister(suiteID: suiteID) }

        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let isoNow = MemosWireFormat.formatISO8601UTC(now)
        let baseURL = URL(string: "https://\(suiteID).coreperf.mock.local")!
        let token = "post-write-token"
        let libraryCache = LibraryCache(fileURL: paths.libraryCacheFileURL)

        let existingMemo = MemoWireDTO(
            name: "memos/rw-existing",
            content: "#rewind/ready #source/macos\n> **Title:** Before Update\n> **Source:** [Local](https://example.com) · \(isoNow)\n\nOriginal body",
            createTime: isoNow
        )
        let staleRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: existingMemo.name,
            rawContent: existingMemo.content,
            createdAt: now,
            dataOrigin: .remote
        ))
        let serverMemos = OSAllocatedUnfairLock<[String: MemoWireDTO]>(initialState: ["rw-existing": existingMemo])
        let listCalls = OSAllocatedUnfairLock(initialState: 0)

        CorePerfMockURLProtocol.register(suiteID: suiteID) { req, body in
            let path = req.url?.path ?? ""
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            if req.httpMethod == "GET", path == "/api/memos" {
                listCalls.withLock { $0 += 1 }
                let all = serverMemos.withLock { Array($0.values) }
                return (200, [:], try! encoder.encode(["memos": all]))
            }
            if req.httpMethod == "POST", path == "/api/memos" {
                // Simulate a concurrent reader populating a fresh pre-create library_cache.json mid-flight.
                try? libraryCache.save(snippets: [staleRecord], places: [], baseURL: baseURL, token: token)
                let memoId = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-created"
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let content = json["content"] as? String ?? ""
                let dto = MemoWireDTO(name: "memos/\(memoId)", content: content, createTime: isoNow)
                serverMemos.withLock { $0[memoId] = dto }
                return (200, [:], try! encoder.encode(dto))
            }
            if req.httpMethod == "GET", path == "/api/memos/rw-existing" {
                let dto = serverMemos.withLock { $0["rw-existing"]! }
                return (200, [:], try! encoder.encode(dto))
            }
            if req.httpMethod == "GET", path == "/api/memos/rw-existing/comments" {
                return (200, [:], Data(#"{"memos":[]}"#.utf8))
            }
            if req.httpMethod == "PATCH", path == "/api/memos/rw-existing" {
                // Simulate a concurrent reader populating a fresh pre-update library_cache.json mid-flight.
                try? libraryCache.save(snippets: [staleRecord], places: [], baseURL: baseURL, token: token)
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let content = json["content"] as? String ?? ""
                let dto = MemoWireDTO(name: "memos/rw-existing", content: content, createTime: isoNow)
                serverMemos.withLock { $0["rw-existing"] = dto }
                return (200, [:], try! encoder.encode(dto))
            }
            return (404, [:], Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: token,
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let repo = SnippetRepository(paths: paths, environment: env, client: makeMockClient())

        // 1) createSnippet: concurrent reader wrote fresh pre-create cache mid-flight -> MUST be stale after create!
        let created = try await repo.createSnippet(
            SnippetCreateInput(text: "Brand new body", title: "Created Clip"),
            now: now
        )
        #expect(libraryCache.load()?.isStale == true, "createSnippet must mark library_cache.json stale after remote write")
        let afterCreate = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(afterCreate.snippets.contains { $0.id == created.id })
        #expect(listCalls.withLock { $0 } == 1)

        // 2) updateSnippetMetadata: concurrent reader wrote fresh pre-update cache mid-flight -> MUST be stale after update!
        _ = try await repo.updateSnippetMetadata(
            id: "rw-existing",
            patch: SnippetMetadataPatch(title: "After Update"),
            now: now
        )
        #expect(libraryCache.load()?.isStale == true, "updateSnippetMetadata must mark library_cache.json stale after remote write")
        let afterUpdate = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all), now: now)
        #expect(afterUpdate.snippets.first(where: { $0.id == "rw-existing" })?.title == "After Update")
        #expect(listCalls.withLock { $0 } == 2)
    }
}
