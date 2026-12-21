// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Foundation
import os
import Testing

private final class Slice2URLProtocol: URLProtocol {
    typealias Handler = @Sendable (URL) -> Data
    static let handlers = OSAllocatedUnfairLock(initialState: [String: Handler]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handle = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: nil
        )!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: handle(url))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct Slice2Page: Encodable {
    let memos: [MemoWireDTO]
    let nextPageToken: String
}

private struct Slice2Capturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        CapturedSelection(text: "fixture", bundleIdentifier: "example", appName: "Fixture")
    }
}

struct BackendConsolidationSlice2Tests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func fixture(_ handle: @escaping Slice2URLProtocol.Handler) -> (URL, MemosClient) {
        let host = "\(UUID().uuidString.lowercased()).slice2.test"
        Slice2URLProtocol.handlers.withLock { $0[host] = handle }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Slice2URLProtocol.self]
        return (URL(string: "https://\(host)")!, MemosClient(session: URLSession(configuration: configuration)))
    }

    private func cleanup(_ url: URL) {
        Slice2URLProtocol.handlers.withLock { $0[url.host!] = nil }
    }

    private func paths() throws -> StoragePaths {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-slice2-\(UUID().uuidString)", isDirectory: true)
        return try StoragePaths(dataDirectoryURL: root, antigravityConfigDirectoryURL: root)
    }

    private func environment(_ url: URL) -> [String: String] {
        [
            StoragePaths.qaEnvironmentKey: "1",
            StoragePaths.memosURLEnvironmentKey: url.absoluteString,
            StoragePaths.memosTokenEnvironmentKey: "fixture"
        ]
    }

    private func memo(_ id: String, _ raw: String, _ date: Date) -> MemoWireDTO {
        MemoWireDTO(name: "memos/\(id)", content: raw, createTime: ISO8601DateFormatter().string(from: date))
    }

    @Test @MainActor
    func captureResponsePreservesAnotherWritersPendingDelete() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/w2a-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(dataDirectoryURL: root)
        let otherWriter = PendingRemoteDeleteStore(paths: paths)
        let (url, client) = fixture { url in
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "memoId" }?.value ?? "saved"
            do {
                try otherWriter.record(id)
                return try JSONEncoder().encode(MemoWireDTO(
                    name: "memos/\(id)", content: "#rewind/ready #source/macos\n\nfixture"
                ))
            } catch {
                Issue.record(error)
                return Data()
            }
        }
        defer { cleanup(url) }
        let coordinator = try AppCoordinator(
            paths: paths, environment: environment(url), memosClient: client, capturer: Slice2Capturer()
        )
        guard case .saved(let id, _) = await coordinator.captureSelection() else {
            Issue.record("Expected a successful capture")
            return
        }
        #expect(try otherWriter.load().contains(id))
    }

    @Test @MainActor
    func placeWorkspaceScansMemosOnce() async throws {
        let ref = try #require(PlaceRef(tag: "project/swift"))
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let paths = try paths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectoryURL) }
        let memo = memo("clip", "#rewind/ready #source/macos #project/swift\n\nOriginal", Date())
        let payload = try JSONEncoder().encode(["memos": [memo]])
        let (url, client) = fixture { url in
            if url.path == "/api/memos" {
                requests.withLock { $0 += 1 }
                return payload
            }
            return Data(#"{"memos":[]}"#.utf8)
        }
        defer { cleanup(url) }
        let coordinator = try AppCoordinator(
            paths: paths, environment: environment(url), memosClient: client,
            capturer: Slice2Capturer(), language: .en
        )
        coordinator.libraryScope = .place(ref)
        await coordinator.refreshLibraryWorkspace()
        #expect(requests.withLock { $0 } == 1)
        #expect(coordinator.placeRecords.map(\.id) == ["clip"])
        #expect(coordinator.cards.map(\.id) == ["clip"])
    }

    @Test
    func hotPaginationStopsOnlyAfterStrictlyOlderPage() async throws {
        let raw = "#rewind/ready #source/macos\n\nOriginal"
        let boundary = memo("boundary", raw, now.addingTimeInterval(-72 * 3600))
        let older = memo("older", raw, now.addingTimeInterval(-72 * 3600 - 1))
        let pages = [
            "": try JSONEncoder().encode(Slice2Page(memos: [boundary], nextPageToken: "older")),
            "older": try JSONEncoder().encode(Slice2Page(memos: [older], nextPageToken: "unused"))
        ]
        let tokens = OSAllocatedUnfairLock(initialState: [String]())
        let (url, client) = fixture { url in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let token = query?.first(where: { $0.name == "pageToken" })?.value ?? ""
            tokens.withLock { $0.append(token) }
            return pages[token] ?? Data(#"{"memos":[]}"#.utf8)
        }
        defer { cleanup(url) }
        let cards = try await client.listHotClips(baseURL: url, token: "fixture", now: now)
        #expect(cards.map(\.id) == ["boundary"])
        #expect(tokens.withLock { $0 } == ["", "older"])
    }

    @Test
    func freshLibraryRecordWinsOverHotCard() throws {
        let fresh = "#rewind/synthesized #source/macos #project/swift #color/blue #fresh\n\n> **Title:** Fresh\n\nOriginal"
        let stale = "#rewind/ready #source/macos #topic/old #stale\n\n> **Title:** Stale\n\nOriginal"
        let record = try #require(MemosWireFormat.parseSnippetRecord(id: "clip", rawContent: fresh, createdAt: now, dataOrigin: .remote))
        let card = try #require(MemosWireFormat.parseMemo(id: "clip", rawContent: stale, createdAt: now, now: now))
        let projection = LibraryProjector.project(hotCards: [card], libraryRecords: [record], activePlaces: [], scope: .archived, now: now)
        let item = try #require(projection.visibleItems.first)
        #expect(item.status == .synthesized)
        #expect(item.places == record.places)
        #expect(item.color == .blue)
        #expect(item.title == "Fresh")
        #expect(item.customTags == ["fresh"])
    }

    @Test
    func searchRanksTermsAndFindsPlaceAliases() async throws {
        let paths = try paths()
        defer { try? FileManager.default.removeItem(at: paths.dataDirectoryURL) }
        let memos = [
            memo("title", "#rewind/ready #source/macos #project/swift\n\n> **Title:** Swift isolated actor\n\nOriginal", now.addingTimeInterval(-60)),
            memo("body", "#rewind/ready #source/macos\n\nSwift uses an actor", now),
            memo("swift", "#rewind/ready #source/macos\n\nSwift only", now),
            memo("pl-p-swift", MemosWireFormat.formatPlaceMemo(PlaceRecord(
                ref: try #require(PlaceRef(tag: "project/swift")), title: "Swift", aliases: ["并发模型"]
            )), now)
        ]
        let payload = try JSONEncoder().encode(["memos": memos])
        let (url, client) = fixture { _ in payload }
        defer { cleanup(url) }
        let repository = SnippetRepository(paths: paths, environment: environment(url), client: client)
        let ranked = try await repository.listSnippets(SnippetQuery(searchText: "SWIFT actor"), now: now)
        let alias = try await repository.listSnippets(SnippetQuery(searchText: "并发模型"), now: now)
        #expect(ranked.snippets.map(\.id) == ["title", "body"])
        #expect(alias.snippets.map(\.id) == ["title"])
    }
}
