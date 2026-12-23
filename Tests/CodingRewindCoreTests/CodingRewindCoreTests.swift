// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

private struct MockMemosProtocolBox<T>: @unchecked Sendable {
    let value: T
}

private final class MockMemosURLProtocol: URLProtocol {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let authHeader: String?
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
        request.url?.host?.hasSuffix(".mock.memos.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".mock.memos.local", with: "")
        let bodyData = Self.readBody(from: request)

        Self.lock.lock()
        let handler = Self.handlers[suiteID]
        Self.requestsBySuite[suiteID, default: []].append(
            RecordedRequest(
                method: request.httpMethod ?? "GET",
                url: url,
                authHeader: request.value(forHTTPHeaderField: "Authorization"),
                body: String(decoding: bodyData, as: UTF8.self)
            )
        )
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        let protoBox = MockMemosProtocolBox(value: self)
        Task.detached {
            let (status, respData) = await handler(req, bodyData)
            let proto = protoBox.value
            proto.respond(url: url, status: status, data: respData)
        }
    }

    private func respond(url: URL, status: Int, data: Data) {
        if status < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard let httpResp = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: httpResp, cacheStoragePolicy: .notAllowed)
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

private actor MemosResponseGate {
    private var responses: [CheckedContinuation<(Int, Data), Never>?] = []
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func response() async -> (Int, Data) {
        await withCheckedContinuation { continuation in
            responses.append(continuation)
            let ready = arrivalWaiters.filter { $0.0 <= responses.count }
            arrivalWaiters.removeAll { $0.0 <= responses.count }
            for (_, waiter) in ready { waiter.resume() }
        }
    }

    func waitForRequests(_ count: Int) async {
        if responses.count >= count { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append((count, continuation))
        }
    }

    func release(_ index: Int, status: Int, data: Data = Data()) {
        responses[index]?.resume(returning: (status, data))
        responses[index] = nil
    }
}

private struct StubCapturer: SelectionCapturing {
    let selection: CapturedSelection
    func captureFrontmostSelection() async throws -> CapturedSelection { selection }
}

private actor GatedCapturer: SelectionCapturing {
    private(set) var calls = 0
    private var started: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func captureFrontmostSelection() async throws -> CapturedSelection {
        calls += 1
        if calls == 1 {
            started?.resume()
            started = nil
            await withCheckedContinuation { release = $0 }
        }
        return CapturedSelection(text: "Only one clip", bundleIdentifier: "test.capture", appName: "Fixture")
    }

    func waitUntilStarted() async {
        if calls > 0 { return }
        await withCheckedContinuation { started = $0 }
    }

    func finish() { release?.resume(); release = nil }
}

private actor OriginalMemosFixture {
    let clipID: String
    let attachmentID: String
    let original: ClipOriginal
    let content: String
    var memoCreated = false
    var attachmentWrites = 0
    var refusedFirstRead = false

    init(clipID: String, original: ClipOriginal, content: String) {
        self.clipID = clipID
        attachmentID = ClipOriginal.attachmentID(for: clipID)
        self.original = original
        self.content = content
    }

    func respond(to request: URLRequest, body: Data) -> (Int, Data) {
        let path = request.url?.path
        let method = request.httpMethod
        if method == "POST", path == "/api/memos" {
            guard !memoCreated else { return (409, Data()) }
            memoCreated = true
            return memo()
        }
        if method == "GET", path == "/api/memos/\(clipID)", memoCreated { return memo() }
        if method == "POST", path == "/api/attachments" {
            guard request.url?.query == "attachmentId=\(attachmentID)",
                  let fields = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                  fields["memo"] == "memos/\(clipID)",
                  fields["filename"] == original.storedFilename,
                  fields["content"].flatMap({ Data(base64Encoded: $0) }) == original.envelope else {
                return (400, Data())
            }
            attachmentWrites += 1
            return (200, Data())
        }
        if method == "GET", path == "/api/attachments/\(attachmentID)", attachmentWrites > 0 {
            if !refusedFirstRead {
                refusedFirstRead = true
                return (503, Data())
            }
            let metadata = [
                "name": "attachments/\(attachmentID)", "memo": "memos/\(clipID)",
                "filename": original.storedFilename, "type": "application/octet-stream", "size": String(original.envelope.count)
            ]
            return (200, (try? JSONEncoder().encode(metadata)) ?? Data())
        }
        if method == "GET", path == "/file/attachments/\(attachmentID)", attachmentWrites > 0 {
            return (200, original.envelope)
        }
        return (404, Data())
    }

    private func memo() -> (Int, Data) {
        (200, (try? JSONEncoder().encode(MemoWireDTO(name: "memos/\(clipID)", content: content, visibility: "PRIVATE"))) ?? Data())
    }
}

@Suite("CodingRewindCore Memos Wire, Outbox & Plugin Suite")
struct CodingRewindCoreTests {
    @Test("Environment-managed connection fields never overwrite local settings")
    @MainActor
    func managedConnectionSettingsDoNotWrite() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        try paths.saveMemosURLString("https://saved.example.com")
        let before = try Data(contentsOf: paths.configFileURL)
        let environment = [StoragePaths.memosURLEnvironmentKey: "https://managed.example.com", StoragePaths.memosTokenEnvironmentKey: "fixture", StoragePaths.qaEnvironmentKey: "1"]
        let coordinator = try AppCoordinator(paths: paths, environment: environment, capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        #expect(coordinator.connectionSettings.isURLManaged)
        #expect(coordinator.connectionSettings.isTokenManaged)
        #expect(coordinator.connectionSettings.memosURL == "https://managed.example.com")
        try coordinator.saveCredentials(memosURL: "https://ignored.example.com", token: "")
        #expect(try Data(contentsOf: paths.configFileURL) == before)
    }

    @Test("Editable connection saves and invalid input preserves the prior address")
    @MainActor
    func editableConnectionSettingsPersist() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let environment = [StoragePaths.qaEnvironmentKey: "1"]
        let coordinator = try AppCoordinator(paths: paths, environment: environment, capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        #expect(!coordinator.connectionSettings.isURLManaged)
        #expect(!coordinator.connectionSettings.isTokenManaged)
        try coordinator.saveCredentials(memosURL: "https://saved.example.com", token: "")
        let reopened = try AppCoordinator(paths: paths, environment: environment, capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        #expect(reopened.connectionSettings.memosURL == "https://saved.example.com")
        #expect(throws: (any Error).self) { try reopened.saveCredentials(memosURL: "invalid", token: "") }
        #expect(reopened.connectionSettings.memosURL == "https://saved.example.com")
        #expect(reopened.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false).headerSubtitle.contains("已配置"))
    }

    @Test("A saved token is detected from the environment or the Keychain without reading its value")
    func hasTokenDetectsSavedTokenWithoutReadingIt() throws {
        let service = "com.codingrewind.memos.tests.\(UUID().uuidString.lowercased())"
        let keychainEnv = ["CODING_REWIND_KEYCHAIN_SERVICE": service]
        defer { try? KeychainTokenStore.deleteToken(environment: keychainEnv) }

        #expect(!KeychainTokenStore.hasToken(environment: [KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"]))
        #expect(KeychainTokenStore.hasToken(environment: [StoragePaths.memosTokenEnvironmentKey: "fixture-token"]))
        #expect(!KeychainTokenStore.hasToken(environment: [StoragePaths.memosTokenEnvironmentKey: "  "].merging(keychainEnv) { $1 }))
        try KeychainTokenStore.saveToken("fixture-token", environment: keychainEnv)
        #expect(KeychainTokenStore.hasToken(environment: keychainEnv))
        try KeychainTokenStore.deleteToken(environment: keychainEnv)
        #expect(!KeychainTokenStore.hasToken(environment: keychainEnv))
    }

    @Test("Connection state exposes hasSavedToken without leaking the token")
    @MainActor
    func connectionStateReportsSavedToken() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let none = ConnectionSettingsState(paths: paths, environment: [KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"])
        #expect(!none.hasSavedToken)
        #expect(!none.isTokenManaged)
        let managed = ConnectionSettingsState(paths: paths, environment: [StoragePaths.memosTokenEnvironmentKey: "fixture-token"])
        #expect(managed.hasSavedToken)
        #expect(managed.isTokenManaged)
        #expect(!String(describing: managed).contains("fixture-token"))
    }

    @Test("Typed server addresses normalize to a web base URL or are rejected")
    func normalizedMemosBaseURLHandlesTypedInput() {
        let legacyPath = "/api/v1/" + "memos"
        #expect(StoragePaths.normalizedMemosBaseURL(from: "https://memos.example.com")?.absoluteString == "https://memos.example.com")
        #expect(StoragePaths.normalizedMemosBaseURL(from: "  https://memos.example.com/api/memos/ ")?.absoluteString == "https://memos.example.com")
        #expect(StoragePaths.normalizedMemosBaseURL(from: "https://memos.example.com" + legacyPath)?.absoluteString == "https://memos.example.com")
        #expect(StoragePaths.normalizedMemosBaseURL(from: "http://127.0.0.1:5230/")?.absoluteString == "http://127.0.0.1:5230")
        for invalid in ["", "   ", "memos.example.com", "ftp://memos.example.com", "https://", "not a url"] {
            #expect(StoragePaths.normalizedMemosBaseURL(from: invalid) == nil, "\(invalid)")
        }
    }

    @Test("verifyConnection accepts a Memos list response and sends one authenticated probe")
    func verifyConnectionAcceptsMemosJSON() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (200, Data(#"{"memos":[],"nextPageToken":""}"#.utf8)) }
        let baseURL = URL(string: "https://\(suiteID).mock.memos.local")!
        try await MemosClient(session: makeMockSession()).verifyConnection(baseURL: baseURL, token: "fixture-token")
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.count == 1)
        #expect(requests[0].method == "GET")
        #expect(requests[0].authHeader == "Bearer fixture-token")
        #expect(requests[0].url.path == "/api/memos")
        #expect(URLComponents(url: requests[0].url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "pageSize", value: "1")])
    }

    @Test("verifyConnection reports auth, HTML, invalid JSON and network failures")
    func verifyConnectionRejectsBadResponses() async throws {
        let baseHost = UUID().uuidString.lowercased()
        let baseURL = URL(string: "https://\(baseHost).mock.memos.local")!
        defer { MockMemosURLProtocol.unregister(suiteID: baseHost) }
        let client = MemosClient(session: makeMockSession())

        MockMemosURLProtocol.register(suiteID: baseHost) { _, _ in (401, Data(#"{"message":"unauthenticated"}"#.utf8)) }
        await #expect(throws: RewindError.httpError(statusCode: 401, body: #"{"message":"unauthenticated"}"#)) {
            try await client.verifyConnection(baseURL: baseURL, token: "fixture-token")
        }

        MockMemosURLProtocol.register(suiteID: baseHost) { _, _ in (200, Data("<!doctype html><html><body>Login</body></html>".utf8)) }
        await #expect(throws: RewindError.invalidServerResponse) {
            try await client.verifyConnection(baseURL: baseURL, token: "fixture-token")
        }

        MockMemosURLProtocol.register(suiteID: baseHost) { _, _ in (200, Data("[1, 2, 3]".utf8)) }
        await #expect(throws: RewindError.invalidServerResponse) {
            try await client.verifyConnection(baseURL: baseURL, token: "fixture-token")
        }

        MockMemosURLProtocol.register(suiteID: baseHost) { _, _ in (-1, Data()) }
        do {
            try await client.verifyConnection(baseURL: baseURL, token: "fixture-token")
            Issue.record("Expected a network failure")
        } catch RewindError.networkFailure {
        } catch {
            Issue.record("Expected networkFailure, got \(error)")
        }
    }

    @Test("Saving without a server URL stays local and makes no network call")
    @MainActor
    func saveWithoutURLSkipsVerification() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (200, Data("{}".utf8)) }
        let environment = [StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"]
        let coordinator = try AppCoordinator(paths: paths, environment: environment, memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        let outcome = try await coordinator.saveAndVerifyConnection(memosURL: "", token: "")
        #expect(outcome == .localOnly)
        #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).isEmpty)
    }

    @Test("Saving a URL without any access token skips verification")
    @MainActor
    func saveWithoutTokenSkipsVerification() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (200, Data("{}".utf8)) }
        let environment = [StoragePaths.qaEnvironmentKey: "1", KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"]
        let coordinator = try AppCoordinator(paths: paths, environment: environment, memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        let outcome = try await coordinator.saveAndVerifyConnection(memosURL: "https://\(suiteID).mock.memos.local", token: "  ")
        #expect(outcome == .missingToken)
        #expect(coordinator.connectionSettings.memosURL == "https://\(suiteID).mock.memos.local")
        #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).isEmpty)
    }

    @Test("Saving rejects an invalid URL before any network call")
    @MainActor
    func saveWithInvalidURLThrowsWithoutNetwork() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let environment = [StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"]
        let coordinator = try AppCoordinator(paths: paths, environment: environment, capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        await #expect(throws: RewindError.invalidMemosURL("not-a-valid-url")) {
            _ = try await coordinator.saveAndVerifyConnection(memosURL: "not-a-valid-url", token: "")
        }
    }

    @Test("A verified save stores the token, refreshes clips, and a blank save keeps the saved token")
    @MainActor
    func verifiedSavePreservesTokenOnBlankSave() async throws {
        let dir = try makeIsolatedDir()
        let service = "com.codingrewind.memos.tests.\(UUID().uuidString.lowercased())"
        let environment = ["CODING_REWIND_KEYCHAIN_SERVICE": service]
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? KeychainTokenStore.deleteToken(environment: environment)
        }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (200, Data(#"{"memos":[],"nextPageToken":""}"#.utf8)) }
        let coordinator = try AppCoordinator(paths: paths, environment: environment, memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        #expect(!coordinator.connectionSettings.hasSavedToken)

        let url = "https://\(suiteID).mock.memos.local"
        let first = try await coordinator.saveAndVerifyConnection(memosURL: url, token: " entered-token ")
        #expect(first == .verified)
        #expect(coordinator.connectionSettings.hasSavedToken)
        var requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.count == 2)
        #expect(requests.map(\.authHeader) == ["Bearer entered-token", "Bearer entered-token"])
        let queries = requests.map { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageSize" }?.value }
        #expect(queries == ["1", "100"])

        let second = try await coordinator.saveAndVerifyConnection(memosURL: url, token: "")
        #expect(second == .verified)
        requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.count == 4)
        #expect(requests.allSatisfy { $0.authHeader == "Bearer entered-token" })
        #expect(KeychainTokenStore.resolveToken(environment: environment) == "entered-token")
    }

    @Test("A failed probe keeps the saved settings and skips the clip refresh")
    @MainActor
    func failedProbeKeepsSettingsAndSkipsRefresh() async throws {
        let responses: [(Int, Data, (RewindError) -> Bool)] = [
            (401, Data("unauthorized".utf8), { $0 == .httpError(statusCode: 401, body: "unauthorized") }),
            (200, Data("<html>login</html>".utf8), { $0 == .invalidServerResponse }),
            (-1, Data(), { if case .networkFailure = $0 { return true } else { return false } })
        ]
        for (status, body, matches) in responses {
            let dir = try makeIsolatedDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
            let suiteID = UUID().uuidString.lowercased()
            defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
            MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (status, body) }
            let environment = [StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"]
            let coordinator = try AppCoordinator(paths: paths, environment: environment, memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
            let url = "https://\(suiteID).mock.memos.local"
            let outcome = try await coordinator.saveAndVerifyConnection(memosURL: url, token: "")
            guard case .failed(let error) = outcome else {
                Issue.record("Expected a failed outcome for status \(status), got \(outcome)")
                continue
            }
            #expect(matches(error))
            #expect(coordinator.connectionSettings.memosURL == url)
            #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).count == 1)
        }
    }

    private func makeIsolatedDir() throws -> URL {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-data", isDirectory: true)
            .appendingPathComponent("coding-rewind-core-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Quick capture preserves pasted bytes and reopens a standalone web link after restart")
    @MainActor
    func quickCaptureOffline() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let environment = [StoragePaths.qaEnvironmentKey: "1"]
        let capturer = StubCapturer(selection: CapturedSelection(text: "Unexpected selection", bundleIdentifier: "fixture", appName: "Fixture"))
        let coordinator = try AppCoordinator(paths: paths, environment: environment, capturer: capturer)
        let code = "    let value = \"原文\"  \n\n        print(value)\n"
        let link = "https://example.org/documentation#retry"
        #expect(await coordinator.captureQuickClip("  \n") == .failed(.emptySelection))
        guard case .queuedOffline(let codeID) = await coordinator.captureQuickClip(code),
              case .queuedOffline(let linkID) = await coordinator.captureQuickClip(link) else {
            Issue.record("Expected text and URL in the offline queue")
            return
        }
        let reopened = try AppCoordinator(paths: paths, environment: environment, capturer: capturer)
        let persisted = reopened.outbox.loadEntries()
        #expect(persisted.count == 2)
        let codeEntry = try #require(persisted.first { $0.clientClipId == codeID })
        #expect(codeEntry.memoContent.hasPrefix("#rewind/pending #source/macos\n"))
        #expect(codeEntry.memoContent.hasSuffix("\n\n" + code))
        #expect(codeEntry.commentContent == nil)
        let linkEntry = try #require(persisted.first { $0.clientClipId == linkID })
        let card = try #require(MemosWireFormat.parseMemo(
            id: linkID, rawContent: linkEntry.memoContent, createdAt: linkEntry.createdAt, now: Date(), isOfflinePending: true
        ))
        #expect(card.sourceTitle == "example.org")
        #expect(card.sourceURL == link)
        #expect(linkEntry.memoContent.hasSuffix("\n\n" + link))
        #expect(linkEntry.commentContent == nil)
    }

    @Test("Original retry reads exact bytes without uploading again")
    func originalSurvivesInterruptedDelivery() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queueURL = dir.appendingPathComponent("outbox.jsonl")
        let outbox = OfflineOutbox(fileURL: queueURL)
        let original = try ClipOriginal(filename: ".example.png", data: Data([0xff, 0xd8, 0, 0xff, 0xd9]))
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let clipID = "rw-original-test"
        let content = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "## Extracted text\n\nretry worker", sourcePlatform: "macos",
            sourceTitle: original.filename, sourceURL: nil, capturedAt: now, hasContext: false, hasOriginal: true
        )
        try outbox.enqueue(OutboxEntry(clientClipId: clipID, memoContent: content, commentContent: nil, createdAt: now, original: original))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let fixture = OriginalMemosFixture(clipID: clipID, original: original, content: content)
        MockMemosURLProtocol.register(suiteID: suiteID) { request, body in
            await fixture.respond(to: request, body: body)
        }
        let client = MemosClient(session: makeMockSession())
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))

        let first = try await outbox.flush(using: client, baseURL: baseURL, token: "fixture-token")
        #expect(first.flushed.isEmpty)
        #expect(first.remaining.first?.originalUploadAttempted == true)
        #expect(first.remaining.first?.original == original)
        let restarted = OfflineOutbox(fileURL: queueURL)
        let second = try await restarted.flush(using: client, baseURL: baseURL, token: "fixture-token")
        #expect(second.flushed.map(\.clientClipId) == [clipID])
        #expect(second.remaining.isEmpty)
        #expect(await fixture.attachmentWrites == 1)
        #expect(try await client.downloadOriginal(clipID: clipID, baseURL: baseURL, token: "fixture-token") == original)

        let updated = MemosWireFormat.updatingSnippetMetadata(rawContent: content, title: "New", archived: true)
        let record = try #require(MemosWireFormat.parseSnippetRecord(id: clipID, rawContent: updated, createdAt: now, dataOrigin: .remote))
        #expect(record.hasOriginal)
        #expect(record.verbatimText == "## Extracted text\n\nretry worker")
    }

    @Test("Delete and replay cannot overlap for a pending original")
    func originalLeaseBlocksConcurrentDeletion() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let queue = OfflineOutbox(fileURL: paths.outboxFileURL)
        let clipID = "rw-original-race"
        let original = try ClipOriginal(filename: "evidence.log", data: Data([0, 1, 2]))
        try queue.enqueue(OutboxEntry(clientClipId: clipID, memoContent: "queued original", commentContent: nil, original: original))
        let repository = SnippetRepository(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"])
        do {
            let lease = try queue.beginOriginalOperation(clipID: clipID)
            defer { lease.release() }
            await #expect(throws: RewindError.originalBusy) {
                try await repository.deleteSnippet(id: clipID)
            }
            #expect(queue.loadEntries().first?.original == original)
        }
        let snapshot = try #require(queue.loadEntries().first)
        #expect(try await repository.deleteSnippet(id: clipID).deleted)
        let metadataEdit = OutboxEntry(
            clientClipId: clipID, memoContent: "updated title", commentContent: nil,
            createdAt: snapshot.createdAt, original: original
        )
        #expect(throws: RewindError.snippetNotFound(clipID)) {
            try queue.replaceEntry(snapshot, with: metadataEdit)
        }
        #expect(queue.loadEntries().isEmpty)
    }

    @Test("OriginalOperationLease release deterministically unlocks and is idempotent across fd reuse")
    func originalLeaseReleaseIsDeterministicAndIdempotent() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let queue = OfflineOutbox(fileURL: paths.outboxFileURL)
        let clipID = "rw-original-lease-idempotent"

        let first = try queue.beginOriginalOperation(clipID: clipID)
        try withExtendedLifetime(first) {
            #expect(throws: RewindError.originalBusy) {
                _ = try queue.beginOriginalOperation(clipID: clipID)
            }

            first.release()

            let second = try queue.beginOriginalOperation(clipID: clipID)
            defer { second.release() }

            first.release()

            #expect(throws: RewindError.originalBusy) {
                _ = try queue.beginOriginalOperation(clipID: clipID)
            }

            second.release()

            let third = try queue.beginOriginalOperation(clipID: clipID)
            third.release()
        }
    }

    @Test("Overlapping capture requests create one offline clip")
    @MainActor
    func captureReentrancy() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let capturer = GatedCapturer()
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: capturer)
        let first = Task { await coordinator.captureSelection() }
        await capturer.waitUntilStarted()
        let busyOutcome = await coordinator.captureSelection()
        #expect(busyOutcome == .ignoredBusy)
        #expect(await coordinator.captureQuickClip("Concurrent manual draft") == .ignoredBusy)
        await capturer.finish()
        let firstOutcome = await first.value
        if case .queuedOffline = firstOutcome {} else { Issue.record("Expected .queuedOffline, got \(firstOutcome)") }
        #expect(await capturer.calls == 1)
        #expect(coordinator.outbox.loadEntries().count == 1)
        #expect(!coordinator.isCapturingSelection)
    }

    @Test("A refresh preserves a clip captured while its remote list is in flight", arguments: [false, true], [false, true])
    @MainActor
    func refreshPreservesConcurrentCapture(captureSucceeds: Bool, refreshFails: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        let createdAt = MemosWireFormat.formatISO8601UTC(Date())
        MockMemosURLProtocol.register(suiteID: suiteID) { request, body in
            if request.httpMethod == "GET" { return await gate.response() }
            guard captureSucceeds,
                  let content = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["content"] as? String,
                  let url = request.url,
                  let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "memoId" })?.value else {
                return (-1, Data())
            }
            let memo = ["name": "memos/\(id)", "content": content, "createTime": createdAt]
            return (201, (try? JSONSerialization.data(withJSONObject: memo)) ?? Data())
        }
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "fixture-token",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "Captured after refresh began", bundleIdentifier: "fixture", appName: "Fixture"))
        )

        let refresh = Task { await coordinator.refresh() }
        await gate.waitForRequests(1)
        await coordinator.captureSelection()
        let capturedCard = try #require(coordinator.cards.first)
        #expect(capturedCard.isOfflinePending == !captureSucceeds)
        #expect(coordinator.hotCache.loadCards().contains { $0.id == capturedCard.id })

        let captureBanner = coordinator.bannerMessage
        await gate.release(0, status: refreshFails ? 500 : 200, data: Data("{\"memos\":[]}".utf8))
        await refresh.value
        #expect(coordinator.bannerMessage == captureBanner)

        #expect(coordinator.outbox.loadEntries().contains { $0.clientClipId == capturedCard.id } == !captureSucceeds)
        #expect(coordinator.cards.contains { $0.id == capturedCard.id })
        #expect(coordinator.hotCache.loadCards().contains { $0.id == capturedCard.id })
    }

    @Test
    func hotClipsIncludeLaterPages() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let time = MemosWireFormat.formatISO8601UTC(Date())
        let firstPage = try JSONSerialization.data(withJSONObject: [
            "memos": (0..<100).map { ["name": "memos/plain-\($0)", "content": "ordinary memo", "createTime": time] },
            "nextPageToken": "page-two"
        ])
        let secondPage = try JSONSerialization.data(withJSONObject: [
            "memos": [["name": "memos/rewind-on-second-page", "content": "#rewind/ready #source/macos\n\nRecent highlight", "createTime": time]]
        ])
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            let token = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == "pageToken" }?.value
            return (200, token == "page-two" ? secondPage : firstPage)
        }
        let cards = try await MemosClient(session: makeMockSession()).listHotClips(baseURL: URL(string: "https://\(suiteID).mock.memos.local")!, token: "fixture-token")
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(cards.map(\.id) == ["rewind-on-second-page"])
        #expect(cards.first?.verbatimText == "Recent highlight")
        #expect(requests.count == 2)
    }

    @Test("An unconfigured refresh retains the current cards when the cache has changed")
    @MainActor
    func unconfiguredRefreshPreservesCurrentCards() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let card = try #require(MemosWireFormat.parseMemo(id: "current", rawContent: "#rewind/ready #source/macos\n\nCurrent card", createdAt: Date()))
        let cache = HotCache(fileURL: paths.hotCacheFileURL)
        try cache.saveCards([card])
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        try cache.saveCards([])
        await coordinator.refresh()
        #expect(coordinator.cards.map(\.id) == [card.id])
    }

    @Test("Only the latest started refresh publishes cards, cache and errors", arguments: [false, true], [false, true])
    @MainActor
    func latestRefreshOwnsPublication(olderFails: Bool, latestFails: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in await gate.response() }
        let now = Date()
        let initial = try #require(MemosWireFormat.parseMemo(id: "initial", rawContent: "#rewind/ready #source/macos\n\nInitial card", createdAt: now))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([initial])
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        try coordinator.hotCache.saveCards([])
        func response(_ id: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["memos": [["name": "memos/\(id)", "content": "#rewind/ready #source/macos\n\n\(id)", "createTime": MemosWireFormat.formatISO8601UTC(now)]]])
        }
        let older = Task { await coordinator.refresh() }
        await gate.waitForRequests(1)
        let latest = Task { await coordinator.refresh() }
        await gate.waitForRequests(2)
        await gate.release(1, status: latestFails ? 500 : 200, data: try response("latest"))
        await latest.value
        let latestCards = coordinator.cards
        let latestCache = coordinator.hotCache.loadCards()
        let latestBanner = coordinator.bannerMessage
        #expect(latestCards.map(\.id) == [latestFails ? "initial" : "latest"])
        #expect(coordinator.isErrorBanner == latestFails)
        await gate.release(0, status: olderFails ? 500 : 200, data: try response("older"))
        await older.value
        #expect(coordinator.cards == latestCards)
        #expect(coordinator.hotCache.loadCards() == latestCache)
        #expect(coordinator.bannerMessage == latestBanner)
        #expect(coordinator.isErrorBanner == latestFails)
    }

    @Test("A refresh started during capture cannot remove its provisional card")
    @MainActor
    func refreshStartedDuringCapturePreservesCard() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            if request.httpMethod == "POST" { return await gate.response() }
            return (200, Data("{\"memos\":[]}".utf8))
        }
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "Capture in progress", bundleIdentifier: "fixture", appName: "Fixture")))
        let capture = Task { await coordinator.captureSelection() }
        await gate.waitForRequests(1)
        let captured = try #require(coordinator.cards.first)
        await coordinator.refresh()
        #expect(coordinator.cards == [captured])
        await gate.release(0, status: 500)
        _ = await capture.value
        #expect(coordinator.cards == [captured])
        #expect(coordinator.hotCache.loadCards().map(\.id) == [captured.id])
        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [captured.id])
    }

    @Test("Refresh commits the current outbox into both cards and cache")
    @MainActor
    func refreshReadsCurrentOutboxAtCommit() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let gate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in await gate.response() }
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        let refresh = Task { await coordinator.refresh() }
        await gate.waitForRequests(1)
        try coordinator.outbox.enqueue(OutboxEntry(clientClipId: "new-outbox", memoContent: "#rewind/pending #source/macos\n\nQueued during refresh", commentContent: nil))
        await gate.release(0, status: 200, data: Data("{\"memos\":[]}".utf8))
        await refresh.value
        #expect(coordinator.cards.map(\.id) == ["new-outbox"])
        #expect(coordinator.hotCache.loadCards() == coordinator.cards)
    }

    @Test("Failure on a later memo page rejects the whole remote list")
    func hotClipsRejectIncompletePagination() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let firstPage = try JSONSerialization.data(withJSONObject: ["memos": [["name": "memos/first", "content": "#rewind/ready #source/macos\n\nFirst page", "createTime": MemosWireFormat.formatISO8601UTC(Date())]], "nextPageToken": "page + /?two"])
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            let token = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == "pageToken" }?.value
            return token == nil ? (200, firstPage) : (503, Data())
        }
        await #expect(throws: RewindError.self) {
            try await MemosClient(session: makeMockSession()).listHotClips(baseURL: URL(string: "https://\(suiteID).mock.memos.local")!, token: "fixture-token")
        }
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.count == 2)
        #expect(URLComponents(url: requests.last!.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageToken" }?.value == "page + /?two")
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockMemosURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    @Test("Synthesizing changes only exact first-line state tokens and preserves the remaining bytes", arguments: ["pending", "ready"])
    func synthesizedTagPreservesVerbatimBytes(state: String) {
        let header = "#rewind/\(state) #rewind/has-ctx #source/macos #rewind/pending-extra #rewind/ready-made #rewind/has-ctx-more"
        let suffix = "\r\n\r\n> **Source:** [Notes](macos://macos)\r\n\r\n#rewind/pending #rewind/ready #rewind/has-ctx #rewind/synthesized\n  原样 e\u{301} 😀\t\r\n"
        let expected = "#rewind/synthesized #source/macos #rewind/pending-extra #rewind/ready-made #rewind/has-ctx-more" + suffix
        let actual = MemosWireFormat.replacingWithSynthesizedTag(header + suffix)
        #expect(Data(actual.utf8) == Data(expected.utf8))
        #expect(MemosWireFormat.replacingWithSynthesizedTag(actual) == actual)

        let unrelated = "#rewind/ready-made #source/macos\n\n#rewind/pending"
        #expect(MemosWireFormat.replacingWithSynthesizedTag(unrelated) == unrelated)
    }

    @Test("Memo state comes only from exact first-line tokens")
    func memoStateIgnoresBodyTags() {
        let now = Date(timeIntervalSince1970: 1_794_452_400)
        let cases: [(String, CardStatus?)] = [
            ("#rewind/pending\t#source/macos\n\n#rewind/ready", .pending),
            ("#rewind/ready #source/macos\n\n#rewind/synthesized", .ready),
            ("#rewind/pending #rewind/synthesized-extra\n\nbody", .pending),
            ("#rewind/pending-extra #source/macos\n\nbody", nil),
            ("#rewind/ready-made #source/macos\n\nbody", nil),
            ("#rewind/has-ctx #source/macos\n\nbody", nil),
            ("ordinary first line\n\n#rewind/ready", nil),
            ("\n#rewind/ready #source/macos\n\nbody", nil),
            ("#rewind/synthesized #source/macos\n\n#rewind/pending", nil)
        ]
        for (raw, expectedStatus) in cases {
            let card = MemosWireFormat.parseMemo(id: "memo-state", rawContent: raw, createdAt: now, now: now)
            #expect(card?.status == expectedStatus, "Input: \(raw)")
            if let card {
                #expect(card.rawContent == raw)
                #expect(card.verbatimText == raw.components(separatedBy: "\n\n").last)
            }
        }
    }

    @Test("HotCache repairs cached state from the first line and ignores body state tags")
    func hotCacheUsesHeaderState() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = HotCache(fileURL: dir.appendingPathComponent("hot_cache.json"))
        let now = Date(timeIntervalSince1970: 1_794_452_400)
        func card(_ id: String, _ raw: String, createdAt: Date? = nil) -> RewindCard {
            RewindCard(
                id: id, rawContent: raw, status: .ready, sourcePlatform: "macos",
                sourceTitle: "macos", verbatimText: "body", createdAt: createdAt ?? now,
                isOfflinePending: true
            )
        }
        let cards = [
            card("pending", "#rewind/pending #source/macos\n\n#rewind/ready"),
            card("ready", "#rewind/ready #source/macos\n\n#rewind/synthesized"),
            card("synthesized", "#rewind/synthesized #source/macos\n\n#rewind/pending"),
            card("prefix", "#rewind/pending-extra #source/macos\n\nbody"),
            card("body-only", "body\n\n#rewind/pending"),
            card("old", "#rewind/ready #source/macos\n\nbody", createdAt: now.addingTimeInterval(-RewindCard.hotWindowSeconds - 1))
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(cards).write(to: cache.fileURL)
        let loaded = cache.loadCards(now: now)
        #expect(Set(loaded.map(\.id)) == Set(["pending", "ready"]))
        #expect(loaded.first { $0.id == "pending" }?.status == .pending)
        #expect(loaded.first { $0.id == "ready" }?.verbatimText == "#rewind/synthesized")
        #expect(loaded.allSatisfy { $0.isOfflinePending })

        try cache.saveCards(cards, now: now)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode([RewindCard].self, from: Data(contentsOf: cache.fileURL))
        #expect(Set(saved.map(\.id)) == Set(["pending", "ready"]))
        #expect(saved.first { $0.id == "pending" }?.status == .pending)
    }

    @Test("Outbox flush retains new and replaced entries queued while the request is suspended", arguments: [false, true], [nil, "replacement", "\u{e9}"])
    func outboxPreservesEnqueuesDuringFlush(independentWriter: Bool, replacementBody: String?) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let writer = independentWriter ? OfflineOutbox(fileURL: outbox.fileURL) : outbox
        let now = Date(timeIntervalSince1970: 1_794_452_400)
        let replaceSnapshot = replacementBody != nil
        let old = OutboxEntry(clientClipId: "queued-old", memoContent: "#rewind/pending\n\ne\u{301}", commentContent: nil, createdAt: now)
        let replacement = OutboxEntry(clientClipId: old.clientClipId, memoContent: "#rewind/pending\n\n\(replacementBody ?? "")", commentContent: nil, createdAt: now)
        let added = OutboxEntry(clientClipId: "queued-new", memoContent: "#rewind/pending\n\nnew", commentContent: nil, createdAt: now)
        try outbox.enqueue(old)

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let gate = MemosResponseGate()
        let stored = try JSONEncoder().encode(MemoWireDTO(name: "memos/\(old.clientClipId)", content: old.memoContent, visibility: "PRIVATE"))
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            req.httpMethod == "POST" ? await gate.response() : (200, stored)
        }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let flush = Task { try await outbox.flush(using: MemosClient(session: session), baseURL: baseURL, token: "test-token") }
        await gate.waitForRequests(1)
        if replaceSnapshot { try writer.enqueue(replacement) }
        try writer.enqueue(added)
        await gate.release(0, status: 409)
        let result = try await flush.value

        let expected = replaceSnapshot ? [replacement, added] : [added]
        #expect(result.flushed.map(\.card.id) == [old.clientClipId])
        #expect(result.remaining == expected)
        #expect(OfflineOutbox(fileURL: outbox.fileURL).loadEntries() == expected)
    }

    @Test("A failed overlapping flush cannot resurrect entries removed by a successful flush")
    func overlappingOutboxFlushDoesNotResurrectEntries() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let second = OfflineOutbox(fileURL: first.fileURL)
        try first.enqueue(OutboxEntry(clientClipId: "overlapping", memoContent: "#rewind/pending\n\nbody", commentContent: nil))
        let firstSuite = UUID().uuidString.lowercased()
        let secondSuite = UUID().uuidString.lowercased()
        defer {
            MockMemosURLProtocol.unregister(suiteID: firstSuite)
            MockMemosURLProtocol.unregister(suiteID: secondSuite)
        }
        let firstURL = try #require(URL(string: "https://\(firstSuite).mock.memos.local"))
        let secondURL = try #require(URL(string: "https://\(secondSuite).mock.memos.local"))
        let firstGate = MemosResponseGate()
        let secondGate = MemosResponseGate()
        let stored = try JSONEncoder().encode(MemoWireDTO(name: "memos/overlapping", content: "#rewind/pending\n\nbody", visibility: "PRIVATE"))
        MockMemosURLProtocol.register(suiteID: firstSuite) { req, _ in
            req.httpMethod == "POST" ? await firstGate.response() : (404, Data())
        }
        MockMemosURLProtocol.register(suiteID: secondSuite) { req, _ in
            req.httpMethod == "POST" ? await secondGate.response() : (200, stored)
        }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)
        let failedFlush = Task { try await first.flush(using: client, baseURL: firstURL, token: "test-token") }
        await firstGate.waitForRequests(1)
        let successfulFlush = Task { try await second.flush(using: client, baseURL: secondURL, token: "test-token") }
        await secondGate.waitForRequests(1)
        await secondGate.release(0, status: 409)
        let success = try await successfulFlush.value
        #expect(success.flushed.map(\.card.id) == ["overlapping"])
        #expect(first.loadEntries().isEmpty)
        await firstGate.release(0, status: 503)
        let failure = try await failedFlush.value
        #expect(failure.remaining.isEmpty)
        #expect(first.loadEntries().isEmpty)
    }

    @Test("Credentials & QA isolation never write memos_token to disk and isolate Keychain service under CODING_REWIND_QA=1")
    func credentialsAndQAIsolation() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dataDir = dir.appendingPathComponent("IsolatedData")
        let paths = try StoragePaths.resolve(environment: [
            StoragePaths.dataDirEnvironmentKey: dataDir.path
        ])
        #expect(paths.dataDirectoryURL.path == dataDir.standardizedFileURL.path)

        try paths.saveMemosURLString("https://memos.example.com/api/memos/")
        #expect(paths.readConfiguredMemosURLString(environment: [:]) == "https://memos.example.com")
        try paths.saveMemosURLString("https://memos.example.com/api/v1/memos")
        #expect(paths.readConfiguredMemosURLString(environment: [:]) == "https://memos.example.com")

        let rawConfigText = try String(contentsOf: paths.configFileURL, encoding: .utf8)
        let rawConfigJSON = try #require(JSONSerialization.jsonObject(with: Data(rawConfigText.utf8)) as? [String: Any])
        #expect(Set(rawConfigJSON.keys) == Set(["memos_url"]))
        #expect(!rawConfigText.contains("token"))

        #expect(KeychainTokenStore.serviceName(environment: [:]) == "com.codingrewind.memos")
        #expect(KeychainTokenStore.serviceName(environment: ["CODING_REWIND_QA": "1"]) == "com.codingrewind.memos.qa")
        #expect(
            KeychainTokenStore.serviceName(environment: [
                "CODING_REWIND_QA": "1",
                "CODING_REWIND_KEYCHAIN_SERVICE": "com.codingrewind.memos"
            ]) == "com.codingrewind.memos.qa"
        )
    }

    @Test("An Antigravity selection without verified ownership never borrows another conversation")
    @MainActor
    func unverifiedAntigravitySelectionDoesNotBorrowContext() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let selection = CapturedSelection(
            text: "Reply from conversation A",
            bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity",
            documentURL: "http://127.0.0.1:49807/c/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: StubCapturer(selection: selection))
        try AtomicFile.writeUTF8(
            """
            {"conversationId":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","lastUserInput":"Question from conversation B","observedAt":"\(Date().ISO8601Format())","recentTurns":[]}
            """,
            to: dir.appendingPathComponent("active_turn.json")
        )

        await coordinator.captureSelection()

        let entry = try #require(coordinator.outbox.loadEntries().first)
        #expect(entry.commentContent == nil)
        let card = try #require(coordinator.cards.first)
        #expect(card.sourceURL == nil)
        #expect(card.verbatimText == selection.text)
    }

    @Test("The context comment preserves all messages in four user-led rounds")
    func contextCommentPreservesFourRounds() {
        let messages = (1...4).flatMap { round in
            [
                ConversationTurn(role: "User", text: "Question \(round)"),
                ConversationTurn(role: "Assistant", text: "Answer \(round)"),
                ConversationTurn(role: "Assistant", text: "Follow-up \(round)")
            ]
        }
        let comment = CaptureContext(sessionTitle: "Antigravity", prompt: "Question 4", recentTurns: messages)
            .formattedCommentMarkdown()
        let expected = messages.map { "\($0.role): \($0.text)" }.joined(separator: "\n")
        #expect(comment.hasSuffix(expected))
    }

    @Test("Verified Antigravity capture anchors to the selected message and keeps four user-led rounds")
    @MainActor
    func verifiedAntigravityCaptureUsesSelectedConversation() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let url = try #require(URL(string: "http://127.0.0.1:49807/c/\(id)?project=fixture"))
        let conversation = try #require(AntigravityConversationID(webAreaURL: url))
        let otherID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        let selectionText = "selected code:\r\n  return value"
        let longAnswer = String(repeating: "x", count: 810) + "\nselected code:\n  return value"
        let messages: [(String, String)] = [
            ("USER_INPUT", "Question 1"),
            ("PLANNER_RESPONSE", "Answer 1"),
            ("USER_INPUT", "Question 2"),
            ("PLANNER_RESPONSE", "Answer 2"),
            ("USER_INPUT", "Question 3"),
            ("PLANNER_RESPONSE", "Answer 3a"),
            ("MODEL_OUTPUT", "Answer 3b"),
            ("USER_INPUT", "Question 4"),
            ("PLANNER_RESPONSE", "Answer 4"),
            ("USER_INPUT", "Question 5"),
            ("PLANNER_RESPONSE", "Answer 5a"),
            ("PLANNER_RESPONSE", longAnswer),
            ("PLANNER_RESPONSE", "Later answer block"),
            ("USER_INPUT", "Later question")
        ]
        let toolOnly: [String: Any] = ["type": "PLANNER_RESPONSE", "tool_calls": [["name": "tool"]]]
        let systemInput: [String: Any] = ["type": "USER_INPUT", "source": "SYSTEM", "content": "System text"]
        let records = messages.map { type, text in
            ["type": type, "source": type == "USER_INPUT" ? "USER_EXPLICIT" : "MODEL", "content": text]
        } + [toolOnly, systemInput]
        try writeTranscript(records, conversationID: id, home: dir)
        try writeTranscript([
            ["type": "USER_INPUT", "content": "Question from conversation B"],
            ["type": "PLANNER_RESPONSE", "content": selectionText]
        ], conversationID: otherID, home: dir)

        let selection = CapturedSelection(
            text: selectionText, bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity", windowTitle: "Conversation A", antigravityConversationID: conversation
        )
        let coordinator = try AppCoordinator(
            paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: selection), antigravityContext: AntigravityCaptureContext(homeDirectory: dir)
        )
        await coordinator.captureSelection()

        let entry = try #require(coordinator.outbox.loadEntries().first)
        let comment = try #require(entry.commentContent)
        #expect(entry.memoContent.hasSuffix(selectionText))
        #expect(entry.memoContent.contains("#rewind/has-ctx"))
        #expect(coordinator.cards.first?.sourceURL == "conversation://\(id)")
        #expect(comment == """
        <!-- rewind-context-v1 -->
        Session Title: Conversation A
        Session ID: \(id)
        Turn Index: 4
        Message Role: assistant
        Prompt: Question 5

        ### Session Opening
        Question 1

        ### Recent Turns
        User: Question 2
        Assistant: Answer 2
        User: Question 3
        Assistant: Answer 3a
        Assistant: Answer 3b
        User: Question 4
        Assistant: Answer 4
        User: Question 5
        Assistant: Answer 5a
        Assistant: \(String(repeating: "x", count: 800))…
        """)
    }

    @Test("User selection has no prompt and repeated or unmatched text has no context")
    func nativeCaptureAnchorBoundaries() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let url = try #require(URL(string: "http://127.0.0.1:49807/c/\(id)"))
        let conversation = try #require(AntigravityConversationID(webAreaURL: url))
        try writeTranscript([
            ["type": "USER_INPUT", "content": "First question"],
            ["type": "PLANNER_RESPONSE", "content": "Repeated answer"],
            ["type": "USER_INPUT", "content": "Selected question"],
            ["type": "PLANNER_RESPONSE", "content": "Repeated answer"],
            ["type": "PLANNER_RESPONSE", "content": "One  two", "truncated_fields": ["content"]]
        ], conversationID: id, home: dir)
        let resolver = AntigravityCaptureContext(homeDirectory: dir)
        let selectedUser = try #require(await resolver.resolve(conversationID: conversation, selectedText: "Selected question", sessionTitle: "Fixture"))
        #expect(selectedUser.prompt.isEmpty)
        #expect(selectedUser.recentTurns.map(\.text) == ["First question", "Repeated answer", "Selected question"])
        let truncated = try #require(await resolver.resolve(conversationID: conversation, selectedText: "One  two", sessionTitle: "Fixture"))
        #expect(truncated.recentTurns.last?.text == "One  two…")
        #expect(await resolver.resolve(conversationID: conversation, selectedText: "Repeated answer", sessionTitle: "Fixture") == nil)
        #expect(await resolver.resolve(conversationID: conversation, selectedText: "One two", sessionTitle: "Fixture") == nil)
    }

    @Test("Verified conversation backlink survives an unmatched selection")
    @MainActor
    func unmatchedAntigravitySelectionKeepsBacklink() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let url = try #require(URL(string: "http://127.0.0.1:49807/c/\(id)"))
        let conversation = try #require(AntigravityConversationID(webAreaURL: url))
        try writeTranscript([
            ["type": "USER_INPUT", "content": "A logged question"],
            ["type": "PLANNER_RESPONSE", "content": "A logged reply"]
        ], conversationID: id, home: dir)
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let selection = CapturedSelection(
            text: "Selected rendered text", bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity", antigravityConversationID: conversation
        )
        let coordinator = try AppCoordinator(
            paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: selection), antigravityContext: AntigravityCaptureContext(homeDirectory: dir)
        )
        await coordinator.captureSelection()

        let entry = try #require(coordinator.outbox.loadEntries().first)
        #expect(entry.commentContent == nil)
        #expect(!entry.memoContent.contains("#rewind/has-ctx"))
        let card = try #require(coordinator.cards.first)
        #expect(card.sourceURL == "conversation://\(id)")
        #expect(card.verbatimText == selection.text)
    }

    private func writeTranscript(_ records: [[String: Any]], conversationID: String, home: URL) throws {
        let file = home.appendingPathComponent(".gemini/antigravity/brain/\(conversationID)/.system_generated/logs/transcript.jsonl")
        let lines = try records.map { record in
            String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        }
        try AtomicFile.writeUTF8(lines.joined(separator: "\n") + "\n", to: file)
    }

    @Test("Plugin repair retires generated capture hooks and preserves unrelated hooks and local data", arguments: ["environment", "quoted", "bare"])
    func officialPluginInstallerRetiresCaptureHooks(commandStyle: String) throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeBuildDir = dir.appendingPathComponent(".build/debug", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBuildDir, withIntermediateDirectories: true)
        let fakeSidecarSrc = fakeBuildDir.appendingPathComponent("coding-rewind-sidecar")
        let fakeCLISrc = fakeBuildDir.appendingPathComponent("coding-rewind")
        try AtomicFile.writeUTF8("#!/bin/sh\necho '{}'\n", to: fakeSidecarSrc, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeCLISrc, permissions: 0o755)

        let dataDir = dir.appendingPathComponent(commandStyle == "bare" ? "CodingRewind" : "Application Support/CodingRewind", isDirectory: true)
        let configDir = dir.appendingPathComponent("gemini-config", isDirectory: true)

        let hooksURL = configDir.appendingPathComponent("plugins/coding-rewind/hooks.json")
        let installedLegacyHook = dataDir.appendingPathComponent("bin/coding-rewind-hook")
        let installedLegacyBridge = dataDir.appendingPathComponent("bin/memos-mcp-bridge.sh")
        let oldSnapshot = dataDir.appendingPathComponent("active_turn.json")
        try AtomicFile.writeUTF8("old user snapshot", to: oldSnapshot)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: installedLegacyHook, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: installedLegacyBridge, permissions: 0o755)
        let command: String
        switch commandStyle {
        case "bare": command = installedLegacyHook.path
        case "quoted": command = "'\(installedLegacyHook.path)'"
        default: command = "/usr/bin/env 'CODING_REWIND_DATA_DIR=\(dataDir.path)' '\(installedLegacyHook.path)'"
        }
        let obsolete: [String: Any] = [
            "type": "command",
            "command": command,
            "timeout": 5
        ]
        let unrelated = ["type": "command", "command": "echo unrelated"]
        let previous: [String: Any] = [
            "coding-rewind": ["PostInvocation": [obsolete, unrelated], "Stop": [obsolete]],
            "other-plugin": ["Stop": [unrelated]]
        ]
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: previous), to: hooksURL)
        let pluginDir = try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: dataDir,
            configDirectoryURL: configDir,
            sourceCLIBinaryURL: fakeCLISrc,
            sourceSidecarBinaryURL: fakeSidecarSrc
        )

        let status = AntigravityIntegration.verify(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
        guard case .installed = status else {
            Issue.record("Expected .installed, got \(status)")
            return
        }
        let installedSidecar = AntigravityIntegration.stableSidecarBinaryURL(in: dataDir)
        let installedCLI = AntigravityIntegration.stableCLIBinaryURL(in: dataDir)
        #expect(!installedSidecar.path.contains("/.build/"))
        #expect(!installedCLI.path.contains("/.build/"))
        #expect(FileManager.default.isExecutableFile(atPath: installedSidecar.path))
        #expect(FileManager.default.isExecutableFile(atPath: installedCLI.path))
        #expect(!FileManager.default.fileExists(atPath: installedLegacyHook.path))
        #expect(!FileManager.default.fileExists(atPath: installedLegacyBridge.path))
        #expect(!FileManager.default.fileExists(atPath: oldSnapshot.path))

        let skillText = try String(contentsOf: pluginDir.appendingPathComponent("skills/rewind/SKILL.md"), encoding: .utf8)
        #expect(skillText.contains("list_snippets"))
        #expect(skillText.contains("search_snippets"))
        #expect(skillText.contains("get_snippet"))
        #expect(skillText.contains("archive_snippet"))
        #expect(skillText.contains("window: \"all\""))
        #expect(skillText.contains("status: \"synthesized\""))
        #expect(skillText.contains("conversation://"))
        #expect(!skillText.contains("memo_list_memos"))

        try FileManager.default.removeItem(at: installedCLI)
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir) == [.missingCLIBinary])
        #expect(throws: RewindError.ioError("缺少 coding-rewind，请用完整应用包安装插件")) {
            _ = try AntigravityIntegration.installOrRepair(
                dataDirectoryURL: dataDir,
                configDirectoryURL: configDir,
                language: .zhHans
            )
        }
        #expect(throws: RewindError.ioError("Missing coding-rewind; install the plugin from a packaged app bundle")) {
            _ = try AntigravityIntegration.installOrRepair(
                dataDirectoryURL: dataDir,
                configDirectoryURL: configDir,
                language: .en
            )
        }
        _ = try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: dataDir,
            configDirectoryURL: configDir,
            sourceCLIBinaryURL: fakeCLISrc,
            sourceSidecarBinaryURL: fakeSidecarSrc
        )
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir).isEmpty)

        let pluginJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: pluginDir.appendingPathComponent("plugin.json"))) as? [String: Any]
        )
        #expect(Set(pluginJSON.keys) == Set(["name", "displayName", "version", "description", "logo", "suggestedPrompts"]))
        #expect(pluginJSON["name"] as? String == "coding-rewind")
        #expect(pluginJSON["displayName"] as? String == "Coding Rewind")
        #expect(pluginJSON["version"] as? String == "0.12.0")
        #expect(pluginJSON["logo"] as? String == "assets/logo.svg")
        let prompts = try #require(pluginJSON["suggestedPrompts"] as? [String])
        #expect(prompts.count == 3)

        let installedLogo = try String(
            contentsOf: pluginDir.appendingPathComponent("assets/logo.svg"),
            encoding: .utf8
        )
        #expect(installedLogo == AntigravityIntegration.pluginLogoSVG)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let canonicalLogo = try String(
            contentsOf: repoRoot.appendingPathComponent("Resources/PluginLogo.svg"),
            encoding: .utf8
        )
        let paneLogo = try String(
            contentsOf: repoRoot.appendingPathComponent("antigravity-pane/lib/pane-assets/logo.svg"),
            encoding: .utf8
        )
        #expect(canonicalLogo == AntigravityIntegration.pluginLogoSVG)
        #expect(paneLogo == AntigravityIntegration.pluginLogoSVG)

        try FileManager.default.removeItem(at: pluginDir.appendingPathComponent("assets/logo.svg"))
        #expect(
            AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
                == [.missingOrOutdatedLogo]
        )
        let installer = AntigravityPluginInstaller(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
        try installer.refreshLocalizedMetadataIfInstalled(language: .zhHans)
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir).isEmpty)
        #expect(
            try String(contentsOf: pluginDir.appendingPathComponent("assets/logo.svg"), encoding: .utf8)
                == AntigravityIntegration.pluginLogoSVG
        )

        let hooksJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: pluginDir.appendingPathComponent("hooks.json"))) as? [String: Any]
        )
        #expect(hooksJSON["coding-rewind"] as? [String: [[String: String]]] == ["PostInvocation": [unrelated]])
        #expect(hooksJSON["other-plugin"] as? [String: [[String: String]]] == ["Stop": [unrelated]])
    }

    @Test("MenuStatusSnapshot models connection host+port, outbox badge, recent card truncation, and focusAndCheckCard")
    @MainActor
    func menuStatusSnapshotAndFocusCardBehavior() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let configDir = dir.appendingPathComponent("GeminiConfig", isDirectory: true)
        let dshHomeDir = dir.appendingPathComponent("DSHHome", isDirectory: true)
        let paths = try StoragePaths(
            dataDirectoryURL: dataDir,
            antigravityConfigDirectoryURL: configDir,
            dshHomeDirectoryURL: dshHomeDir
        )

        let selection = CapturedSelection(
            text: "First   line\n\nSecond\tline with extra spaces that exceeds thirty-six characters easily",
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Gemini Thread",
            documentURL: "https://gemini.google.com/app/123"
        )
        var coord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: selection),
            dshBinaryURLProvider: { nil }
        )

        let initialSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false)
        #expect(initialSnap.connection == .unconfigured)
        #expect(initialSnap.hotCardCount == 0)
        #expect(initialSnap.checkedCardCount == 0)
        #expect(initialSnap.pendingOutboxCount == 0)
        #expect(initialSnap.isPluginReady == false)
        #expect(initialSnap.isDSHPluginReady == false)
        #expect(initialSnap.isAccessibilityTrusted == false)
        #expect(initialSnap.recentCards.isEmpty)
        #expect(initialSnap.headerTitle == "Coding Rewind · 0 条片段")
        #expect(initialSnap.headerSubtitle == "仅保存在本机（未配置 Memos）")
        #expect(initialSnap.toggleHUDTitle == "显示片段浮窗")
        #expect(initialSnap.attentionIssues == [.accessibilityPermission, .activeHostPlugin(.antigravity)])
        #expect(initialSnap.attentionTitle == "需要处理：辅助功能权限与 Antigravity 插件…")

        await coord.captureSelection()
        let pendingSnap = coord.menuStatusSnapshot(isHUDVisible: true, isAccessibilityTrusted: true)
        #expect(pendingSnap.hotCardCount == 1)
        #expect(pendingSnap.checkedCardCount == 1)
        #expect(pendingSnap.pendingOutboxCount == 1)
        #expect(pendingSnap.isAccessibilityTrusted == true)
        #expect(pendingSnap.headerTitle == "Coding Rewind · 1 条片段（待同步 1 条）")
        #expect(pendingSnap.headerSubtitle == "仅保存在本机（未配置 Memos）")
        #expect(pendingSnap.toggleHUDTitle == "隐藏片段浮窗")
        #expect(pendingSnap.attentionIssues == [.activeHostPlugin(.antigravity)])
        #expect(pendingSnap.attentionTitle == "需要处理：Antigravity 插件待安装或修复…")
        #expect(pendingSnap.recentCards.count == 1)
        #expect(pendingSnap.recentCards[0].sourcePlatform == "gemini")
        #expect(pendingSnap.recentCards[0].isChecked == true)
        #expect(pendingSnap.recentCards[0].titlePreview == "First line Second line with extra sp…")

        try paths.saveMemosURLString("https://memos.example.com:443/api/memos/")
        let defaultPortSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
        #expect(
            defaultPortSnap.connection == .configured(
                hostSummary: "memos.example.com",
                baseURL: try #require(URL(string: "https://memos.example.com:443"))
            )
        )
        #expect(defaultPortSnap.headerSubtitle == "Memos 已配置（memos.example.com）")

        try paths.saveMemosURLString("http://localhost:5230")
        let fakeSidecar = dir.appendingPathComponent("coding-rewind-sidecar")
        let fakeCLI = dir.appendingPathComponent("coding-rewind")
        try AtomicFile.writeUTF8("#!/bin/sh\necho '{}'\n", to: fakeSidecar, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeCLI, permissions: 0o755)
        coord.installOrRepairPlugin(sourceCLIBinaryURL: fakeCLI, sourceSidecarURL: fakeSidecar)

        let now = Date()
        coord.checkedCardIDs.removeAll()
        let menuCards = (1...6).map { idx in
            RewindCard(
                id: "c-\(idx)",
                rawContent: "#rewind/ready #source/claude\n\n> **Title:** \(idx == 1 ? "Multi line Card One" : "Card \(idx)")\n> **Source:** [Claude](https://claude.ai)\n\nBody \(idx)",
                status: .ready,
                sourcePlatform: "claude",
                title: idx == 1 ? "  Multi\n  line\tCard One  " : "Card \(idx)",
                sourceTitle: "Claude",
                verbatimText: "Body \(idx)",
                createdAt: now.addingTimeInterval(Double(-idx))
            )
        }
        try coord.hotCache.saveCards(menuCards)
        try FileManager.default.removeItem(at: paths.outboxFileURL)
        coord = try AppCoordinator(
            paths: paths,
            environment: coord.environment,
            memosClient: coord.memosClient,
            capturer: coord.capturer,
            dshBinaryURLProvider: { nil }
        )
        coord.focusAndCheckCard(id: "nonexistent-id")
        #expect(coord.checkedCardIDs.isEmpty)

        coord.focusAndCheckCard(id: "c-3")
        #expect(coord.focusedCardID == "c-3")
        #expect(coord.checkedCardIDs == Set(["c-3"]))

        let customPortSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
        #expect(
            customPortSnap.connection == .configured(
                hostSummary: "localhost:5230",
                baseURL: try #require(URL(string: "http://localhost:5230"))
            )
        )
        #expect(customPortSnap.isPluginReady == true)
        #expect(customPortSnap.isDSHPluginReady == false)
        #expect(customPortSnap.headerSubtitle == "Memos 已配置（localhost:5230）")
        #expect(customPortSnap.attentionIssues.isEmpty)
        #expect(customPortSnap.attentionTitle == nil)
        #expect(customPortSnap.recentCards.count == 5)
        #expect(customPortSnap.recentCards[0].titlePreview == "Multi line Card One")
        #expect(customPortSnap.recentCards[2].id == "c-3")
        #expect(customPortSnap.recentCards[2].isChecked == true)

        let axOnlySnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false)
        #expect(axOnlySnap.attentionIssues == [.accessibilityPermission])
        #expect(axOnlySnap.attentionTitle == "需要处理：辅助功能权限未授权…")

        coord.conversationHost = .dsh
        let dshPluginOnlySnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
        #expect(dshPluginOnlySnap.conversationHost == .dsh)
        #expect(dshPluginOnlySnap.attentionIssues == [.activeHostPlugin(.dsh)])
        #expect(dshPluginOnlySnap.attentionTitle == "需要处理：DSH 插件待安装或修复…")

        let dshBothIssuesSnap = coord.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: false)
        #expect(dshBothIssuesSnap.attentionIssues == [.accessibilityPermission, .activeHostPlugin(.dsh)])
        #expect(dshBothIssuesSnap.attentionTitle == "需要处理：辅助功能权限与 DSH 插件…")
    }
    @Test("Sidecar installation preserves host project assignment and refuses unknown config shapes")
    func sidecarInstallationConfigBoundaries() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("helper")
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: source, permissions: 0o755)
        let data = dir.appendingPathComponent("Data", isDirectory: true)
        let config = dir.appendingPathComponent("Config", isDirectory: true)
        let plugin = try AntigravityIntegration.installOrRepair(dataDirectoryURL: data, configDirectoryURL: config, sourceCLIBinaryURL: source, sourceSidecarBinaryURL: source)
        let configURL = config.appendingPathComponent("config.json")
        var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        let sidecars = try #require(root["sidecars"] as? [String: Any])
        #expect((sidecars["coding-rewind/launcher"] as? [String: Bool]) == ["enabled": true])
        let sidecar = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("sidecars/launcher/sidecar.json"))) as? [String: Any])
        #expect(sidecar["command"] as? String == AntigravityIntegration.stableSidecarBinaryURL(in: data).path)
        #expect(sidecar["args"] as? [String] == ["--data-dir", data.path])
        #expect(sidecar["restart_policy"] as? String == "always")
        root["sidecars"] = ["coding-rewind/launcher": ["enabled": false, "projectId": "host-project", "schemaVersion": 1], "other/worker": ["enabled": true]]
        root["unrelated"] = "preserve me"
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: root), to: configURL)
        try AntigravityIntegration.installOrRepair(dataDirectoryURL: data, configDirectoryURL: config)
        let repaired = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        let repairedSidecars = try #require(repaired["sidecars"] as? [String: Any])
        let launcher = try #require(repairedSidecars["coding-rewind/launcher"] as? [String: Any])
        #expect(launcher["enabled"] as? Bool == true)
        #expect(launcher["projectId"] as? String == "host-project")
        #expect(launcher["schemaVersion"] as? Int == 1)
        #expect(repairedSidecars["other/worker"] != nil)
        #expect(repaired["unrelated"] as? String == "preserve me")
        for invalid in ["[]", "{\"sidecars\":[]}", "{\"sidecars\":{\"coding-rewind/launcher\":[]}}"] {
            try AtomicFile.writeUTF8(invalid, to: configURL)
            #expect(throws: RewindError.self) { try AntigravityIntegration.installOrRepair(dataDirectoryURL: data, configDirectoryURL: config) }
            #expect(try String(contentsOf: configURL, encoding: .utf8) == invalid)
        }
    }

    @Test("HUD resumes an uncertain request, never resends it, and requires explicit acknowledgment")
    @MainActor
    func uncertainConversationRecovery() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL)
        let current = try store.submit(prompt: "private prompt", cardIDs: ["memo"], markSynthesized: false)
        let capturer = StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        let coordinator = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(coordinator.checkedCardIDs == ["memo"])
        coordinator.markSynthesizedOnLaunch = true
        #expect(await coordinator.launchChecked(in: .antigravity, waitSeconds: 0) == .failed(state: .unknown))
        coordinator.endUnconfirmedConversation()
        #expect(try store.current()?.markSynthesized == false)
        #expect(try store.current()?.requestId == current.requestId)
        #expect(try store.pendingRequests().count == 1)
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .unknown))
        try store.removeRequest(current.requestId)
        #expect(await coordinator.launchChecked(in: .antigravity, waitSeconds: 0) == .failed(state: .unknown))
        #expect(coordinator.canEndUnconfirmedConversation)
        coordinator.endUnconfirmedConversation()
        #expect(try store.current() == nil)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(await coordinator.launchChecked(in: .antigravity, waitSeconds: 0) == nil)
        #expect(try store.pendingRequests().isEmpty)
    }

    @Test("Changing the selected host cannot replace an existing request or its archive intent", arguments: ConversationHost.allCases)
    @MainActor
    func persistedConversationWins(host: ConversationHost) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: host)
        let current = try store.submit(prompt: "original prompt", cardIDs: ["original-card"], markSynthesized: true)
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .unknown))
        try store.removeRequest(current.requestId)
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [:],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        let other: ConversationHost = host == .dsh ? .antigravity : .dsh
        coordinator.conversationHost = other
        coordinator.markSynthesizedOnLaunch = false
        coordinator.checkedCardIDs = ["changed-card"]
        #expect(await coordinator.launchChecked(in: other, waitSeconds: 0) == .failed(state: .unknown))
        #expect(coordinator.effectiveConversationHost == host)
        #expect(try store.current() == current)
        let otherStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: other)
        #expect(try otherStore.current() == nil)
        #expect(try store.pendingRequests().isEmpty)
        let restored = try AppCoordinator(paths: paths, environment: [:], capturer: coordinator.capturer)
        #expect(restored.conversationHost == other)
        #expect(restored.effectiveConversationHost == host)
        #expect(restored.canEndUnconfirmedConversation)
    }

    @Test("A confirmed DSH prefill clears current without explicit separate open step and allows reopen")
    @MainActor
    func confirmedDSHPrefillAndReopen() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        let current = try store.submit(prompt: "already filled", cardIDs: ["memo"], markSynthesized: false)
        let threadID = UUID().uuidString
        let reference = ConversationReference(host: .dsh, id: threadID)
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .succeeded, conversationId: threadID))
        try store.removeRequest(current.requestId)
        var opened: [ConversationReference] = []
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [:],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        coordinator.onOpenConversation = { opened.append($0); return true }
        #expect(await coordinator.launchChecked(waitSeconds: 0) == .succeeded(reference))
        #expect(!coordinator.isErrorBanner)
        #expect(coordinator.activeConversationHost == nil)
        #expect(try store.current() == nil)
        #expect(coordinator.confirmedConversation == reference)
        coordinator.reopenConfirmedConversation()
        #expect(opened == [reference])
    }

    @Test("DSH handoff receives the complete shared prompt and unknown results retain every card")
    @MainActor
    func dshSubmissionAndUnknown() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let card = try #require(MemosWireFormat.parseMemo(id: "memo", rawContent: "#rewind/ready #source/chatgpt\n\n> Title: 测试\n> Context: 上下文\n> Source: [出处](https://chatgpt.com/c/example)\n\n汉字 e\u{301}\n```swift\nlet x = 1\n\nprint(x)\n```", createdAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])
        let deliveries = DSHDeliveryRecorder()
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [:],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        coordinator.onWakeHost = { host in
            guard host == .dsh else { return }
            let dshStore = coordinator.handoffStore(for: .dsh)
            if let worker = try? ConversationSidecarWorker.acquireIfUnlocked(store: dshStore) {
                try? worker.processPending { request in
                    deliveries.record(request.prompt)
                    return (.unknown, nil)
                }
            }
        }
        coordinator.conversationHost = .dsh
        coordinator.checkedCardIDs = [card.id]
        coordinator.markSynthesizedOnLaunch = true
        #expect(await coordinator.launchChecked(waitSeconds: 0) == .failed(state: .unknown))
        coordinator.conversationHost = .antigravity
        #expect(await coordinator.launchChecked(waitSeconds: 0) == .failed(state: .unknown))
        #expect(deliveries.prompts == [ConversationPrompt.buildPrompt(for: [card])])
        #expect(coordinator.cards == [card])
        #expect(coordinator.checkedCardIDs == [card.id])
        #expect(try coordinator.handoffStore(for: .dsh).current()?.archiveCardIDs == [card.id])
        #expect(try coordinator.handoffStore(for: .antigravity).current() == nil)
        #expect(coordinator.confirmedConversation == nil)
    }

    @Test("Startup prunes stale expired and rejected handoffs while preserving unknown and succeeded recovery", arguments: [ConversationReceipt.State.expired, .rejected])
    @MainActor
    func startupPrunesTerminalFailureReceiptsAndPreservesRecoverableOnes(terminalFailure: ConversationReceipt.State) throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let capturer = StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let antigravityStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .antigravity)
        let stale = try antigravityStore.submit(prompt: "stale prompt", cardIDs: ["stale-card"], markSynthesized: true, now: baseDate)
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: stale.requestId, state: terminalFailure, updatedAt: baseDate.addingTimeInterval(10)))
        try antigravityStore.removeRequest(stale.requestId)

        let cleanCoordinator = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(cleanCoordinator.activeConversationHost == nil)
        #expect(cleanCoordinator.bannerMessage == nil)
        #expect(cleanCoordinator.checkedCardIDs.isEmpty)
        #expect(cleanCoordinator.confirmedConversation == nil)
        #expect(try cleanCoordinator.handoffStore(for: .antigravity).current() == nil)

        let staleBeforeUnknown = try antigravityStore.submit(prompt: "older stale", cardIDs: ["stale-card"], markSynthesized: false, now: baseDate)
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: staleBeforeUnknown.requestId, state: terminalFailure, updatedAt: baseDate.addingTimeInterval(5)))
        try antigravityStore.removeRequest(staleBeforeUnknown.requestId)

        let dshStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        let unknownCurrent = try dshStore.submit(prompt: "uncertain dsh", cardIDs: ["unknown-card"], markSynthesized: false, now: baseDate.addingTimeInterval(20))
        try dshStore.saveReceipt(ConversationReceipt(requestId: unknownCurrent.requestId, state: .unknown, updatedAt: baseDate.addingTimeInterval(25)))
        try dshStore.removeRequest(unknownCurrent.requestId)

        let unknownRestored = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(try unknownRestored.handoffStore(for: .antigravity).current() == nil)
        #expect(unknownRestored.activeConversationHost == .dsh)
        #expect(unknownRestored.canEndUnconfirmedConversation)
        #expect(unknownRestored.checkedCardIDs == ["unknown-card"])
        #expect(unknownRestored.bannerMessage != nil)

        try dshStore.clearCurrent(requestId: unknownCurrent.requestId)
        let staleBeforeSucceeded = try dshStore.submit(prompt: "older dsh stale", cardIDs: ["stale-dsh"], markSynthesized: false, now: baseDate)
        try dshStore.saveReceipt(ConversationReceipt(requestId: staleBeforeSucceeded.requestId, state: terminalFailure, updatedAt: baseDate.addingTimeInterval(5)))
        try dshStore.removeRequest(staleBeforeSucceeded.requestId)

        let threadID = UUID().uuidString
        let succeededCurrent = try antigravityStore.submit(prompt: "unarchived succeeded", cardIDs: ["ready-card"], markSynthesized: true, now: baseDate.addingTimeInterval(30))
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: succeededCurrent.requestId, state: .succeeded, updatedAt: baseDate.addingTimeInterval(35), conversationId: threadID))
        try antigravityStore.removeRequest(succeededCurrent.requestId)

        let succeededRestored = try AppCoordinator(paths: paths, environment: [:], capturer: capturer)
        #expect(try succeededRestored.handoffStore(for: .dsh).current() == nil)
        #expect(succeededRestored.activeConversationHost == .antigravity)
        #expect(succeededRestored.confirmedConversation == ConversationReference(host: .antigravity, id: threadID))
        #expect(succeededRestored.canEndUnarchivedConversation)
        #expect(succeededRestored.checkedCardIDs == ["ready-card"])
        #expect(succeededRestored.bannerMessage != nil)
    }

    @Test("A confirmed conversation archives only successfully patched cards and retries archiving without another conversation", arguments: ConversationHost.allCases, [false, true])
    @MainActor
    func conversationArchiveFailureAndRetry(host: ConversationHost, queued: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (500, Data()) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let card = try #require(MemosWireFormat.parseMemo(
            id: "memo", rawContent: "#rewind/ready #source/macos\n\noriginal",
            createdAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)),
            isOfflinePending: queued
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])
        if queued {
            try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(
                clientClipId: card.id, memoContent: card.rawContent, commentContent: nil, createdAt: card.createdAt
            ))
        }
        var coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local", StoragePaths.memosTokenEnvironmentKey: "fixture-token", StoragePaths.qaEnvironmentKey: "1"], memosClient: MemosClient(session: makeMockSession()), capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")))
        let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: host)
        coordinator.onOpenConversation = { _ in true }
        coordinator.checkedCardIDs = [card.id]
        let current = try store.submit(prompt: ConversationPrompt.buildPrompt(for: [card]), cardIDs: [card.id], markSynthesized: true)
        let conversationID = UUID().uuidString
        try store.saveReceipt(ConversationReceipt(requestId: current.requestId, state: .succeeded, conversationId: conversationID))
        try store.removeRequest(current.requestId)
        #expect(await coordinator.launchChecked(in: host, waitSeconds: 0) == .succeeded(ConversationReference(host: host, id: conversationID)))
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.checkedCardIDs == [card.id])
        #expect(coordinator.cards == [card])
        #expect(try store.current()?.requestId == current.requestId)
        #expect(try store.pendingRequests().isEmpty)
        let freshContent = "#rewind/ready #source/macos #color/green #project/handoff\n\n> **Title:** Updated after handoff\n\noriginal"
        let freshMemo = try JSONEncoder().encode(MemoWireDTO(name: "memos/memo", content: freshContent, visibility: "PRIVATE"))
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "POST" { return (409, Data()) }
            return req.httpMethod == "GET" ? (200, freshMemo) : (204, Data())
        }
        #expect(await coordinator.launchChecked(in: host, waitSeconds: 0) == .succeeded(ConversationReference(host: host, id: conversationID)))
        let patch = try #require(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).last { $0.method == "PATCH" })
        let payload = try JSONDecoder().decode([String: String].self, from: Data(patch.body.utf8))
        let expected = "#rewind/synthesized #source/macos #color/green #project/handoff\n\n> **Title:** Updated after handoff\n\noriginal"
        #expect(payload["content"]?.utf8.elementsEqual(expected.utf8) == true)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(try store.current() == nil)
        #expect(await coordinator.launchChecked(in: host, waitSeconds: 0) == nil)
        #expect(try store.pendingRequests().isEmpty)
        try coordinator.hotCache.saveCards([card])
        coordinator = try AppCoordinator(paths: paths, environment: coordinator.environment, memosClient: coordinator.memosClient, capturer: coordinator.capturer)
        coordinator.onOpenConversation = { _ in true }
        coordinator.checkedCardIDs = [card.id, "missing-old-card"]
        let partial = try store.submit(prompt: "another confirmed conversation", cardIDs: [card.id, "missing-old-card"], markSynthesized: true)
        try store.saveReceipt(ConversationReceipt(requestId: partial.requestId, state: .succeeded, conversationId: conversationID))
        try store.removeRequest(partial.requestId)
        _ = await coordinator.launchChecked(in: host, waitSeconds: 0)
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.canEndUnarchivedConversation)
        #expect(try store.current()?.archiveCardIDs == ["missing-old-card"])
        #expect(coordinator.checkedCardIDs == ["missing-old-card"])
        _ = await coordinator.launchChecked(in: host, waitSeconds: 0)
        #expect(try store.current()?.archiveCardIDs == ["missing-old-card"])
        #expect(coordinator.isErrorBanner)
        coordinator.endUnarchivedConversation()
        #expect(try store.current() == nil)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(try store.pendingRequests().isEmpty)
    }

    @Test("AntigravityConversationID accepts loopback HTTP and HTTPS conversation URLs including trailing slash")
    func antigravityConversationIDAcceptsLoopbackHTTPAndHTTPS() throws {
        let rawUUID = "F7ECEA74-AD04-4857-9E98-9468BA725E79"
        let expectedBacklink = "conversation://\(rawUUID.lowercased())"

        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "http://127.0.0.1:49807/c/\(rawUUID)")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "http://127.0.0.1:49807/c/\(rawUUID)/")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "https://127.0.0.1/c/\(rawUUID)")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "https://127.0.0.1/c/\(rawUUID)/?project=fixture")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "HTTPS://127.0.0.1:8443/c/\(rawUUID)")))?.backlink == expectedBacklink)

        let invalidURLs = [
            "ws://127.0.0.1/c/\(rawUUID)",
            "file:///c/\(rawUUID)",
            "https://localhost/c/\(rawUUID)",
            "https://example.com/c/\(rawUUID)",
            "https://user:pass@127.0.0.1/c/\(rawUUID)",
            "https://127.0.0.1/\(rawUUID)",
            "https://127.0.0.1/c/not-a-uuid",
            "https://127.0.0.1/c//\(rawUUID)",
            "https://127.0.0.1/c/\(rawUUID)/extra"
        ]
        for candidate in invalidURLs {
            let url = try #require(URL(string: candidate))
            #expect(AntigravityConversationID(webAreaURL: url) == nil)
        }
    }

    @Test("captureSelection rolls back optimistic card from memory and cache when outbox enqueue throws", arguments: [false, true])
    @MainActor
    func outboxEnqueueFailureRollsBackProvisionalCard(configuredRemoteFails: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let existing = try #require(MemosWireFormat.parseMemo(
            id: "existing-card",
            rawContent: "#rewind/ready #source/macos\n\nExisting persisted card",
            createdAt: Date()
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([existing])

        if configuredRemoteFails {
            MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (-1, Data()) }
        }
        let env: [String: String] = configuredRemoteFails
            ? [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "fixture-token",
                StoragePaths.qaEnvironmentKey: "1"
            ]
            : [StoragePaths.qaEnvironmentKey: "1"]

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Unpersisted phantom candidate",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity"
            ))
        )
        coordinator.focusAndCheckCard(id: existing.id)

        let lockCollisionDir = paths.outboxFileURL.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lockCollisionDir, withIntermediateDirectories: true)

        let outcome = await coordinator.captureSelection()
        if case .failed = outcome {} else {
            Issue.record("Expected .failed when outbox.enqueue throws, got \(outcome)")
        }

        #expect(coordinator.cards.map(\.id) == [existing.id])
        #expect(coordinator.checkedCardIDs == Set([existing.id]))
        #expect(coordinator.focusedCardID == existing.id)
        #expect(coordinator.hotCache.loadCards().map(\.id) == [existing.id])
        #expect(coordinator.isErrorBanner)
    }

    @Test("captureSelection returns structured saved, queuedOffline, and failed outcomes")
    @MainActor
    func captureSelectionReturnsStructuredOutcomes() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "memoId" })?.value ?? "srv-1"
            let parsed = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let content = (parsed["content"] as? String) ?? "#rewind/pending #source/antigravity\n\nsaved"
            let payload: [String: Any] = [
                "name": "memos/\(memoID)",
                "content": content,
                "createTime": "2026-11-14T05:00:00Z"
            ]
            return (200, try! JSONSerialization.data(withJSONObject: payload))
        }

        let onlineCoordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Saved highlight",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity"
            ))
        )
        let savedOutcome = await onlineCoordinator.captureSelection()
        if case .saved(let cardID, let sourceTitle) = savedOutcome {
            #expect(cardID.hasPrefix("rw-"))
            #expect(sourceTitle == "Antigravity")
        } else {
            Issue.record("Expected .saved outcome, got \(savedOutcome)")
        }

        MockMemosURLProtocol.register(suiteID: suiteID) { _, _ in (-1, Data()) }
        let offlineOutcome = await onlineCoordinator.captureSelection()
        if case .queuedOffline(let cardID) = offlineOutcome {
            #expect(cardID.hasPrefix("rw-"))
        } else {
            Issue.record("Expected .queuedOffline outcome, got \(offlineOutcome)")
        }

        let emptyCoordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(
                text: "   ",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity"
            ))
        )
        #expect(await emptyCoordinator.captureSelection() == .failed(.emptySelection))
    }

    @Test("MemosWireFormat round-trips middle dots and brackets in source titles and caps client clip IDs at 32 chars")
    func sourceLineRoundTripsMiddleDotsAndBracketsAndCapsClientClipID() throws {
        let now = try #require(MemosWireFormat.parseISO8601("2026-11-14T08:00:00Z"))
        let titles: [(title: String, url: String?, expectedURL: String?)] = [
            ("A · B", "https://chatgpt.com/c/1", "https://chatgpt.com/c/1"),
            ("[Draft v2] · Notes [WIP]", "https://claude.ai/chat/abc", "https://claude.ai/chat/abc"),
            ("[fn](args) · Session", "conversation://aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "conversation://aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
            ("Local · Window [1]", nil, nil)
        ]

        for sample in titles {
            let raw = try MemosWireFormat.formatRawMemoContent(
                verbatimText: "Verbatim body",
                sourcePlatform: "chatgpt",
                sourceTitle: sample.title,
                sourceURL: sample.url,
                capturedAt: now,
                hasContext: false
            )
            let parsed = try #require(MemosWireFormat.parseMemo(id: "memo-rt", rawContent: raw, createdAt: now, now: now))
            #expect(parsed.sourceTitle == sample.title)
            #expect(parsed.sourceURL == sample.expectedURL)
            #expect(parsed.verbatimText == "Verbatim body")
        }

        let noTimestamp = MemosWireFormat.parseSourceLine("[A · B](https://chatgpt.com/c/1)")
        #expect(noTimestamp.title == "A · B")
        #expect(noTimestamp.url == "https://chatgpt.com/c/1")

        let plainEscaped = MemosWireFormat.parseSourceLine("Draft \\[v2\\] · Notes · 2026-11-14T08:00:00Z")
        #expect(plainEscaped.title == "Draft [v2] · Notes")
        #expect(plainEscaped.url == nil)

        for candidateDate in [
            now,
            Date(timeIntervalSince1970: -500),
            Date.distantFuture,
            Date(timeIntervalSince1970: 1e25)
        ] {
            let clipID = MemosWireFormat.makeClientClipID(now: candidateDate)
            #expect(clipID.utf8.count <= 32)
            #expect(!clipID.hasSuffix("-"))
            #expect(MemosWireFormat.isValidMemoID(clipID))
            #expect(MemosWireFormat.isValidMemoID("\(clipID)-ctx"))
        }
    }

    @Test("Outbox replay verifies private clip identity before accepting HTTP 409", arguments: ["canonical", "notFound", "invalidName", "differentBytes", "public", "empty", "unparseable"])
    func createClipResolvesCanonicalServerIDOn409(mode: String) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let now = try #require(MemosWireFormat.parseISO8601("2026-11-14T08:30:00Z"))
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let clipID = "rw-1794645000-abcd1234"
        let rawContent = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "  Cafe\u{301}\r\n\tline  \n",
            sourcePlatform: "antigravity",
            sourceTitle: "Session · Retry",
            sourceURL: "conversation://conv-retry",
            capturedAt: now,
            hasContext: true
        )
        let comment = CaptureContext(
            sessionTitle: "Session · Retry",
            prompt: "Why did retry post to wrong ID?",
            recentTurns: [ConversationTurn(role: "User", text: "Why did retry post to wrong ID?")]
        ).formattedCommentMarkdown()
        let enriched = "#rewind/synthesized #source/antigravity #project/replay\n\n> **Title:** Enriched\n\n  Cafe\u{301}\r\n\tline  \n"
        let entry = OutboxEntry(clientClipId: clipID, memoContent: rawContent, commentContent: comment, createdAt: now)
        try outbox.enqueue(entry)

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path == "/api/memos" {
                return (409, Data("{\"message\":\"already exists\"}".utf8))
            }
            if req.httpMethod == "GET" && path == "/api/memos/\(clipID)" {
                switch mode {
                case "notFound":
                    return (404, Data())
                case "invalidName":
                    let dto: [String: Any] = ["name": "", "content": rawContent]
                    return (200, (try? JSONSerialization.data(withJSONObject: dto)) ?? Data())
                default:
                    let stored: String
                    switch mode {
                    case "differentBytes": stored = enriched.replacingOccurrences(of: "e\u{301}", with: "\u{e9}")
                    case "empty": stored = ""
                    case "unparseable": stored = "A memo outside Coding Rewind"
                    default: stored = enriched
                    }
                    let dto = MemoWireDTO(
                        name: "memos/srv-canonical-77", content: stored,
                        createTime: "2026-11-14T08:30:00Z", visibility: mode == "public" ? "PUBLIC" : "PRIVATE"
                    )
                    return (200, try! JSONEncoder().encode(dto))
                }
            }
            if req.httpMethod == "POST" && path.hasSuffix("/comments") {
                return (200, Data("{\"name\":\"memos/comment-1\",\"content\":\"ok\"}".utf8))
            }
            return (500, Data())
        }

        let client = MemosClient(session: makeMockSession())
        if mode != "canonical" {
            do {
                _ = try await outbox.deliver(entry, using: client, baseURL: baseURL, token: "tok-409")
                Issue.record("Expected a replay conflict")
            } catch let error as RewindError {
                guard case .httpError(409, _) = error else { throw error }
            }
            let result = try await outbox.flush(using: client, baseURL: baseURL, token: "tok-409")
            #expect(result.flushed.isEmpty)
            #expect(result.remaining == [entry])
            #expect(outbox.loadEntries() == [entry])
            #expect(!MockMemosURLProtocol.recordedRequests(suiteID: suiteID).contains { $0.url.path.hasSuffix("/comments") })
            return
        }

        let result = try await outbox.flush(using: client, baseURL: baseURL, token: "tok-409")
        let saved = try #require(result.flushed.first?.card)
        #expect(saved.id == "srv-canonical-77")
        #expect(saved.rawContent.utf8.elementsEqual(enriched.utf8))
        #expect(outbox.loadEntries().isEmpty)
        let recorded = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recorded.count == 3)
        #expect(recorded[0].method == "POST" && recorded[0].url.path == "/api/memos")
        #expect(recorded[1].method == "GET" && recorded[1].url.path == "/api/memos/\(clipID)")
        #expect(recorded[2].method == "POST" && recorded[2].url.path == "/api/memos/srv-canonical-77/comments")
        #expect(recorded[2].url.query == "commentId=\(clipID)-ctx")
    }

    @Test("Remote metadata writes keep a new same-ID outbox entry queued during PATCH", arguments: [false, true])
    func metadataWritePreservesNewOutboxSnapshot(archive: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let outbox = OfflineOutbox(fileURL: paths.outboxFileURL)
        let id = "same-id"
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let raw = "#rewind/ready #source/macos\n\nOriginal body"
        let replacement = OutboxEntry(
            clientClipId: id, memoContent: "#rewind/pending #source/macos\n\nNew queued body",
            commentContent: nil, createdAt: now.addingTimeInterval(1)
        )
        try outbox.enqueue(OutboxEntry(clientClipId: id, memoContent: raw, commentContent: nil, createdAt: now))
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let dto = try JSONEncoder().encode(MemoWireDTO(name: "memos/\(id)", content: raw))
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/api/memos"), ("GET", "/api/memos/same-id"):
                return (200, dto)
            case ("PATCH", "/api/memos/same-id"):
                do { try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(replacement) }
                catch { Issue.record("Could not queue replacement: \(error)") }
                return (204, Data())
            case ("GET", "/api/memos/same-id/comments"):
                return (200, Data(#"{"memos":[]}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let repo = SnippetRepository(paths: paths, environment: [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ], client: MemosClient(session: makeMockSession()))

        if archive {
            #expect(try await repo.archiveSnippet(id: id).status == .synthesized)
        } else {
            #expect(try await repo.updateSnippetMetadata(id: id, patch: SnippetMetadataPatch(title: "Updated")).title == "Updated")
        }
        #expect(outbox.loadEntries() == [replacement])
    }

    @Test("Remote note append resolves credentials and fetches the memo once, and metadata edits preserve notes")
    func appendNoteReadsMemoAndCredentialsOnce() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let fakeOp = dir.appendingPathComponent("fake-op")
        try AtomicFile.writeUTF8("#!/bin/sh\nprintf fixture-token\n", to: fakeOp, permissions: 0o755)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "op_executable": fakeOp.path, "token_reference": "op://vault/memos/token"
        ], format: .xml, options: 0)
        try AtomicFile.writeData(plist, to: paths.developerCredentialsFileURL)
        let resolutions = LockedBox(0)
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let id = "memo-note"
        let now = Date()
        let dto = try JSONEncoder().encode(MemoWireDTO(name: "memos/\(id)", content: "#rewind/ready #source/macos\n\nOriginal body"))
        let existingNote = try MemosWireFormat.formatNoteComment(note: "Earlier note", author: nil, createdAt: now.addingTimeInterval(-15))
        let comments = try JSONEncoder().encode(["memos": [MemoWireDTO(name: "memos/note-previous", content: existingNote)]])
        let commentStatus = LockedBox(200)
        MockMemosURLProtocol.register(suiteID: suiteID) { req, body in
            guard req.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" else { return (401, Data()) }
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/api/memos/memo-note"):
                return (200, dto)
            case ("GET", "/api/memos/memo-note/comments"):
                return (commentStatus.withValue { $0 }, comments)
            case ("POST", "/api/memos/memo-note/comments"):
                let request = try! JSONDecoder().decode([String: String].self, from: body)
                #expect(request["visibility"] == "PRIVATE")
                return (200, try! JSONEncoder().encode(MemoWireDTO(name: "memos/note-new", content: request["content"]!)))
            case ("PATCH", "/api/memos/memo-note"):
                return (204, Data())
            default:
                return (404, Data())
            }
        }
        let repo = SnippetRepository(paths: paths, environment: [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ], client: MemosClient(session: makeMockSession()), executableValidator: { url in
            resolutions.withValue { $0 += 1 }
            return url == fakeOp.resolvingSymlinksInPath()
        })

        let record = try await repo.appendSnippetNote(id: id, content: "New note", now: now)
        #expect(record.notes.map(\.content) == ["Earlier note", "New note"])
        #expect(resolutions.withValue { $0 } == 1)
        let gets = MockMemosURLProtocol.recordedRequests(suiteID: suiteID).filter { $0.method == "GET" }
        #expect(gets.map { $0.url.path } == ["/api/memos/memo-note", "/api/memos/memo-note/comments"])

        let updated = try await repo.updateSnippetMetadata(id: id, patch: SnippetMetadataPatch(title: "Edited"), now: now)
        #expect(updated.notes.map(\.content) == ["Earlier note"])

        commentStatus.withValue { $0 = 500 }
        do {
            _ = try await repo.getSnippet(id: id, now: now)
            Issue.record("Expected comment-fetch failure")
        } catch let error as RewindError {
            guard case .httpError(500, _) = error else { throw error }
        }
    }

    @Test("AppCoordinator.refresh clears isOfflinePending on flushed outbox cards even when listHotClips throws")
    @MainActor
    func refreshClearsOfflinePendingWhenListHotClipsFails() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let selection = CapturedSelection(
            text: "Flushed before list failure",
            bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity",
            windowTitle: "Flush · Reconciliation"
        )
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: selection)
        )
        let outcome = await coordinator.captureSelection()
        guard case .queuedOffline(let queuedID) = outcome else {
            Issue.record("Expected .queuedOffline, got \(outcome)")
            return
        }
        #expect(coordinator.cards.first?.isOfflinePending == true)
        #expect(coordinator.checkedCardIDs == Set([queuedID]))
        #expect(coordinator.focusedCardID == queuedID)

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            if req.httpMethod == "POST" && req.url?.path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let resp: [String: Any] = [
                    "name": "memos/srv-reconciled-1",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(Date())
                ]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            return (503, Data("{\"error\":\"list unavailable\"}".utf8))
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        await coordinator.refresh()

        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.cards.map(\.id) == ["srv-reconciled-1"])
        #expect(coordinator.cards.first?.isOfflinePending == false)
        #expect(coordinator.checkedCardIDs == Set(["srv-reconciled-1"]))
        #expect(coordinator.focusedCardID == "srv-reconciled-1")
        #expect(coordinator.isErrorBanner)

        let persisted = coordinator.hotCache.loadCards()
        #expect(persisted.map(\.id) == ["srv-reconciled-1"])
        #expect(persisted.first?.isOfflinePending == false)
    }

    @Test("AntigravityCaptureContext rejects orphan assistant messages and groups consecutive user turns into one round")
    func antigravityOrphanAssistantAndConsecutiveUserRounds() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let orphanID = "11111111-1111-1111-1111-111111111111"
        let orphanURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(orphanID)"))
        let orphanConv = try #require(AntigravityConversationID(webAreaURL: orphanURL))
        try writeTranscript([
            ["type": "PLANNER_RESPONSE", "content": "Orphan assistant reply without user prompt"]
        ], conversationID: orphanID, home: dir)

        let resolver = AntigravityCaptureContext(homeDirectory: dir)
        #expect(await resolver.resolve(
            conversationID: orphanConv,
            selectedText: "Orphan assistant reply",
            sessionTitle: "Orphan"
        ) == nil)

        let groupedID = "22222222-2222-2222-2222-222222222222"
        let groupedURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(groupedID)"))
        let groupedConv = try #require(AntigravityConversationID(webAreaURL: groupedURL))
        try writeTranscript([
            ["type": "USER_INPUT", "content": "Round 1"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 1"],
            ["type": "USER_INPUT", "content": "Round 2 part A"],
            ["type": "USER_INPUT", "content": "Round 2 part B"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 2"],
            ["type": "USER_INPUT", "content": "Round 3"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 3"],
            ["type": "USER_INPUT", "content": "Round 4"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 4"],
            ["type": "USER_INPUT", "content": "Round 5 part A"],
            ["type": "USER_INPUT", "content": "Round 5 part B"],
            ["type": "PLANNER_RESPONSE", "content": "Target answer 5"]
        ], conversationID: groupedID, home: dir)

        let resolved = try #require(await resolver.resolve(
            conversationID: groupedConv,
            selectedText: "Target answer 5",
            sessionTitle: "Grouped"
        ))
        #expect(resolved.prompt == "Round 5 part B")
        #expect(resolved.recentTurns.map(\.text) == [
            "Round 2 part A",
            "Round 2 part B",
            "Answer 2",
            "Round 3",
            "Answer 3",
            "Round 4",
            "Answer 4",
            "Round 5 part A",
            "Round 5 part B",
            "Target answer 5"
        ])
    }

    @Test("Outbox flush reconciles checked card IDs during captureSelection and concurrent refresh")
    @MainActor
    func outboxFlushReconcilesCheckedCardsAcrossCaptureAndConcurrentRefresh() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        var nextSelection = CapturedSelection(text: "First offline clip", bundleIdentifier: "test.capture", appName: "Fixture")
        let coord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: ClosureSelectionCapturer { nextSelection }
        )

        guard case .queuedOffline(let offlineID1) = await coord.captureSelection() else {
            Issue.record("Expected offline capture")
            return
        }
        #expect(coord.checkedCardIDs == Set([offlineID1]))

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let serverName = memoID == offlineID1 ? "memos/srv-flushed-during-capture" : "memos/srv-new-capture"
                let resp: [String: Any] = [
                    "name": serverName,
                    "content": obj["content"] as? String ?? "",
                    "createTime": MemosWireFormat.formatISO8601UTC(Date())
                ]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            return (404, Data())
        }
        coord.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        nextSelection = CapturedSelection(text: "Second online clip", bundleIdentifier: "test.capture", appName: "Fixture")
        let secondOutcome = await coord.captureSelection()
        #expect(secondOutcome == .saved(cardID: "srv-new-capture", sourceTitle: "Fixture"))
        #expect(coord.checkedCardIDs == Set(["srv-flushed-during-capture", "srv-new-capture"]))
        #expect(Set(coord.cards.map(\.id)) == Set(["srv-flushed-during-capture", "srv-new-capture"]))

        let concurrentDir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: concurrentDir) }
        let concurrentSuite = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: concurrentSuite) }

        let concurrentPaths = try StoragePaths(
            dataDirectoryURL: concurrentDir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: concurrentDir.appendingPathComponent("Config")
        )
        let gatedCapturer = GatedCapturer()
        let concurrentCoord = try AppCoordinator(
            paths: concurrentPaths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "Offline c1", bundleIdentifier: "test.capture", appName: "Fixture"))
        )
        guard case .queuedOffline(let c1) = await concurrentCoord.captureSelection() else {
            Issue.record("Expected offline c1")
            return
        }
        #expect(concurrentCoord.checkedCardIDs == Set([c1]))

        let flushGate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: concurrentSuite) { req, bodyData in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                if memoID == c1 {
                    let (status, _) = await flushGate.response()
                    let resp: [String: Any] = [
                        "name": "memos/s1",
                        "content": obj["content"] as? String ?? "",
                        "createTime": MemosWireFormat.formatISO8601UTC(Date())
                    ]
                    return (status, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
                }
                let resp: [String: Any] = [
                    "name": "memos/s2",
                    "content": obj["content"] as? String ?? "",
                    "createTime": MemosWireFormat.formatISO8601UTC(Date())
                ]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            if req.httpMethod == "GET", req.url?.path == "/api/memos" {
                let resp: [String: Any] = ["memos": []]
                return (200, (try? JSONSerialization.data(withJSONObject: resp)) ?? Data())
            }
            return (404, Data())
        }
        concurrentCoord.capturer = gatedCapturer
        concurrentCoord.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(concurrentSuite).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "fixture-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refreshTask = Task { await concurrentCoord.refresh() }
        await flushGate.waitForRequests(1)

        let captureTask = Task { await concurrentCoord.captureSelection() }
        await gatedCapturer.waitUntilStarted()

        await flushGate.release(0, status: 200)
        await refreshTask.value

        #expect(concurrentCoord.checkedCardIDs.contains("s1"))
        #expect(!concurrentCoord.checkedCardIDs.contains(c1))

        await gatedCapturer.finish()
        let captureResult = await captureTask.value
        #expect(captureResult == .saved(cardID: "s2", sourceTitle: "Fixture"))
        #expect(concurrentCoord.checkedCardIDs == Set(["s1", "s2"]))
        #expect(Set(concurrentCoord.cards.map(\.id)) == Set(["s1", "s2"]))
        #expect(Set(concurrentCoord.hotCache.loadCards().map(\.id)) == Set(["s1", "s2"]))
    }

    @Test("MemosWireFormat parses CRLF enriched memos identically to LF while sanitizing and splitting Markdown source links safely")
    func crlfMemoParsingAndSourceURLSanitization() throws {
        let now = try #require(MemosWireFormat.parseISO8601("2026-11-14T12:00:00Z"))
        let verbatim = "\r\n  line one with CRLF\r\n\r\nline two"
        let crlfContent = [
            "#rewind/ready #source/chatgpt",
            "",
            "> **Title:** CRLF 卡片标题",
            "> **Session:** 跨平台换行解析",
            "> **Context:** 验证回车符不会破坏元数据匹配或污染正文。",
            "> **Keywords:** CRLF, WireFormat, Swift",
            "> **Source:** [ChatGPT \\[fn\\](x)](https://chatgpt.com/c/123) · 2026-11-14T11:55:00Z",
            ""
        ].joined(separator: "\r\n") + "\r\n" + verbatim

        let parsed = try #require(MemosWireFormat.parseMemo(
            id: "memos/crlf-card",
            rawContent: crlfContent,
            createdAt: now,
            now: now
        ))
        #expect(parsed.id == "crlf-card")
        #expect(parsed.status == .ready)
        #expect(parsed.sourcePlatform == "chatgpt")
        #expect(parsed.title == "CRLF 卡片标题")
        #expect(parsed.sessionTopic == "跨平台换行解析")
        #expect(parsed.contextSummary == "验证回车符不会破坏元数据匹配或污染正文。")
        #expect(parsed.keywords == ["CRLF", "WireFormat", "Swift"])
        #expect(parsed.sourceTitle == "ChatGPT [fn](x)")
        #expect(parsed.sourceURL == "https://chatgpt.com/c/123")
        #expect(parsed.verbatimText == verbatim)

        let sourceLine = MemosWireFormat.formatSourceLine(
            sourceTitle: "Spec [v1](draft)",
            sourcePlatform: "claude",
            sourceURL: "https://claude.ai/chat/a (b)/c",
            capturedAt: now
        )
        #expect(sourceLine == "> **Source:** [Spec \\[v1\\](draft)](https://claude.ai/chat/a%20%28b%29/c) · 2026-11-14T12:00:00Z")
        let roundTripped = MemosWireFormat.parseSourceLine(String(sourceLine.dropFirst("> **Source:** ".count)))
        #expect(roundTripped.title == "Spec [v1](draft)")
        #expect(roundTripped.url == "https://claude.ai/chat/a%20%28b%29/c")

        let unencodedBracketURL = MemosWireFormat.parseSourceLine("[Label \\[ok\\](1)](https://example.com/path?[inner](val) · 2026-11-14T12:00:00Z")
        #expect(unencodedBracketURL.title == "Label [ok](1)")
        #expect(unencodedBracketURL.url == "https://example.com/path?[inner](val")
    }

    @Test("ConversationContextSlicer enforces 4,000-character total recentTurns budget while keeping anchor turn")
    func conversationContextSlicerEnforcesFourThousandCharBudgetKeepingAnchor() throws {
        var messages: [ConversationContextSlicer.Message] = []
        for round in 1...4 {
            messages.append(.init(role: .user, matchText: "U\(round)-" + String(repeating: "u", count: 760)))
            messages.append(.init(
                role: .assistant,
                matchText: round == 4
                    ? "ANCHOR-4-" + String(repeating: "a", count: 760)
                    : "A\(round)-" + String(repeating: "a", count: 760)
            ))
        }

        let sliced = try #require(ConversationContextSlicer.slice(
            selectedText: "ANCHOR-4-",
            messages: messages,
            anchor: .uniqueSubstring,
            sessionTitle: "Budget Session"
        ))
        let formattedLength = sliced.recentTurns
            .map { "\($0.role): \($0.text)" }
            .joined(separator: "\n")
            .count
        #expect(formattedLength <= ConversationContextSlicer.maxRecentTurnsCharacters)
        #expect(sliced.recentTurns.count < 8)
        #expect(sliced.recentTurns.count >= 4)
        #expect(sliced.recentTurns.first?.text.hasPrefix("U1-") == false)
        #expect(sliced.recentTurns.last?.text.hasPrefix("ANCHOR-4-") == true)
    }

    @Test("AppCoordinator resumes DSH handoff across launch, tolerates external worker lock, and prunes stale terminal failures")
    @MainActor
    func dshStartupRecoveryLockContentionAndTerminalFailurePruning() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let card = try #require(MemosWireFormat.parseMemo(
            id: "c1",
            rawContent: "#rewind/ready #source/macos\n\nSnippet",
            createdAt: Date()
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])

        let crashedDSHStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        let crashedCurrent = try crashedDSHStore.submit(prompt: "crashed", cardIDs: ["c1"], markSynthesized: false)
        try crashedDSHStore.saveReceipt(ConversationReceipt(requestId: crashedCurrent.requestId, state: .dispatching))
        _ = try ConversationSidecarWorker.acquireIfUnlocked(store: crashedDSHStore)

        let relaunched = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: CapturedSelection(text: "unused", bundleIdentifier: "test", appName: "Test")),
            dshReadinessCheck: { true }
        )
        #expect(relaunched.activeConversationHost == .dsh)
        #expect(relaunched.canEndUnconfirmedConversation)
        #expect(try crashedDSHStore.receipt(for: crashedCurrent.requestId)?.state == .unknown)
        relaunched.endUnconfirmedConversation()
        #expect(try crashedDSHStore.current() == nil)

        let antigravityStore = relaunched.handoffStore(for: .antigravity)
        let earlierNow = Date().addingTimeInterval(-10)
        let staleAntigravity = try antigravityStore.submit(prompt: "expired-ag", cardIDs: ["c1"], markSynthesized: false, now: earlierNow)
        try antigravityStore.saveReceipt(ConversationReceipt(requestId: staleAntigravity.requestId, state: .expired))

        let liveDSH = try crashedDSHStore.submit(prompt: "live-dsh", cardIDs: ["c1"], markSynthesized: false, now: Date())
        let heldWorker = try #require(try ConversationSidecarWorker.acquireIfUnlocked(store: crashedDSHStore))
        let expectedThreadID = UUID().uuidString.lowercased()

        let writerTask = Task.detached {
            try? await Task.sleep(for: .milliseconds(80))
            try? crashedDSHStore.saveReceipt(ConversationReceipt(
                requestId: liveDSH.requestId,
                state: .succeeded,
                conversationId: expectedThreadID
            ))
            _ = heldWorker
        }
        let outcome = await relaunched.launchChecked(in: .dsh, waitSeconds: 3)
        await writerTask.value

        #expect(outcome == .succeeded(ConversationReference(host: .dsh, id: expectedThreadID)))
        #expect(try antigravityStore.current() == nil)
        #expect(try crashedDSHStore.current() == nil)
    }

    @Test("MemosClient.deleteMemo handles 200, 404, 500, network failure, and invalid IDs")
    func memosClientDeleteMemoResponses() async throws {
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let client = MemosClient(session: makeMockSession())

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            guard req.httpMethod == "DELETE" else { return (405, Data()) }
            switch req.url?.path {
            case "/api/memos/rw-ok":
                return (200, Data("{}".utf8))
            case "/api/memos/rw-missing":
                return (404, Data("{\"message\":\"not found\"}".utf8))
            case "/api/memos/rw-err":
                return (500, Data("internal failure".utf8))
            case "/api/memos/rw-net":
                return (-1, Data())
            default:
                return (404, Data())
            }
        }

        #expect(try await client.deleteMemo(id: "memos/rw-ok", baseURL: baseURL, token: "tok-del") == true)
        #expect(try await client.deleteMemo(id: "rw-missing", baseURL: baseURL, token: "tok-del") == false)

        await #expect(throws: RewindError.httpError(statusCode: 500, body: "internal failure")) {
            _ = try await client.deleteMemo(id: "rw-err", baseURL: baseURL, token: "tok-del")
        }

        do {
            _ = try await client.deleteMemo(id: "rw-net", baseURL: baseURL, token: "tok-del")
            Issue.record("Expected networkFailure")
        } catch RewindError.networkFailure {
        } catch {
            Issue.record("Expected networkFailure, got \(error)")
        }

        await #expect(throws: RewindError.invalidClipID("../bad")) {
            _ = try await client.deleteMemo(id: "../bad", baseURL: baseURL, token: "tok-del")
        }

        let recorded = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recorded.count == 4)
        #expect(recorded[0].method == "DELETE")
        #expect(recorded[0].url.path == "/api/memos/rw-ok")
        #expect(recorded[0].authHeader == "Bearer tok-del")
    }

    @Test("OfflineOutbox.removeEntry and HotCache.removeCard return removal status without 72h pruning on removeCard")
    func outboxAndHotCacheRemoveReturnBooleans() throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let outbox = OfflineOutbox(fileURL: dir.appendingPathComponent("outbox.jsonl"))
        #expect(try outbox.removeEntry(clientClipId: "absent") == false)
        try outbox.enqueue(OutboxEntry(clientClipId: "c1", memoContent: "#rewind/pending\n\nbody", commentContent: nil))
        #expect(try outbox.removeEntry(clientClipId: "c1") == true)
        #expect(try outbox.removeEntry(clientClipId: "c1") == false)

        let cache = HotCache(fileURL: dir.appendingPathComponent("hot_cache.json"))
        #expect(try cache.removeCard(id: "absent") == false)
        let now = Date()
        let oldCard = RewindCard(
            id: "old-raw",
            rawContent: "#rewind/ready #source/macos\n\nold",
            status: .ready,
            sourcePlatform: "macos",
            sourceTitle: "macos",
            verbatimText: "old",
            createdAt: now.addingTimeInterval(-RewindCard.hotWindowSeconds - 120)
        )
        let freshCard = RewindCard(
            id: "fresh-raw",
            rawContent: "#rewind/ready #source/macos\n\nfresh",
            status: .ready,
            sourcePlatform: "macos",
            sourceTitle: "macos",
            verbatimText: "fresh",
            createdAt: now
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([oldCard, freshCard]).write(to: cache.fileURL)

        #expect(try cache.removeCard(id: "fresh-raw") == true)
        #expect(try cache.removeCard(id: "fresh-raw") == false)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let rawRemaining = try decoder.decode([RewindCard].self, from: Data(contentsOf: cache.fileURL))
        #expect(rawRemaining.map(\.id) == ["old-raw"])
    }

    @Test("AppCoordinator.archiveCards handles single, batch, isOfflinePending, partial failure, unconfigured blocking, and focus shifting")
    @MainActor
    func coordinatorArchiveCardsBatchPendingAndFocusShift() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let c1 = try #require(MemosWireFormat.parseMemo(id: "c1", rawContent: "#rewind/ready #source/macos\n\nCard 1", createdAt: now.addingTimeInterval(-10), now: now))
        let c2 = try #require(MemosWireFormat.parseMemo(id: "c2", rawContent: "#rewind/pending #source/macos\n\nCard 2", createdAt: now.addingTimeInterval(-20), now: now))
        let links = [SnippetLink(kind: .supports, targetID: "rw-1001", rationale: "Evidence")]
        let linked = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: "Card 3", capturedAt: now, title: "Cached", links: links
        )
        let c3 = try #require(MemosWireFormat.parseMemo(id: "c3", rawContent: linked, createdAt: now.addingTimeInterval(-30), now: now))
        let pendingRaw = "#rewind/pending #rewind/has-ctx #source/antigravity\n\nPending flush archive"
        let pendingCtx = CaptureContext(sessionTitle: "S", prompt: "P", recentTurns: [ConversationTurn(role: "User", text: "P")])
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(
                clientClipId: "c-pending",
                memoContent: pendingRaw,
                commentContent: pendingCtx.formattedCommentMarkdown(),
                createdAt: now
            )
        )
        let cPending = try #require(MemosWireFormat.parseMemo(id: "c-pending", rawContent: pendingRaw, createdAt: now, now: now, isOfflinePending: true))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([cPending, c1, c2, c3], now: now)

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let unconfiguredCoord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        unconfiguredCoord.focusedCardID = "c1"
        await unconfiguredCoord.archiveTargetCards()
        #expect(unconfiguredCoord.bannerMessage == L10n.banner(.archiveCardBlockedOfflineOrUnconfigured, in: .zhHans))
        #expect(unconfiguredCoord.isErrorBanner)
        #expect(unconfiguredCoord.cards.count == 4)

        let freshContent = "#rewind/ready #source/macos #color/blue #project/new-place\n\n> **Title:** Updated remotely\n> **Context:** Latest summary\n\nCard 1"
        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET" {
                let content: String
                switch path {
                case "/api/memos/c1": content = freshContent
                case "/api/memos/c2": content = c2.rawContent
                case "/api/memos/c3": content = linked.replacingOccurrences(of: "Cached", with: "Latest")
                case "/api/memos/srv-pending": content = pendingRaw
                default: return (404, Data())
                }
                let dto = MemoWireDTO(name: "memos/\(path.split(separator: "/").last!)", content: content)
                return (200, try! JSONEncoder().encode(dto))
            }
            if req.httpMethod == "POST" && path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let resp: [String: Any] = [
                    "name": "memos/srv-pending",
                    "content": obj["content"] as? String ?? "",
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: resp))
            }
            if req.httpMethod == "POST" && path == "/api/memos/srv-pending/comments" {
                return (200, Data("{\"name\":\"memos/srv-pending-ctx\",\"content\":\"ok\"}".utf8))
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/srv-pending" {
                return (204, Data())
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/c1" {
                return (204, Data())
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/c2" {
                return (500, Data("patch failed".utf8))
            }
            if req.httpMethod == "PATCH" && path == "/api/memos/c3" {
                return (204, Data())
            }
            return (404, Data())
        }

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-arch",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )

        coordinator.focusedCardID = "c1"
        coordinator.checkedCardIDs = ["c-pending"]
        await coordinator.archiveTargetCards()
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))
        #expect(!coordinator.isErrorBanner)
        #expect(coordinator.cards.map(\.id) == ["c1", "c2", "c3"])
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(coordinator.focusedCardID == "c1")

        let recordedAfterPending = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(recordedAfterPending.contains { $0.method == "POST" && $0.url.path == "/api/memos" })
        #expect(recordedAfterPending.contains { $0.method == "POST" && $0.url.path == "/api/memos/srv-pending/comments" })
        #expect(recordedAfterPending.contains { $0.method == "PATCH" && $0.url.path == "/api/memos/srv-pending" })

        coordinator.checkedCardIDs = ["c1", "c2"]
        coordinator.focusedCardID = "c1"
        await coordinator.archiveCards(ids: ["c2", "c1", "c1", "nonexistent"])
        #expect(coordinator.bannerMessage == L10n.banner(.partialArchiveClipsFailure(succeeded: 1, failed: 1), in: .zhHans))
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.cards.map(\.id) == ["c2", "c3"])
        #expect(coordinator.checkedCardIDs == Set(["c2"]))
        #expect(coordinator.focusedCardID == "c2")
        let patch = try #require(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).first {
            $0.method == "PATCH" && $0.url.path == "/api/memos/c1"
        })
        let payload = try #require(JSONSerialization.jsonObject(with: Data(patch.body.utf8)) as? [String: String])
        let expected = "#rewind/synthesized #source/macos #color/blue #project/new-place\n\n> **Title:** Updated remotely\n> **Context:** Latest summary\n\nCard 1"
        #expect(payload["content"]?.utf8.elementsEqual(expected.utf8) == true)

        coordinator.checkedCardIDs.removeAll()
        coordinator.focusedCardID = "c3"
        let loaded = try #require(MemosWireFormat.parseSnippetRecord(
            id: "c3", rawContent: linked, createdAt: c3.createdAt, dataOrigin: .remote
        ))
        #expect(loaded.links == links)
        let note = SnippetNote(id: "n3", author: "Reader", content: "Loaded note", createdAt: now)
        coordinator.cachedCardDetails["c3"] = CardDetail(notes: [note], isCompleteFromServer: true)
        coordinator.libraryRecords = [loaded.withConversationContext(pendingCtx)]
        await coordinator.markCardSynthesized(c3)
        let archived = try #require(coordinator.libraryRecords?.first { $0.id == "c3" })
        #expect(archived.status == .synthesized)
        #expect(archived.title == "Latest")
        #expect(archived.conversationContext == pendingCtx)
        #expect(archived.links == links)
        #expect(archived.notes == [note])
        coordinator.libraryScope = .archived
        #expect(coordinator.libraryProjection.visibleItems.first { $0.id == "c3" }?.links == links)
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))
        #expect(coordinator.cards.map(\.id) == ["c2"])
        #expect(coordinator.focusedCardID == "c2")
        #expect(coordinator.hotCache.loadCards(now: now).map(\.id) == ["c2"])
    }

    @Test("AppCoordinator.requestDeleteCards covers confirmation vs bypass, offline refusal, error handling, and adjacent focus shift")
    @MainActor
    func coordinatorRequestDeleteConfirmationExecutionAndRefusal() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let p1Raw = "#rewind/pending #source/macos\n\nPending 1"
        let p2Raw = "#rewind/pending #source/macos\n\nPending 2"
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(clientClipId: "p1", memoContent: p1Raw, commentContent: nil, createdAt: now))
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(OutboxEntry(clientClipId: "p2", memoContent: p2Raw, commentContent: nil, createdAt: now.addingTimeInterval(-5)))

        let p1 = try #require(MemosWireFormat.parseMemo(id: "p1", rawContent: p1Raw, createdAt: now, now: now, isOfflinePending: true))
        let p2 = try #require(MemosWireFormat.parseMemo(id: "p2", rawContent: p2Raw, createdAt: now.addingTimeInterval(-5), now: now, isOfflinePending: true))
        let s1 = try #require(MemosWireFormat.parseMemo(id: "s1", rawContent: "#rewind/ready #source/macos\n\nSynced 1", createdAt: now.addingTimeInterval(-10), now: now))
        let s2 = try #require(MemosWireFormat.parseMemo(id: "s2", rawContent: "#rewind/ready #source/macos\n\nSynced 2", createdAt: now.addingTimeInterval(-20), now: now))
        let s3 = try #require(MemosWireFormat.parseMemo(id: "s3", rawContent: "#rewind/ready #source/macos\n\nSynced 3", createdAt: now.addingTimeInterval(-30), now: now))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([p1, p2, s1, s2, s3], now: now)

        let offlineCoord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        offlineCoord.focusedCardID = "s1"
        await offlineCoord.requestDeleteTargetCards()
        #expect(offlineCoord.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["s1"], allOfflinePending: false))
        #expect(offlineCoord.cards.count == 5)
        offlineCoord.cancelDeleteConfirmation()
        #expect(offlineCoord.pendingDeleteConfirmation == nil)

        await offlineCoord.requestDeleteCards(ids: ["s1"], bypassConfirmation: true)
        #expect(offlineCoord.bannerMessage == L10n.banner(.deleteCardBlockedOfflineOrUnconfigured, in: .zhHans))
        #expect(offlineCoord.isErrorBanner)
        #expect(offlineCoord.cards.contains { $0.id == "s1" })
        #expect(offlineCoord.hotCache.loadCards(now: now).contains { $0.id == "s1" })

        await offlineCoord.requestDeleteCards(ids: ["p1", "p1", "ghost"])
        #expect(offlineCoord.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["p1"], allOfflinePending: true))
        await offlineCoord.confirmPendingDelete()
        #expect(offlineCoord.pendingDeleteConfirmation == nil)
        #expect(offlineCoord.bannerMessage == L10n.banner(.deletedClips(count: 1), in: .zhHans))
        #expect(!offlineCoord.isErrorBanner)
        #expect(!offlineCoord.cards.contains { $0.id == "p1" })
        #expect(!offlineCoord.outbox.loadEntries().contains { $0.clientClipId == "p1" })

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            guard req.httpMethod == "DELETE" else { return (405, Data()) }
            switch req.url?.path {
            case "/api/memos/p2":
                return (-1, Data())
            case "/api/memos/s1":
                return (200, Data("{}".utf8))
            case "/api/memos/s2":
                return (500, Data("db busy".utf8))
            case "/api/memos/s3":
                return (404, Data())
            default:
                return (404, Data())
            }
        }

        let qaMissingTokenCoord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        await qaMissingTokenCoord.requestDeleteCards(ids: ["p2"], bypassConfirmation: true)
        #expect(qaMissingTokenCoord.isErrorBanner)
        #expect(qaMissingTokenCoord.bannerMessage == L10n.banner(.rewindError(.missingCredentials), in: .zhHans))
        #expect(qaMissingTokenCoord.outbox.loadEntries().contains { $0.clientClipId == "p2" })

        let onlineCoord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-del",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        onlineCoord.checkedCardIDs = ["p2", "s2"]
        onlineCoord.focusedCardID = "p2"
        await onlineCoord.requestDeleteTargetCards(bypassConfirmation: true)
        #expect(onlineCoord.bannerMessage == L10n.banner(.partialDeleteClipsFailure(succeeded: 1, failed: 1), in: .zhHans))
        #expect(onlineCoord.isErrorBanner)
        #expect(onlineCoord.cards.map(\.id) == ["s1", "s2", "s3"])
        #expect(onlineCoord.checkedCardIDs == Set(["s2"]))
        #expect(onlineCoord.focusedCardID == "s1")
        #expect(onlineCoord.outbox.loadEntries().isEmpty)

        onlineCoord.checkedCardIDs.removeAll()
        onlineCoord.focusedCardID = "s1"
        await onlineCoord.requestDeleteCards(ids: ["s1"], bypassConfirmation: true)
        #expect(onlineCoord.focusedCardID == "s2")

        onlineCoord.focusedCardID = "s3"
        await onlineCoord.requestDeleteCards(ids: ["s3"], bypassConfirmation: true)
        #expect(onlineCoord.focusedCardID == "s2")
        #expect(onlineCoord.cards.map(\.id) == ["s2"])
        #expect(onlineCoord.hotCache.loadCards(now: now).map(\.id) == ["s2"])
    }

    @Test("Active conversation locks participating cards against archive and delete until cleared")
    @MainActor
    func activeConversationLocksCardsAcrossLifecycleAndRecovery() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-locks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let now = Date()
        let c1 = try #require(MemosWireFormat.parseMemo(id: "c1", rawContent: "#rewind/ready #source/macos\n\nLocked card", createdAt: now, now: now))
        let c2 = try #require(MemosWireFormat.parseMemo(id: "c2", rawContent: "#rewind/ready #source/macos\n\nFree card", createdAt: now.addingTimeInterval(-10), now: now))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([c1, c2], now: now)

        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "DELETE" && req.url?.path == "/api/memos/c2" {
                return (200, Data("{}".utf8))
            }
            return (500, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-lock",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        coordinator.onWakeHost = { host in
            guard host == .dsh else { return }
            let dshStore = coordinator.handoffStore(for: .dsh)
            if let worker = try? ConversationSidecarWorker.acquireIfUnlocked(store: dshStore) {
                try? worker.processPending { _ in (.unknown, nil) }
            }
        }
        coordinator.checkedCardIDs = ["c1"]
        #expect(await coordinator.launchChecked(in: .dsh, waitSeconds: 0) == .failed(state: .unknown))
        #expect(coordinator.isCardLocked("c1"))
        #expect(!coordinator.isCardLocked("c2"))

        await coordinator.requestDeleteCards(ids: ["c1"])
        #expect(coordinator.pendingDeleteConfirmation == nil)
        #expect(coordinator.bannerMessage == L10n.banner(.cardsLockedByActiveConversation, in: .zhHans))
        #expect(coordinator.isErrorBanner)

        await coordinator.archiveCards(ids: ["c1"])
        #expect(coordinator.bannerMessage == L10n.banner(.cardsLockedByActiveConversation, in: .zhHans))
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.cards.map(\.id) == ["c1", "c2"])

        let restored = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture")),
            dshReadinessCheck: { true }
        )
        #expect(restored.lockedConversationCardIDs == Set(["c1"]))

        await restored.requestDeleteCards(ids: ["c2"], bypassConfirmation: true)
        #expect(restored.cards.map(\.id) == ["c1"])

        restored.endUnconfirmedConversation()
        #expect(restored.lockedConversationCardIDs.isEmpty)
        #expect(!restored.isCardLocked("c1"))

        let store = restored.handoffStore(for: .dsh)
        let pending = try store.submit(prompt: "partial", cardIDs: ["c1", "c2"], markSynthesized: true)
        try store.recordArchivedCard("c2", requestId: pending.requestId)
        try store.saveReceipt(ConversationReceipt(requestId: pending.requestId, state: .succeeded, conversationId: UUID().uuidString))
        try store.removeRequest(pending.requestId)

        let partialRestored = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        #expect(partialRestored.lockedConversationCardIDs == Set(["c1"]))
        partialRestored.endUnarchivedConversation()
        #expect(partialRestored.lockedConversationCardIDs.isEmpty)
    }

    @Test("Local delete during concurrent refresh outbox flush prevents resurrection and deletes server copy")
    @MainActor
    func concurrentRefreshFlushVsDeletePreventsResurrection() async throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-core-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: MemosClient(session: makeMockSession()),
            capturer: StubCapturer(selection: CapturedSelection(text: "Race body", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected queuedOffline")
            return
        }

        let postGate = MemosResponseGate()
        let now = Date()
        let rawContent = coordinator.outbox.loadEntries()[0].memoContent
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST" && path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                if memoID == localID {
                    let (status, _) = await postGate.response()
                    let dto: [String: Any] = [
                        "name": "memos/srv-race-1",
                        "content": rawContent,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]
                    return (status, try! JSONSerialization.data(withJSONObject: dto))
                }
                let dto: [String: Any] = [
                    "name": "memos/srv-race-1",
                    "content": rawContent,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE" && path == "/api/memos/\(localID)" {
                return (404, Data())
            }
            if req.httpMethod == "DELETE" && path == "/api/memos/srv-race-1" {
                return (200, Data("{}".utf8))
            }
            if req.httpMethod == "GET" && path == "/api/memos" {
                let listPayload: [String: Any] = [
                    "memos": [[
                        "name": "memos/srv-race-1",
                        "content": rawContent,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]]
                ]
                return (200, try! JSONSerialization.data(withJSONObject: listPayload))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-race",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refreshTask = Task { await coordinator.refresh() }
        await postGate.waitForRequests(1)

        await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)

        await postGate.release(0, status: 200)
        await refreshTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.checkedCardIDs.isEmpty)

        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/api/memos/srv-race-1" })

        let nextOutcome = await coordinator.captureSelection()
        if case .saved(let newID, _) = nextOutcome {
            #expect(newID == "srv-race-1")
            #expect(coordinator.cards.map(\.id) == ["srv-race-1"])
        } else {
            Issue.record("Expected .saved on fresh capture after deletion, got \(nextOutcome)")
        }
    }

    @Test("Offline refresh and repository reads hide pending deletes recorded after startup")
    @MainActor
    func offlinePendingDeleteVisibility() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        let now = Date()
        let card = try #require(MemosWireFormat.parseMemo(
            id: "rw-offline", rawContent: "#rewind/ready #source/macos\n\nPending delete", createdAt: now, now: now
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card], now: now)
        let coordinator = try AppCoordinator(
            paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "fixture", appName: "Fixture"))
        )
        #expect(coordinator.cards.map(\.id) == [card.id])
        try PendingRemoteDeleteStore(paths: paths).record(card.id)
        let repository = coordinator.placeRepository()
        let snapshot = try await repository.fetchLibrarySnapshot()
        #expect(snapshot.snippets.isEmpty)
        #expect(snapshot.hotCards.isEmpty)
        await #expect(throws: RewindError.snippetNotFound(card.id)) {
            _ = try await repository.getSnippet(id: card.id)
        }
        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
    }

    @Test("A late create and an older DELETE response cannot clear another instance’s pending delete")
    func pendingDeleteSurvivesConcurrentRecord() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let store = PendingRemoteDeleteStore(paths: paths)
        let other = PendingRemoteDeleteStore(paths: paths)
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let client = MemosClient(session: makeMockSession())
        MockMemosURLProtocol.register(suiteID: suiteID) { request, _ in
            guard request.httpMethod == "DELETE" else { return (405, Data()) }
            // Another instance queues the same ID while the response is in flight.
            do { try other.record("rw-late") }
            catch { Issue.record(error) }
            return (200, Data("{}".utf8))
        }
        try await store.compensate(id: "rw-late", using: client, baseURL: baseURL, token: "test")
        #expect(try store.load() == ["rw-late"])
        try await store.drain(store.load(), using: client, baseURL: baseURL, token: "test")
        #expect(try store.load() == ["rw-late"])
    }

    @Test("Deleting provisional card while captureSelection awaits createClip deletes remote copy, avoids resurrection, and retries 500 failures across instances", arguments: [true, false])
    @MainActor
    func provisionalCardDeletedWhileCreateClipAwaitsPreventsResurrectionAndRetriesPendingDelete(restart: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let createGate = MemosResponseGate()
        let serverMemos = LockedBox<[String: String]>([:])
        let now = Date()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await createGate.response()
                serverMemos.withValue { $0["srv-prov-del"] = content }
                let dto: [String: Any] = [
                    "name": "memos/srv-prov-del",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                let id = String(path.dropFirst("/api/memos/".count))
                let existed = serverMemos.withValue { $0.removeValue(forKey: id) != nil }
                return (existed ? 200 : 404, Data("{}".utf8))
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let memos: [[String: Any]] = serverMemos.withValue { current in
                    current.map { id, content in
                        [
                            "name": "memos/\(id)",
                            "content": content,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ]
                    }
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["memos": memos]))
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-prov-del",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Provisional delete race body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await createGate.waitForRequests(1)
        #expect(coordinator.cards.count == 1)
        let provisionalID = coordinator.cards[0].id

        await coordinator.requestDeleteCards(ids: [provisionalID], bypassConfirmation: true)
        #expect(coordinator.cards.isEmpty)

        await createGate.release(0, status: 200)
        #expect(await captureTask.value == .failed(.emptySelection))
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.checkedCardIDs.isEmpty)
        #expect(coordinator.focusedCardID == nil)
        #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).contains {
            $0.method == "DELETE" && $0.url.path == "/api/memos/srv-prov-del"
        })

        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

        let dirRetry = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dirRetry) }
        let suiteRetry = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteRetry) }

        let pathsRetry = try StoragePaths(
            dataDirectoryURL: dirRetry.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dirRetry.appendingPathComponent("Config")
        )
        let gateRetry = MemosResponseGate()
        let retryState = LockedBox<(memos: [String: String], deleteAttempts: Int)>(([:], 0))

        MockMemosURLProtocol.register(suiteID: suiteRetry) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await gateRetry.response()
                retryState.withValue { $0.memos["srv-prov-500"] = content }
                let dto: [String: Any] = [
                    "name": "memos/srv-prov-500",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-prov-500" {
                let attempt = retryState.withValue { state -> Int in
                    state.deleteAttempts += 1
                    if state.deleteAttempts > 1 {
                        state.memos.removeValue(forKey: "srv-prov-500")
                    }
                    return state.deleteAttempts
                }
                if attempt == 1 {
                    return (500, Data("server busy".utf8))
                }
                return (200, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return (404, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let memos: [[String: Any]] = retryState.withValue { state in
                    state.memos.map { id, content in
                        [
                            "name": "memos/\(id)",
                            "content": content,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ]
                    }
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["memos": memos]))
            }
            return (404, Data())
        }

        let envRetry = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteRetry).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-prov-500",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let retryCoord1 = try AppCoordinator(
            paths: pathsRetry,
            environment: envRetry,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Provisional delete 500 retry",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        func makeReader() throws -> AppCoordinator {
            try AppCoordinator(
                paths: pathsRetry,
                environment: envRetry,
                memosClient: client,
                capturer: StubCapturer(selection: CapturedSelection(text: "Unused", bundleIdentifier: "test.capture", appName: "Fixture"))
            )
        }
        let existingReader = restart ? nil : try makeReader()
        let taskRetry = Task { await retryCoord1.captureSelection() }
        await gateRetry.waitForRequests(1)
        let provID2 = retryCoord1.cards[0].id
        await retryCoord1.requestDeleteCards(ids: [provID2], bypassConfirmation: true)
        await gateRetry.release(0, status: 200)
        #expect(await taskRetry.value == .failed(.emptySelection))

        let pendingDeletesURL = pathsRetry.dataDirectoryURL.appendingPathComponent("pending-remote-deletes.json")
        #expect(FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        let persistedPending = try JSONDecoder().decode([String].self, from: Data(contentsOf: pendingDeletesURL))
        #expect(persistedPending == ["srv-prov-500"])
        #expect(retryCoord1.cards.isEmpty)
        #expect(retryCoord1.hotCache.loadCards(now: now).isEmpty)
        #expect(retryCoord1.outbox.loadEntries().isEmpty)

        let reader = retryCoord1.placeRepository()
        let pendingSnapshot = try await reader.fetchLibrarySnapshot()
        #expect(pendingSnapshot.snippets.isEmpty)
        #expect(pendingSnapshot.hotCards.isEmpty)
        #expect(try PendingRemoteDeleteStore(paths: pathsRetry).load() == ["srv-prov-500"])

        let countBeforeRestart = MockMemosURLProtocol.recordedRequests(suiteID: suiteRetry).count
        let freshCoord = try existingReader ?? makeReader()
        #expect(freshCoord.cards.isEmpty)
        await freshCoord.refresh()

        let restartRequests = Array(MockMemosURLProtocol.recordedRequests(suiteID: suiteRetry).dropFirst(countBeforeRestart))
        try #require(restartRequests.count == 2)
        #expect(restartRequests[0].method == "DELETE")
        #expect(restartRequests[0].url.path == "/api/memos/srv-prov-500")
        #expect(restartRequests[1].method == "GET")
        #expect(restartRequests[1].url.path == "/api/memos")
        #expect(freshCoord.cards.isEmpty)
        #expect(freshCoord.hotCache.loadCards(now: now).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
    }

    @Test("Archiving a provisional card preserves context and verifies 409 replay without resurrecting the card", arguments: [409, 500], [false, true])
    @MainActor
    func provisionalCardArchivedWhileCaptureSelectionAwaitsPreservesContextAndDoesNotResurrectPending(captureStatus: Int, captureCompletesFirst: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let convID = "33333333-3333-3333-3333-333333333333"
        try writeTranscript([
            ["type": "USER_INPUT", "content": "Why preserve provisional context?"],
            ["type": "PLANNER_RESPONSE", "content": "Selected provisional answer"]
        ], conversationID: convID, home: dir)

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let captureGate = MemosResponseGate()
        let patchGate = MemosResponseGate()
        let postCounter = LockedBox(0)
        let stored = LockedBox<Data?>(nil)

        MockMemosURLProtocol.register(suiteID: suiteID) { req, body in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let currentPost = postCounter.withValue { count -> Int in
                    count += 1
                    return count
                }
                if currentPost == 1 {
                    let id = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                    let content = try! JSONDecoder().decode([String: String].self, from: body)["content"]
                    let memo = MemoWireDTO(name: "memos/\(id!)", content: content!, visibility: "PRIVATE")
                    stored.withValue { $0 = try! JSONEncoder().encode(memo) }
                    let (status, _) = await captureGate.response()
                    return (status, Data("{\"message\":\"status \(status)\"}".utf8))
                }
                return (409, Data("{\"message\":\"already exists\"}".utf8))
            }
            if req.httpMethod == "GET", path.hasPrefix("/api/memos/") {
                return stored.withValue { $0.map { (200, $0) } ?? (404, Data()) }
            }
            if req.httpMethod == "POST", path.hasSuffix("/comments") {
                return (200, Data("{\"name\":\"memos/ctx-comment\",\"content\":\"ok\"}".utf8))
            }
            if req.httpMethod == "PATCH", path.hasPrefix("/api/memos/") {
                let content = try! JSONDecoder().decode([String: String].self, from: body)["content"]!
                let id = path.split(separator: "/").last!
                let memo = MemoWireDTO(name: "memos/\(id)", content: content, visibility: "PRIVATE")
                stored.withValue { $0 = try! JSONEncoder().encode(memo) }
                _ = await patchGate.response()
                return (204, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                return (200, Data("{\"memos\":[]}".utf8))
            }
            return (404, Data())
        }

        let convURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(convID)"))
        let conv = try #require(AntigravityConversationID(webAreaURL: convURL))
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-prov-arch",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Selected provisional answer",
                bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
                appName: "Antigravity",
                windowTitle: "Archive Race Session",
                antigravityConversationID: conv
            )),
            antigravityContext: AntigravityCaptureContext(homeDirectory: dir)
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await captureGate.waitForRequests(1)
        #expect(coordinator.cards.count == 1)
        let provisionalID = coordinator.cards[0].id

        let archiveTask = Task { await coordinator.archiveCards(ids: [provisionalID]) }
        await patchGate.waitForRequests(1)
        if captureCompletesFirst {
            await captureGate.release(0, status: captureStatus)
            let expected: SelectionCaptureOutcome = captureStatus == 500
                ? .queuedOffline(cardID: provisionalID)
                : .saved(cardID: provisionalID, sourceTitle: "Archive Race Session")
            #expect(await captureTask.value == expected)
        }
        await patchGate.release(0, status: 204)
        await archiveTask.value
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards().isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))

        if !captureCompletesFirst {
            await captureGate.release(0, status: captureStatus)
            #expect(await captureTask.value == .saved(cardID: provisionalID, sourceTitle: "Archive Race Session"))
        }
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards().isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.bannerMessage == L10n.banner(.archivedClips(count: 1), in: .zhHans))
        #expect(!coordinator.isErrorBanner)

        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.contains {
            $0.method == "POST"
                && $0.url.path == "/api/memos/\(provisionalID)/comments"
                && $0.body.contains("<!-- rewind-context-v1 -->")
                && $0.body.contains("Why preserve provisional context?")
        })
        #expect(requests.contains {
            $0.method == "PATCH"
                && $0.url.path == "/api/memos/\(provisionalID)"
                && $0.body.contains("#rewind/synthesized")
        })
    }

    @Test("Outbox card archived mid-flush in refresh is neither deleted remotely nor resurrected")
    @MainActor
    func outboxCardArchivedMidFlushInRefreshIsNotDeletedOrResurrected() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Outbox mid-flush archive",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline")
            return
        }

        let flushGate = MemosResponseGate()
        let postCounter = LockedBox(0)
        let now = Date()
        let pending = try #require(coordinator.outbox.loadEntries().first)
        let memo = try JSONEncoder().encode(MemoWireDTO(name: "memos/srv-mid-arch", content: pending.memoContent))

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let idx = postCounter.withValue { count -> Int in
                    count += 1
                    return count
                }
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                if idx == 1 {
                    let (status, _) = await flushGate.response()
                    let resp: [String: Any] = [
                        "name": "memos/srv-mid-arch",
                        "content": content,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]
                    return (status, try! JSONSerialization.data(withJSONObject: resp))
                }
                let resp: [String: Any] = [
                    "name": "memos/srv-mid-arch",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: resp))
            }
            if req.httpMethod == "PATCH", path == "/api/memos/srv-mid-arch" {
                return (204, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos/srv-mid-arch" {
                return (200, memo)
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                return (200, Data("{\"memos\":[]}".utf8))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-mid-arch",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refreshTask = Task { await coordinator.refresh() }
        await flushGate.waitForRequests(1)

        await coordinator.archiveCards(ids: [localID])
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)

        await flushGate.release(0, status: 200)
        await refreshTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(!requests.contains { $0.method == "DELETE" })
        #expect(requests.contains { $0.method == "PATCH" && $0.url.path == "/api/memos/srv-mid-arch" })
    }

    @Test("Overlapping refresh calls both publish listHotClips without stalling on flushed outbox revision")
    @MainActor
    func overlappingRefreshesPublishListHotClipsWithoutStalling() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Overlap flush body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline")
            return
        }

        let flushGate = MemosResponseGate()
        let now = Date()
        let rawContent = coordinator.outbox.loadEntries()[0].memoContent

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let (status, _) = await flushGate.response()
                let resp: [String: Any] = [
                    "name": "memos/srv-overlap-1",
                    "content": rawContent,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: resp))
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let listPayload: [String: Any] = [
                    "memos": [
                        [
                            "name": "memos/srv-overlap-1",
                            "content": rawContent,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ],
                        [
                            "name": "memos/srv-remote-fresh",
                            "content": "#rewind/ready #source/web\n\nFresh remote clip",
                            "createTime": MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(5))
                        ]
                    ]
                ]
                return (200, try! JSONSerialization.data(withJSONObject: listPayload))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-overlap",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let refresh1 = Task { await coordinator.refresh() }
        await flushGate.waitForRequests(1)

        let refresh2 = Task { await coordinator.refresh() }
        await flushGate.waitForRequests(2)

        await flushGate.release(0, status: 200)
        await flushGate.release(1, status: 200)
        await refresh1.value
        await refresh2.value

        #expect(!coordinator.cards.contains { $0.id == localID })
        #expect(Set(coordinator.cards.map(\.id)) == Set(["srv-overlap-1", "srv-remote-fresh"]))
        #expect(Set(coordinator.hotCache.loadCards(now: now).map(\.id)) == Set(["srv-overlap-1", "srv-remote-fresh"]))
    }

    @Test("reconcileFlushedOutboxItems loops until stale deletions settle including mid-reconciliation deletes")
    @MainActor
    func reconcileFlushedOutboxItemsCatchesCardDeletedMidReconciliation() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let now = Date()
        let raw1 = "#rewind/pending #source/macos\n\nBatch flush 1"
        let raw2 = "#rewind/pending #source/macos\n\nBatch flush 2"
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(clientClipId: "c-mid-1", memoContent: raw1, commentContent: nil, createdAt: now)
        )
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(clientClipId: "c-mid-2", memoContent: raw2, commentContent: nil, createdAt: now.addingTimeInterval(-5))
        )

        let postGate = MemosResponseGate()
        let deleteGate = MemosResponseGate()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let memoID = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "memoId" })?.value ?? ""
                if memoID == "c-mid-1" {
                    let (status, _) = await postGate.response()
                    let dto: [String: Any] = [
                        "name": "memos/srv-mid-1",
                        "content": raw1,
                        "createTime": MemosWireFormat.formatISO8601UTC(now)
                    ]
                    return (status, try! JSONSerialization.data(withJSONObject: dto))
                }
                let dto: [String: Any] = [
                    "name": "memos/srv-mid-2",
                    "content": raw2,
                    "createTime": MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-5))
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-mid-1" {
                let (status, _) = await deleteGate.response()
                return (status, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-mid-2" {
                return (200, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return (404, Data())
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                return (200, Data("{\"memos\":[]}".utf8))
            }
            return (404, Data())
        }

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
                StoragePaths.memosTokenEnvironmentKey: "tok-mid-loop",
                StoragePaths.qaEnvironmentKey: "1"
            ],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "test", appName: "Test"))
        )

        let refreshTask = Task { await coordinator.refresh() }
        await postGate.waitForRequests(1)

        await coordinator.requestDeleteCards(ids: ["c-mid-1"], bypassConfirmation: true)
        await postGate.release(0, status: 200)

        await deleteGate.waitForRequests(1)
        await coordinator.requestDeleteCards(ids: ["c-mid-2"], bypassConfirmation: true)
        await deleteGate.release(0, status: 200)

        await refreshTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        let requests = MockMemosURLProtocol.recordedRequests(suiteID: suiteID)
        #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/api/memos/srv-mid-1" })
        #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/api/memos/srv-mid-2" })
    }

    @Test("pendingDeleteConfirmation clears on filters and check changes, remaps across flush, and clears when card disappears on refresh")
    @MainActor
    func pendingDeleteConfirmationClearsRemapsAndInvalidatesOnRefresh() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let now = Date()
        let p1Raw = "#rewind/pending #source/macos\n\nOffline pending clip"
        let p1 = try #require(MemosWireFormat.parseMemo(id: "p1", rawContent: p1Raw, createdAt: now, now: now, isOfflinePending: true))
        let s1 = try #require(MemosWireFormat.parseMemo(id: "s1", rawContent: "#rewind/ready #source/macos\n\nSynced ready clip", createdAt: now.addingTimeInterval(-10), now: now))
        try OfflineOutbox(fileURL: paths.outboxFileURL).enqueue(
            OutboxEntry(clientClipId: "p1", memoContent: p1Raw, commentContent: nil, createdAt: now)
        )
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([p1, s1], now: now)

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "test", appName: "Test"))
        )

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["p1"], allOfflinePending: true))
        coordinator.searchText = "Offline"
        #expect(coordinator.pendingDeleteConfirmation == nil)
        coordinator.searchText = ""

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation != nil)
        coordinator.statusFilter = .ready
        #expect(coordinator.pendingDeleteConfirmation == nil)
        coordinator.statusFilter = .all

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation != nil)
        coordinator.toggleCheck(for: "s1")
        #expect(coordinator.pendingDeleteConfirmation == nil)

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation != nil)
        coordinator.focusAndCheckCard(id: "s1")
        #expect(coordinator.pendingDeleteConfirmation == nil)

        await coordinator.requestDeleteCards(ids: ["p1"])
        #expect(coordinator.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["p1"], allOfflinePending: true))

        let listReturnsCard = LockedBox(false)
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let dto: [String: Any] = [
                    "name": "memos/srv-p1",
                    "content": p1Raw,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let shouldReturnOnlyS1 = listReturnsCard.withValue { $0 }
                if shouldReturnOnlyS1 {
                    let payload: [String: Any] = [
                        "memos": [[
                            "name": "memos/s1",
                            "content": s1.rawContent,
                            "createTime": MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-10))
                        ]]
                    ]
                    return (200, try! JSONSerialization.data(withJSONObject: payload))
                }
                return (503, Data("temporary list failure".utf8))
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-confirm",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        await coordinator.refresh()
        #expect(coordinator.pendingDeleteConfirmation == PendingDeleteConfirmation(cardIDs: ["srv-p1"], allOfflinePending: false))

        listReturnsCard.withValue { $0 = true }
        await coordinator.refresh()
        #expect(coordinator.pendingDeleteConfirmation == nil)
    }

    @Test("Cancelling a Task running requestDeleteCards on a pending outbox card preserves the outbox entry")
    @MainActor
    func cancellingRequestDeleteCardsOnPendingOutboxCardPreservesOutbox() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let coordinator = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Cancel delete outbox clip",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )
        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline")
            return
        }

        let deleteGate = MemosResponseGate()
        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            if req.httpMethod == "DELETE", req.url?.path == "/api/memos/\(localID)" {
                return await deleteGate.response()
            }
            return (404, Data())
        }

        coordinator.environment = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-cancel",
            StoragePaths.qaEnvironmentKey: "1"
        ]

        let deleteTask = Task {
            await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        }
        await deleteGate.waitForRequests(1)
        deleteTask.cancel()
        await deleteGate.release(0, status: -1)
        await deleteTask.value

        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [localID])
        #expect(coordinator.cards.map(\.id) == [localID])
        #expect(coordinator.hotCache.loadCards().map(\.id) == [localID])
        #expect(!coordinator.isMutatingCards)
    }

    @Test("B1: Fast provisional delete racing failing capture clears late outbox/hotCache/notes on success and preserves outbox on failure", arguments: [true, false])
    @MainActor
    func provisionalDeleteRacingFailingCaptureHandlesSuccessAndFailure(deleteSucceeds: Bool) async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let createGate = MemosResponseGate()
        let deleteGate = MemosResponseGate()
        let now = Date()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, _ in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                return await createGate.response()
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return await deleteGate.response()
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-b1-fail",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "B1 failing provisional capture body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await createGate.waitForRequests(1)
        #expect(coordinator.cards.count == 1)
        let provisionalID = coordinator.cards[0].id
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).map(\.id) == [provisionalID])

        let notesStore = LocalNotesStore(fileURL: paths.localNotesFileURL)
        try notesStore.appendNote(SnippetNote(id: "note-b1", author: "user", content: "local note", createdAt: now), for: provisionalID)

        var heldNotesLockFD: Int32 = -1
        func releaseNotesLock() {
            if heldNotesLockFD >= 0 {
                _ = flock(heldNotesLockFD, LOCK_UN)
                close(heldNotesLockFD)
                heldNotesLockFD = -1
            }
        }
        defer { releaseNotesLock() }

        if deleteSucceeds {
            let lockPath = paths.localNotesFileURL.appendingPathExtension("lock").path
            heldNotesLockFD = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            #expect(heldNotesLockFD >= 0)
            #expect(flock(heldNotesLockFD, LOCK_EX) == 0)
        }

        let deleteTask = Task {
            await coordinator.requestDeleteCards(ids: [provisionalID], bypassConfirmation: true)
        }
        // Fast provisional delete must reach DELETE immediately without waiting for createGate.
        await deleteGate.waitForRequests(1)

        if deleteSucceeds {
            // Release DELETE so finalizePendingDeletion runs outbox.removeEntry + hotCache.removeCard,
            // then deterministically pauses on local-notes.json.lock BEFORE returning to @MainActor.
            await deleteGate.release(0, status: 404)
            let deadline = ContinuousClock.now + .seconds(5)
            while !coordinator.hotCache.loadCards(now: now).isEmpty && ContinuousClock.now < deadline {
                await Task.yield()
            }
            #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

            // Now fail capture POST so captureSelection's catch re-enqueues into outbox AFTER outbox.removeEntry ran.
            await createGate.release(0, status: -1)
            #expect(await captureTask.value == .queuedOffline(cardID: provisionalID))
            #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [provisionalID])

            // Unblock deleteSnippet so requestDeleteCards completes on @MainActor.
            releaseNotesLock()
            await deleteTask.value

            #expect(coordinator.outbox.loadEntries().isEmpty)
            #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
            #expect(notesStore.loadNotes(for: provisionalID).isEmpty)
            #expect(coordinator.cards.isEmpty)
            #expect(coordinator.deletedClipIDs.contains(provisionalID))

            let restarted = try AppCoordinator(
                paths: paths,
                environment: env,
                memosClient: client,
                capturer: StubCapturer(selection: CapturedSelection(text: "", bundleIdentifier: "test", appName: "Fixture"))
            )
            #expect(restarted.cards.isEmpty)
            #expect(restarted.outbox.loadEntries().isEmpty)
        } else {
            // Fail capture POST while deleteSnippet is in flight, then fail deleteSnippet with HTTP 500.
            await createGate.release(0, status: -1)
            #expect(await captureTask.value == .queuedOffline(cardID: provisionalID))
            #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [provisionalID])

            await deleteGate.release(0, status: 500, data: Data("db error".utf8))
            await deleteTask.value

            #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [provisionalID])
            #expect(coordinator.cards.map(\.id) == [provisionalID])
            #expect(!coordinator.deletedClipIDs.contains(provisionalID))
        }
    }

    @Test("B1: Fast provisional delete racing succeeding capture with canonical server ID cleans up local and remote state without resurrection")
    @MainActor
    func provisionalDeleteRacingSucceedingCaptureCleansUpRemoteAndLocalWithoutResurrection() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let createGate = MemosResponseGate()
        let deleteGate = MemosResponseGate()
        let serverMemos = LockedBox<[String: String]>([:])
        let now = Date()

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await createGate.response()
                if (200..<300).contains(status) {
                    serverMemos.withValue { $0["srv-b1-ok"] = content }
                }
                let dto: [String: Any] = [
                    "name": "memos/srv-b1-ok",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "DELETE", path == "/api/memos/srv-b1-ok" {
                let existed = serverMemos.withValue { $0.removeValue(forKey: "srv-b1-ok") != nil }
                return (existed ? 200 : 404, Data("{}".utf8))
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                return await deleteGate.response()
            }
            if req.httpMethod == "GET", path == "/api/memos" {
                let memos: [[String: Any]] = serverMemos.withValue { current in
                    current.map { id, content in
                        [
                            "name": "memos/\(id)",
                            "content": content,
                            "createTime": MemosWireFormat.formatISO8601UTC(now)
                        ]
                    }
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["memos": memos]))
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-b1-ok",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "B1 succeeding capture body",
                bundleIdentifier: "test.capture",
                appName: "Fixture"
            ))
        )

        let captureTask = Task { await coordinator.captureSelection() }
        await createGate.waitForRequests(1)
        let provisionalID = try #require(coordinator.cards.first?.id)

        let deleteTask = Task {
            await coordinator.requestDeleteCards(ids: [provisionalID], bypassConfirmation: true)
        }
        await deleteGate.waitForRequests(1)

        // Capture succeeds and remaps provisionalID -> srv-b1-ok WHILE deleteSnippet is still suspended!
        await createGate.release(0, status: 200)
        #expect(await captureTask.value == .saved(cardID: "srv-b1-ok", sourceTitle: "Fixture"))
        #expect(coordinator.cards.map(\.id) == ["srv-b1-ok"])

        // Initial DELETE for provisionalID returns 404; requestDeleteCards must still clean up srv-b1-ok locally and remotely.
        await deleteGate.release(0, status: 404)
        await deleteTask.value

        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.deletedClipIDs.contains(provisionalID))
        #expect(coordinator.deletedClipIDs.contains("srv-b1-ok"))
        #expect(serverMemos.withValue { $0.isEmpty })
        #expect(MockMemosURLProtocol.recordedRequests(suiteID: suiteID).contains {
            $0.method == "DELETE" && $0.url.path == "/api/memos/srv-b1-ok"
        })

        await coordinator.refresh()
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)
    }

    @Test("B2: Memo 200 followed by context-comment network failure records remoteMemoID, blocks offline delete, and deletes canonical remote ID online")
    @MainActor
    func memoCreatedThenContextCommentFailsBlocksOfflineDeleteAndTargetsCanonicalRemoteID() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)
        let now = Date()

        // 1) Verify backwards-compatible Codable decoding of legacy JSONL outbox entries without remoteMemoID.
        let legacyJSON = ##"{"clientClipId":"rw-legacy-b2","memoContent":"#rewind/pending #source/macos\n\nLegacy body","createdAt":"2026-11-11T00:00:00Z"}"##
        try AtomicFile.writeUTF8(legacyJSON + "\n", to: paths.outboxFileURL, permissions: 0o600)
        let legacyEntries = OfflineOutbox(fileURL: paths.outboxFileURL).loadEntries()
        #expect(legacyEntries.count == 1)
        #expect(legacyEntries[0].clientClipId == "rw-legacy-b2")
        #expect(legacyEntries[0].remoteMemoID == nil)
        #expect(!legacyEntries[0].remoteMemoCreated)
        _ = try OfflineOutbox(fileURL: paths.outboxFileURL).removeEntry(clientClipId: "rw-legacy-b2")

        // 2) Capture with context: POST /api/memos returns 200 with canonical server ID "srv-b2-ctx",
        //    then POST /api/memos/srv-b2-ctx/comments fails with a network error.
        let isOffline = LockedBox(false)
        let serverMemos = LockedBox<[String: String]>([:])
        let deletedPaths = LockedBox<[String]>([])

        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            if req.httpMethod == "POST", path == "/api/memos" {
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let serverID = content.contains("Flush context body") ? "srv-b2-flush" : "srv-b2-ctx"
                serverMemos.withValue { $0[serverID] = content }
                let dto: [String: Any] = [
                    "name": "memos/\(serverID)",
                    "content": content,
                    "createTime": MemosWireFormat.formatISO8601UTC(now)
                ]
                return (200, try! JSONSerialization.data(withJSONObject: dto))
            }
            if req.httpMethod == "POST", path.hasSuffix("/comments") {
                return (-1, Data())
            }
            if req.httpMethod == "DELETE", path.hasPrefix("/api/memos/") {
                if isOffline.withValue({ $0 }) {
                    return (-1, Data())
                }
                deletedPaths.withValue { $0.append(path) }
                let id = String(path.dropFirst("/api/memos/".count))
                let existed = serverMemos.withValue { $0.removeValue(forKey: id) != nil }
                return (existed ? 200 : 404, Data("{}".utf8))
            }
            return (404, Data())
        }

        let selectedText = "Memo created before context comment failure."
        let snapshot = NativeConversationSnapshot(entries: [
            .message(.init(role: .user, renderedText: "Explain B2 partial capture.")),
            .message(.init(role: .assistant, renderedText: selectedText))
        ])
        let selection = CapturedSelection(
            text: selectedText,
            bundleIdentifier: "com.openai.chat",
            appName: "ChatGPT",
            nativeChat: NativeChatCapture(
                host: .chatGPT,
                title: "B2 Thread",
                backlink: URL(string: "https://chatgpt.com/c/b2-thread"),
                snapshot: snapshot
            ),
            capturedAt: now
        )
        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-b2",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: selection)
        )

        guard case .queuedOffline(let localID) = await coordinator.captureSelection() else {
            Issue.record("Expected .queuedOffline when context comment POST fails")
            return
        }
        let queued = try #require(coordinator.outbox.loadEntries().first { $0.clientClipId == localID })
        #expect(queued.remoteMemoCreated)
        #expect(queued.remoteMemoID == "srv-b2-ctx")
        #expect(serverMemos.withValue { $0["srv-b2-ctx"] != nil })

        // Offline delete MUST be rejected and preserve the outbox entry + card.
        isOffline.withValue { $0 = true }
        await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [localID])
        #expect(coordinator.cards.map(\.id) == [localID])
        #expect(!coordinator.deletedClipIDs.contains(localID))
        #expect(serverMemos.withValue { $0["srv-b2-ctx"] != nil })

        // Direct SnippetRepository.deleteSnippet must also reject offline delete.
        let repo = SnippetRepository(paths: paths, environment: env, client: client)
        await #expect(throws: RewindError.self) {
            _ = try await repo.deleteSnippet(id: localID)
        }
        #expect(coordinator.outbox.loadEntries().map(\.clientClipId) == [localID])

        // Once online, delete must target canonical remoteMemoID "srv-b2-ctx" and clear local state.
        isOffline.withValue { $0 = false }
        await coordinator.requestDeleteCards(ids: [localID], bypassConfirmation: true)
        #expect(deletedPaths.withValue { $0 == ["/api/memos/srv-b2-ctx"] })
        #expect(serverMemos.withValue { $0["srv-b2-ctx"] == nil })
        #expect(coordinator.outbox.loadEntries().isEmpty)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.hotCache.loadCards(now: now).isEmpty)

        // 3) Verify OfflineOutbox.flush persists remoteMemoID when POST /api/memos returns 200 and comment POST fails.
        let flushID = "rw-b2-flush-local"
        let flushEntry = OutboxEntry(
            clientClipId: flushID,
            memoContent: "#rewind/pending #source/chatgpt #rewind/has-ctx\n\nFlush context body",
            commentContent: "<!-- rewind-context-v1 -->\nPrompt: Q",
            createdAt: now
        )
        try coordinator.outbox.enqueue(flushEntry)
        let baseURL = try #require(URL(string: "https://\(suiteID).mock.memos.local"))
        let (flushed, remaining) = try await coordinator.outbox.flush(using: client, baseURL: baseURL, token: "tok-b2")
        #expect(flushed.isEmpty)
        let persistedFlush = try #require(remaining.first { $0.clientClipId == flushID })
        #expect(persistedFlush.remoteMemoCreated)
        #expect(persistedFlush.remoteMemoID == "srv-b2-flush")

        isOffline.withValue { $0 = true }
        await #expect(throws: RewindError.self) {
            _ = try await repo.deleteSnippet(id: flushID)
        }
        #expect(coordinator.outbox.loadEntries().contains { $0.clientClipId == flushID })

        isOffline.withValue { $0 = false }
        let deleted = try await repo.deleteSnippet(id: flushID)
        #expect(deleted == SnippetDeletionResult(id: flushID, deleted: true, disposition: .remoteAndLocal))
        #expect(deletedPaths.withValue { $0.contains("/api/memos/srv-b2-flush") })
        #expect(coordinator.outbox.loadEntries().isEmpty)
    }

    @Test("AppCoordinator.createPlace persists online #rewind/place, updates places and places_cache.json, and fails offline")
    @MainActor
    func coordinatorCreatePlaceOnlineAndOffline() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let stored = LockedBox<[String: MemoWireDTO]>([:])
        let nowISO = MemosWireFormat.formatISO8601UTC(Date())
        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            let path = req.url?.path ?? ""
            let comps = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            if req.httpMethod == "POST", path == "/api/memos" {
                let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "pl-p-x"
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let dto = MemoWireDTO(name: "memos/\(memoID)", content: content, createTime: nowISO)
                stored.withValue { $0[memoID] = dto }
                return (200, try! JSONEncoder().encode(dto))
            }
            return (404, Data())
        }

        let onlineEnv = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-place-create",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(
            paths: paths,
            environment: onlineEnv,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "x", bundleIdentifier: "t", appName: "T"))
        )

        let created = try await coord.createPlace(
            kind: .project,
            title: "著作权论文",
            aliases: ["论文01", "copyright"],
            externalRef: "~/Writing/copyright-paper"
        )
        #expect(created.ref.kind == .project)
        #expect(created.ref.slug.rawValue == "zhu-zuo-quan-lun-wen")
        #expect(created.title == "著作权论文")
        #expect(created.aliases == ["论文01", "copyright"])
        #expect(created.externalRef == "~/Writing/copyright-paper")
        #expect(coord.places.contains(created))
        #expect(PlacesCache(fileURL: paths.placesCacheFileURL).load().contains(created))
        #expect(stored.withValue { $0[created.ref.memoID] != nil })

        // Offline/unconfigured coordinator fails cleanly without mutating places.
        let offlineCoord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(text: "x", bundleIdentifier: "t", appName: "T"))
        )
        await #expect(throws: RewindError.missingCredentials) {
            _ = try await offlineCoord.createPlace(title: "Offline Project")
        }
    }

    @Test("hydrateLibraryCacheIfNeeded loads local library_cache.json instantly and non-empty searchText queries >72h and archived clips")
    @MainActor
    func hydrateLibraryCacheAndFullHistorySearch() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let baseURL = try #require(URL(string: "https://cache-search.mock.local"))
        let token = "tok-cache-search"
        let now = Date()
        let oldDate = now.addingTimeInterval(-10 * 24 * 3600)

        let projectRef = try #require(PlaceRef(tag: "project/paper-02"))
        let place = PlaceRecord(ref: projectRef, title: "身体预设", aliases: ["embodiment", "论文02"])
        let hotCard = try #require(MemosWireFormat.parseMemo(
            id: "rw-hot-recent",
            rawContent: "#rewind/ready #source/chatgpt\n\n> **Title:** Recent Swift Actor\n\nRecent body",
            createdAt: now
        ))
        let oldRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: "rw-old-10d",
            rawContent: "#rewind/ready #source/chatgpt #project/paper-02\n\n> **Title:** Ancient Phenomenology\n> **Session:** Old Paper Session\n\nMerleau-Ponty perception note",
            createdAt: oldDate,
            dataOrigin: .remote
        ))
        let archivedRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: "rw-archived-old",
            rawContent: "#rewind/synthesized #source/antigravity #project/paper-02\n\n> **Title:** Archived Synthesis\n\nUniqueArchivedKeyword verbatim",
            createdAt: oldDate.addingTimeInterval(-3600),
            dataOrigin: .remote
        ))

        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([hotCard])
        try LibraryCache(fileURL: paths.libraryCacheFileURL).save(
            snippets: [oldRecord, archivedRecord],
            places: [place],
            baseURL: baseURL,
            token: token,
            syncedAt: now
        )

        let env = [
            StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: token,
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(
            paths: paths,
            environment: env,
            capturer: StubCapturer(selection: CapturedSelection(text: "x", bundleIdentifier: "t", appName: "T"))
        )
        #expect(coord.libraryRecords == nil)
        coord.hydrateLibraryCacheIfNeeded()
        #expect(coord.libraryRecords?.count == 2)
        #expect(coord.places == [place])

        // Default .hot without search only shows 72h hot cards.
        #expect(coord.hudSection == .hot)
        #expect(coord.filteredCards.map(\.id) == ["rw-hot-recent"])

        // .allHistory shows hot + >72h + archived.
        coord.hudSection = .allHistory
        #expect(Set(coord.filteredCards.map(\.id)) == Set(["rw-hot-recent", "rw-old-10d", "rw-archived-old"]))

        // Back in .hot, non-empty searchText searches across ALL library records including >72h, archived, and place aliases.
        coord.hudSection = .hot
        coord.searchText = "Merleau-Ponty"
        #expect(coord.filteredCards.map(\.id) == ["rw-old-10d"])

        coord.searchText = "UniqueArchivedKeyword"
        #expect(coord.filteredCards.map(\.id) == ["rw-archived-old"])

        coord.searchText = "embodiment"
        #expect(Set(coord.filteredCards.map(\.id)) == Set(["rw-old-10d", "rw-archived-old"]))
    }

    @Test("captureSelection(optimisticRemoteSync: true) returns immediately after durable outbox write and flushes idempotently in background")
    @MainActor
    func optimisticFastCapturePersistsOutboxAndSyncsInBackground() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MockMemosURLProtocol.unregister(suiteID: suiteID) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let client = MemosClient(session: session)

        let gate = MemosResponseGate()
        let receivedMemoIDs = LockedBox<[String]>([])
        let nowISO = MemosWireFormat.formatISO8601UTC(Date())
        MockMemosURLProtocol.register(suiteID: suiteID) { req, bodyData in
            if req.httpMethod == "POST", req.url?.path == "/api/memos" {
                let comps = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
                let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "srv-opt"
                receivedMemoIDs.withValue { $0.append(memoID) }
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let content = obj["content"] as? String ?? ""
                let (status, _) = await gate.response()
                let dto: [String: Any] = [
                    "name": "memos/\(memoID)",
                    "content": content,
                    "createTime": nowISO
                ]
                return (status, try! JSONSerialization.data(withJSONObject: dto))
            }
            return (404, Data())
        }

        let env = [
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).mock.memos.local",
            StoragePaths.memosTokenEnvironmentKey: "tok-opt-fast",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(
            paths: paths,
            environment: env,
            memosClient: client,
            capturer: StubCapturer(selection: CapturedSelection(
                text: "Optimistic fast popup selection",
                bundleIdentifier: "com.openai.codex",
                appName: "ChatGPT"
            ))
        )

        // Returns immediately while remote POST is still blocked by `gate`!
        let outcome = await coord.captureSelection(optimisticRemoteSync: true)
        guard case .queuedOffline(let localID) = outcome else {
            Issue.record("Expected immediate .queuedOffline outcome, got \(outcome)")
            return
        }
        #expect(coord.cards.first?.id == localID)
        #expect(coord.cards.first?.isOfflinePending == true)
        #expect(coord.outbox.loadEntries().map(\.clientClipId) == [localID])
        #expect(coord.hotCache.loadCards().contains(where: { $0.id == localID }))

        // Background task reaches the server with the exact idempotent clientClipId.
        await gate.waitForRequests(1)
        #expect(receivedMemoIDs.withValue { $0 } == [localID])

        // Release server response -> background flush completes, drains outbox, and clears isOfflinePending.
        await gate.release(0, status: 200)
        for _ in 0..<100 where coord.outbox.loadEntries().isEmpty == false || coord.cards.first?.isOfflinePending == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coord.outbox.loadEntries().isEmpty)
        #expect(coord.cards.first?.id == localID)
        #expect(coord.cards.first?.isOfflinePending == false)
        #expect(coord.checkedCardIDs.contains(localID))
    }

}

private struct ClosureSelectionCapturer: SelectionCapturing {
    let provider: @MainActor @Sendable () -> CapturedSelection
    func captureFrontmostSelection() async throws -> CapturedSelection {
        await provider()
    }
}

private final class DSHDeliveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var prompts: [String] { lock.withLock { values } }
    func record(_ prompt: String) { lock.withLock { values.append(prompt) } }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&value) }
    }
}
