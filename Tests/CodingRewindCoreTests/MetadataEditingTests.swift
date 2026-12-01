// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Foundation
import os
import Testing

private struct MetadataUncheckedBox<T>: @unchecked Sendable {
    let value: T
}

private final class MetadataEditMockURLProtocol: URLProtocol {
    typealias AsyncHandler = @Sendable (URLRequest, Data) async throws -> (Int, Data)

    private static let handlers = OSAllocatedUnfairLock<[String: AsyncHandler]>(initialState: [:])

    static func register(suiteID: String, handler: @escaping AsyncHandler) {
        handlers.withLock { $0[suiteID] = handler }
    }

    static func unregister(suiteID: String) {
        _ = handlers.withLock { $0.removeValue(forKey: suiteID) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".metaedit.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".metaedit.mock.local", with: "")
        guard let handler = Self.handlers.withLock({ $0[suiteID] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        let bodyData = Self.readBody(from: req)
        let protoBox = MetadataUncheckedBox(value: self)
        Task.detached {
            let proto = protoBox.value
            do {
                let (statusCode, data) = try await handler(req, bodyData)
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                ) else {
                    proto.client?.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
                    return
                }
                proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                proto.client?.urlProtocol(proto, didLoad: data)
                proto.client?.urlProtocolDidFinishLoading(proto)
            } catch {
                proto.client?.urlProtocol(proto, didFailWithError: error)
            }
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

private struct MetadataUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

private actor MetadataMemoStore {
    var memos: [String: MemoWireDTO]
    var patchCount: Int = 0

    init(memos: [String: MemoWireDTO]) {
        self.memos = memos
    }

    func allMemos() -> [MemoWireDTO] {
        Array(memos.values)
    }

    func memo(id: String) -> MemoWireDTO? {
        memos[id]
    }

    func update(id: String, content: String) -> MemoWireDTO? {
        patchCount += 1
        guard let existing = memos[id] else { return nil }
        let updated = MemoWireDTO(name: existing.name, content: content, createTime: existing.createTime)
        memos[id] = updated
        return updated
    }
}

private actor MetadataPatchGate {
    private var patchCount = 0
    private var firstEntered = false
    private var firstReleased = false
    private var getCountDuringFirstPatch = 0
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func recordGet() {
        if firstEntered && !firstReleased {
            getCountDuringFirstPatch += 1
        }
    }

    func suspendIfFirstPatch() async {
        patchCount += 1
        guard patchCount == 1 else { return }
        firstEntered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if !firstReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
    }

    func waitUntilFirstPatchEntered() async {
        if firstEntered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func releaseFirstPatch() {
        firstReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func concurrentGetsObserved() -> Int {
        getCountDuringFirstPatch
    }
}

@Suite("Metadata Editing Draft, Coordinator Serialization, and Library Intent")
struct MetadataEditingTests {
    private func makeTestDir() throws -> URL {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-metaedit-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeClient() -> MemosClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataEditMockURLProtocol.self]
        return MemosClient(session: URLSession(configuration: config))
    }

    @MainActor
    private func makeCoordinator(
        dir: URL,
        suiteID: String,
        lockedCardIDs: [String] = []
    ) throws -> AppCoordinator {
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        if !lockedCardIDs.isEmpty {
            let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .antigravity)
            _ = try store.submit(prompt: "Active conversation", cardIDs: lockedCardIDs, markSynthesized: false)
        }
        return try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1",
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).metaedit.mock.local",
                StoragePaths.memosTokenEnvironmentKey: "qa-metaedit-token"
            ],
            memosClient: makeClient(),
            capturer: MetadataUnusedCapturer(),
            language: .en
        )
    }

    @Test("SnippetMetadataDraft round-trips from RewindCard and excludes Place tags from customTagsText")
    func draftRoundTripFromRewindCardExcludesPlaces() throws {
        let now = Date(timeIntervalSince1970: 1_764_000_000)
        let iso = MemosWireFormat.formatISO8601UTC(now)
        let rawContent = """
        #rewind/ready #source/chatgpt #project/alpha #topic/swift #person/ada #architecture #Concurrency

        > **Title:** Actor Isolation Pattern
        > **Session:** Swift 6 Migration
        > **Context:** Explains why MainActor isolation avoids data races.
        > **Keywords:** swift, actor, concurrency
        > **Source:** [ChatGPT](https://chatgpt.com/c/sess-1) · \(iso)

        func run() async {}
        """
        let card = try #require(
            MemosWireFormat.parseMemo(id: "rw-1", rawContent: rawContent, createdAt: now, now: now)
        )

        let draft = SnippetMetadataDraft(card: card)
        #expect(draft.title == "Actor Isolation Pattern")
        #expect(draft.sessionTopic == "Swift 6 Migration")
        #expect(draft.contextSummary == "Explains why MainActor isolation avoids data races.")
        #expect(draft.parsedKeywords == ["swift", "actor", "concurrency"])
        #expect(try draft.parsedCustomTags() == ["architecture", "Concurrency"])
        #expect(!draft.customTagsText.contains("project/alpha"))
        #expect(!draft.customTagsText.contains("topic/swift"))
        #expect(!draft.customTagsText.contains("person/ada"))
        #expect(try draft.diffPatch(against: draft) == nil)
    }

    @Test("SnippetMetadataDraft from untitled LibraryClipItem preserves empty title instead of fallback title")
    func draftFromUntitledLibraryClipItemDoesNotEmitFallbackTitle() throws {
        let now = Date(timeIntervalSince1970: 1_764_000_000)
        let projectRef = try #require(PlaceRef(tag: "project/alpha"))
        let untitledRecord = SnippetRecord(
            id: "clip-untitled",
            status: .pending,
            sourcePlatform: "chatgpt",
            title: nil,
            sessionTopic: nil,
            contextSummary: nil,
            keywords: [],
            sourceTitle: "ChatGPT Session",
            sourceURL: "https://chatgpt.com/c/untitled-1",
            verbatimText: "Verbatim first line fallback text",
            createdAt: now,
            dataOrigin: .remote,
            tags: ["project/alpha", "draft-note"]
        )
        let titledRecord = SnippetRecord(
            id: "clip-titled",
            status: .ready,
            sourcePlatform: "chatgpt",
            title: "Explicit Saved Title",
            sessionTopic: "Topic A",
            contextSummary: "Summary A",
            keywords: ["k1", "k2"],
            sourceTitle: "ChatGPT Session",
            sourceURL: "https://chatgpt.com/c/titled-1",
            verbatimText: "Body text",
            createdAt: now.addingTimeInterval(-60),
            dataOrigin: .remote,
            tags: ["project/alpha", "custom-a"]
        )

        let projection = LibraryProjector.project(
            hotCards: [],
            libraryRecords: [untitledRecord, titledRecord],
            activePlaces: [PlaceRecord(ref: projectRef, title: "Alpha")],
            scope: .all,
            now: now
        )
        let untitledItem = try #require(projection.visibleItems.first(where: { $0.id == "clip-untitled" }))
        let titledItem = try #require(projection.visibleItems.first(where: { $0.id == "clip-titled" }))

        #expect(untitledItem.title == "Verbatim first line fallback text")
        #expect(untitledItem.metadataTitle == nil)
        let untitledDraft = SnippetMetadataDraft(item: untitledItem)
        #expect(untitledDraft.title == "")
        #expect(try untitledDraft.parsedCustomTags() == ["draft-note"])

        var editedUntitled = untitledDraft
        editedUntitled.contextSummary = "Added summary only"
        let patch = try #require(try editedUntitled.diffPatch(against: untitledDraft))
        #expect(patch.title == nil)
        #expect(patch.contextSummary == "Added summary only")
        #expect(patch.addTags.isEmpty)
        #expect(patch.removeTags.isEmpty)

        #expect(titledItem.metadataTitle == "Explicit Saved Title")
        let titledDraft = SnippetMetadataDraft(item: titledItem)
        #expect(titledDraft.title == "Explicit Saved Title")
        #expect(titledDraft.sessionTopic == "Topic A")
        #expect(titledDraft.contextSummary == "Summary A")
        #expect(titledDraft.parsedKeywords == ["k1", "k2"])
        #expect(try titledDraft.parsedCustomTags() == ["custom-a"])
    }

    @Test("SnippetMetadataDraft diffPatch handles no-op, clearing fields, custom tag diffs, and rejects reserved or Place tags")
    func draftDiffPatchValidationAndClearing() throws {
        let original = SnippetMetadataDraft(
            title: "Original Title",
            sessionTopic: "Session One",
            contextSummary: "Initial summary",
            keywords: ["swift", "actor"],
            customTags: ["project/alpha", "keep", "dropme"]
        )
        #expect(try original.parsedCustomTags() == ["keep", "dropme"])

        var whitespaceEquivalent = original
        whitespaceEquivalent.title = "  Original Title \n"
        whitespaceEquivalent.sessionTopic = "  Session One  "
        whitespaceEquivalent.contextSummary = "  Initial summary "
        whitespaceEquivalent.keywordsText = " swift , actor , SWIFT "
        whitespaceEquivalent.customTagsText = "#KEEP, dropme  #keep"
        #expect(try whitespaceEquivalent.diffPatch(against: original) == nil)

        var cleared = original
        cleared.title = "   "
        cleared.sessionTopic = ""
        cleared.contextSummary = ""
        cleared.keywordsText = " , "
        cleared.customTagsText = "#keep, added-tag"
        let clearedPatch = try #require(try cleared.diffPatch(against: original))
        #expect(clearedPatch.title == "")
        #expect(clearedPatch.sessionTopic == "")
        #expect(clearedPatch.contextSummary == "")
        #expect(clearedPatch.keywords == [])
        #expect(clearedPatch.addTags == ["added-tag"])
        #expect(clearedPatch.removeTags == ["dropme"])
        #expect(clearedPatch.archived == nil)

        let invalidInputs = [
            "#rewind/ready",
            "rewind/pending",
            "#rewind",
            "#source/macos",
            "source",
            "#project/alpha",
            "project/Invalid_Slug",
            "#topic/swift",
            "#person/alice",
            "#"
        ]
        for badTag in invalidInputs {
            var badDraft = original
            badDraft.customTagsText = "keep \(badTag)"
            #expect(throws: RewindError.self) {
                _ = try badDraft.parsedCustomTags()
            }
            do {
                _ = try badDraft.diffPatch(against: original)
                Issue.record("Expected invalidMetadataUpdate for \(badTag)")
            } catch let error as RewindError {
                guard case .invalidMetadataUpdate = error else {
                    Issue.record("Unexpected RewindError \(error) for \(badTag)")
                    continue
                }
            }
        }
    }

    @Test("AppCoordinator.updateSnippetMetadata updates cards, libraryRecords, placeRecords, revisions, preserves verbatimText and Places, and honors conversation lock")
    @MainActor
    func coordinatorUpdateMetadataPreservesVerbatimAndRespectsLock() async throws {
        let dir = try makeTestDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MetadataEditMockURLProtocol.unregister(suiteID: suiteID) }

        let now = Date()
        let nowISO = MemosWireFormat.formatISO8601UTC(now)
        let alphaRef = try #require(PlaceRef(tag: "project/alpha"))
        let alphaPlace = PlaceRecord(ref: alphaRef, title: "Alpha")
        let exactVerbatim = "  func exactBytes() {\n\tlet x = 1  \n}\n\n"
        let editableContent = """
        #rewind/ready #source/chatgpt #project/alpha #oldtag

        > **Title:** Before Title
        > **Session:** Old Session
        > **Context:** Old summary
        > **Keywords:** alpha, beta
        > **Source:** [ChatGPT](https://chatgpt.com/c/edit-1) · \(nowISO)

        \(exactVerbatim)
        """
        let lockedContent = """
        #rewind/ready #source/chatgpt #project/alpha

        > **Title:** Locked Title
        > **Source:** [ChatGPT](https://chatgpt.com/c/lock-1) · \(nowISO)

        Locked verbatim body
        """

        let store = MetadataMemoStore(memos: [
            alphaRef.memoID: MemoWireDTO(name: "memos/\(alphaRef.memoID)", content: MemosWireFormat.formatPlaceMemo(alphaPlace), createTime: nowISO),
            "clip-edit": MemoWireDTO(name: "memos/clip-edit", content: editableContent, createTime: nowISO),
            "clip-locked": MemoWireDTO(name: "memos/clip-locked", content: lockedContent, createTime: nowISO)
        ])

        MetadataEditMockURLProtocol.register(suiteID: suiteID) { req, body in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]
            if method == "GET" && path == "/api/memos" {
                let list = await store.allMemos()
                return (200, (try? enc.encode(["memos": list])) ?? Data())
            }
            if path.hasPrefix("/api/memos/") {
                let id = String(path.dropFirst("/api/memos/".count))
                if method == "GET", let dto = await store.memo(id: id) {
                    return (200, (try? enc.encode(dto)) ?? Data())
                }
                if method == "PATCH",
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let content = obj["content"] as? String,
                   let updated = await store.update(id: id, content: content) {
                    return (200, (try? enc.encode(updated)) ?? Data())
                }
            }
            return (404, Data())
        }

        let coordinator = try makeCoordinator(dir: dir, suiteID: suiteID, lockedCardIDs: ["clip-locked"])
        await coordinator.refresh()
        await coordinator.refreshPlaceLibrary()
        await coordinator.showPlace(alphaRef)

        let libRevBefore = coordinator.libraryRevision
        let cardsRevBefore = coordinator.localCardsRevision

        let emptyResult = await coordinator.updateSnippetMetadata(id: "clip-edit", patch: SnippetMetadataPatch())
        #expect(emptyResult == false)
        #expect(await store.patchCount == 0)

        let lockedResult = await coordinator.updateSnippetMetadata(
            id: "clip-locked",
            patch: SnippetMetadataPatch(title: "Should Not Apply")
        )
        #expect(lockedResult == false)
        #expect(coordinator.isErrorBanner)
        #expect(coordinator.bannerMessage == L10n.banner(.cardsLockedByActiveConversation, in: .en))
        #expect(await store.patchCount == 0)

        let patch = SnippetMetadataPatch(
            title: "After Title",
            sessionTopic: "New Session",
            contextSummary: "Updated summary",
            keywords: ["swift", "metadata"],
            addTags: ["newtag"],
            removeTags: ["oldtag"]
        )
        let ok = await coordinator.updateSnippetMetadata(id: "clip-edit", patch: patch)
        #expect(ok == true)
        #expect(!coordinator.isErrorBanner)
        #expect(coordinator.libraryRevision > libRevBefore)
        #expect(coordinator.localCardsRevision > cardsRevBefore)

        let updatedCard = try #require(coordinator.cards.first(where: { $0.id == "clip-edit" }))
        #expect(updatedCard.title == "After Title")
        #expect(updatedCard.sessionTopic == "New Session")
        #expect(updatedCard.contextSummary == "Updated summary")
        #expect(updatedCard.keywords == ["swift", "metadata"])
        #expect(updatedCard.places == [alphaRef])
        #expect(updatedCard.verbatimText == exactVerbatim)
        #expect(try SnippetMetadataDraft(card: updatedCard).parsedCustomTags() == ["newtag"])

        let updatedLibraryRecord = try #require(coordinator.libraryRecords?.first(where: { $0.id == "clip-edit" }))
        #expect(updatedLibraryRecord.title == "After Title")
        #expect(updatedLibraryRecord.sessionTopic == "New Session")
        #expect(updatedLibraryRecord.contextSummary == "Updated summary")
        #expect(updatedLibraryRecord.keywords == ["swift", "metadata"])
        #expect(updatedLibraryRecord.places == [alphaRef])
        #expect(updatedLibraryRecord.verbatimText == exactVerbatim)

        let updatedPlaceRecord = try #require(coordinator.placeRecords.first(where: { $0.id == "clip-edit" }))
        #expect(updatedPlaceRecord.title == "After Title")
        #expect(updatedPlaceRecord.places == [alphaRef])
        #expect(updatedPlaceRecord.verbatimText == exactVerbatim)

        let intentPatch = SnippetMetadataPatch(
            title: "",
            contextSummary: "Via Library Intent",
            addTags: ["via-intent"],
            removeTags: ["newtag"]
        )
        await coordinator.handleLibraryIntent(.updateMetadata(clipID: "clip-edit", patch: intentPatch))
        let projected = try #require(
            coordinator.libraryProjection.visibleItems.first(where: { $0.id == "clip-edit" })
        )
        #expect(projected.metadataTitle == nil)
        #expect(projected.contextSummary == "Via Library Intent")
        #expect(projected.customTags == ["via-intent"])
        #expect(projected.places == [alphaRef])
        #expect(projected.verbatimMarkdown == exactVerbatim)
    }

    @Test("AppCoordinator.updateSnippetMetadata serializes cleanly with concurrent addPlace without losing either change")
    @MainActor
    func updateSnippetMetadataSerializesWithConcurrentAddPlace() async throws {
        let dir = try makeTestDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteID = UUID().uuidString.lowercased()
        defer { MetadataEditMockURLProtocol.unregister(suiteID: suiteID) }

        let now = Date()
        let nowISO = MemosWireFormat.formatISO8601UTC(now)
        let alphaRef = try #require(PlaceRef(tag: "project/alpha"))
        let alphaPlace = PlaceRecord(ref: alphaRef, title: "Alpha")
        let initialContent = """
        #rewind/ready #source/chatgpt

        > **Title:** Before Race
        > **Source:** [ChatGPT](https://chatgpt.com/c/race-1) · \(nowISO)

        Verbatim race body
        """

        let store = MetadataMemoStore(memos: [
            alphaRef.memoID: MemoWireDTO(name: "memos/\(alphaRef.memoID)", content: MemosWireFormat.formatPlaceMemo(alphaPlace), createTime: nowISO),
            "clip-race": MemoWireDTO(name: "memos/clip-race", content: initialContent, createTime: nowISO)
        ])
        let gate = MetadataPatchGate()

        MetadataEditMockURLProtocol.register(suiteID: suiteID) { req, body in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]
            if method == "GET" && path == "/api/memos" {
                let list = await store.allMemos()
                return (200, (try? enc.encode(["memos": list])) ?? Data())
            }
            if path == "/api/memos/clip-race" {
                if method == "GET" {
                    await gate.recordGet()
                    if let dto = await store.memo(id: "clip-race") {
                        return (200, (try? enc.encode(dto)) ?? Data())
                    }
                }
                if method == "PATCH",
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let content = obj["content"] as? String {
                    await gate.suspendIfFirstPatch()
                    if let updated = await store.update(id: "clip-race", content: content) {
                        return (200, (try? enc.encode(updated)) ?? Data())
                    }
                }
            }
            return (404, Data())
        }

        let coordinator = try makeCoordinator(dir: dir, suiteID: suiteID)
        await coordinator.refresh()
        await coordinator.refreshPlaceLibrary()

        let metadataTask = Task { @MainActor in
            await coordinator.updateSnippetMetadata(
                id: "clip-race",
                patch: SnippetMetadataPatch(title: "After Serialized Edit", addTags: ["clean"])
            )
        }
        await gate.waitUntilFirstPatchEntered()

        let placeTask = Task { @MainActor in
            await coordinator.addPlace(alphaRef, to: "clip-race")
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await gate.concurrentGetsObserved() == 0)
        await gate.releaseFirstPatch()

        let metadataOK = await metadataTask.value
        await placeTask.value

        #expect(metadataOK == true)
        #expect(coordinator.pendingPlacePatchTasks.isEmpty)

        let finalServerMemo = try #require(await store.memo(id: "clip-race"))
        let parsedServer = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: finalServerMemo.name,
                rawContent: finalServerMemo.content,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(parsedServer.title == "After Serialized Edit")
        #expect(parsedServer.places == [alphaRef])
        #expect(parsedServer.tags.contains("clean"))
        #expect(parsedServer.verbatimText == "Verbatim race body")

        let finalCard = try #require(coordinator.cards.first(where: { $0.id == "clip-race" }))
        #expect(finalCard.title == "After Serialized Edit")
        #expect(finalCard.places == [alphaRef])
        #expect(coordinator.libraryRecords?.first(where: { $0.id == "clip-race" })?.title == "After Serialized Edit")
        #expect(coordinator.libraryRecords?.first(where: { $0.id == "clip-race" })?.places == [alphaRef])
    }
}
