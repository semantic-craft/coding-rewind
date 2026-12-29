// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

let testRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private struct MockMemosProtocolBox<T>: @unchecked Sendable {
    let value: T
}

final class MockMemosURLProtocol: URLProtocol {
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

actor MemosResponseGate {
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

struct StubCapturer: SelectionCapturing {
    let selection: CapturedSelection
    func captureFrontmostSelection() async throws -> CapturedSelection { selection }
}

actor GatedCapturer: SelectionCapturing {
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

actor OriginalMemosFixture {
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

struct ClosureSelectionCapturer: SelectionCapturing {
    let provider: @MainActor @Sendable () -> CapturedSelection
    func captureFrontmostSelection() async throws -> CapturedSelection {
        await provider()
    }
}

final class DSHDeliveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var prompts: [String] { lock.withLock { values } }
    func record(_ prompt: String) { lock.withLock { values.append(prompt) } }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&value) }
    }
}

@Suite("CodingRewindCore Memos Wire, Outbox & Plugin Suite")
struct CodingRewindCoreTests {

    func makeIsolatedDir() throws -> URL {
        let dir = testRepositoryRoot.appendingPathComponent(".test-data", isDirectory: true)
            .appendingPathComponent("coding-rewind-core-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockMemosURLProtocol.self]
        return URLSession(configuration: cfg)
    }
}
