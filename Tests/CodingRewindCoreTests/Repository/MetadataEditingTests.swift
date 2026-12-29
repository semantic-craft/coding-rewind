// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Foundation
import os
import Testing
import TestSynchronization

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

        let firstWriter = coordinator.pendingPlacePatchTasks["clip-race"]
        let placeTask = Task { @MainActor in
            await coordinator.addPlace(alphaRef, to: "clip-race")
        }
        #expect(try await waitForState(timeout: 0.06) {
            coordinator.pendingPlacePatchTasks["clip-race"] != firstWriter
        })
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

    @Test("SnippetColor parsing, single-color replacement, draft diffing, wire creation, repository query, and LibraryProjector")
    func snippetColorEndToEndCoreContract() async throws {
        #expect(SnippetColor.allCases == [.amber, .blue, .green, .purple, .rose])
        #expect(SnippetColor.allTags == ["color/amber", "color/blue", "color/green", "color/purple", "color/rose"])
        #expect(SnippetColor(tag: "color/amber") == .amber)
        #expect(SnippetColor(tag: "#COLOR/BLUE") == .blue)
        #expect(SnippetColor(tag: "  ##color/Rose  ") == .rose)
        #expect(SnippetColor(tag: "amber") == nil)
        #expect(SnippetColor(tag: "color/magenta") == nil)
        #expect(SnippetColor(tag: "color") == nil)

        #expect(SnippetColor.isColorNamespaceTag("color"))
        #expect(SnippetColor.isColorNamespaceTag("#COLOR"))
        #expect(SnippetColor.isColorNamespaceTag("#color/amber"))
        #expect(SnippetColor.isColorNamespaceTag("color/unknown"))
        #expect(!SnippetColor.isColorNamespaceTag("colors"))
        #expect(!SnippetColor.isColorNamespaceTag("colorful/tag"))

        #expect(SnippetColor.first(inTags: ["swift", "#color/green", "#color/rose"]) == .green)
        #expect(SnippetColor.first(inTags: ["swift", "project/alpha"]) == nil)

        let setPurple = SnippetColor.replacementTags(setting: .purple)
        #expect(setPurple.addTags == ["color/purple"])
        #expect(setPurple.removeTags == ["color/amber", "color/blue", "color/green", "color/rose"])
        let clearColor = SnippetColor.replacementTags(setting: nil)
        #expect(clearColor.addTags.isEmpty)
        #expect(clearColor.removeTags == SnippetColor.allTags)

        let now = Date(timeIntervalSince1970: 1_764_100_000)
        let anchor = MessageAnchor(stepIndex: 12, turnIndex: 3, role: .assistant)
        let exactBody = "  let exact = 42\n\n#color/fake stays verbatim\n"
        let createdMultiColor = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: exactBody,
            sourcePlatform: "antigravity",
            sourceTitle: "Antigravity Chat",
            sourceURL: "conversation://sess-color-1",
            capturedAt: now,
            title: "Color Clip",
            tags: ["project/alpha", "color/amber", "#color/blue", "swift"],
            color: .rose,
            messageAnchor: anchor
        )
        let headerTokens = MemosWireFormat.headerTokens(createdMultiColor).map(String.init)
        #expect(headerTokens.filter { SnippetColor.isColorNamespaceTag($0) } == ["#color/rose"])
        #expect(headerTokens.contains("#project/alpha"))
        #expect(headerTokens.contains("#swift"))
        #expect(createdMultiColor.contains("<!-- rewind-anchor:step=12;turn=3;role=assistant -->"))

        let implicitMultiColor = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: "body",
            tags: ["color/amber", "#COLOR/GREEN", "notes"]
        )
        let implicitHeader = MemosWireFormat.headerTokens(implicitMultiColor).map(String.init)
        #expect(implicitHeader.filter { SnippetColor.isColorNamespaceTag($0) } == ["#color/green"])

        #expect(throws: RewindError.self) {
            _ = try MemosWireFormat.formatAgentCreatedContent(
                verbatimText: "body",
                tags: ["color/magenta"]
            )
        }

        let parsedRecord = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: "rw-color-1",
                rawContent: createdMultiColor,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(parsedRecord.color == .rose)
        #expect(parsedRecord.messageAnchor == anchor)
        #expect(parsedRecord.verbatimText == exactBody)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encodedData = try encoder.encode(parsedRecord)
        let encodedJSON = try #require(JSONSerialization.jsonObject(with: encodedData) as? [String: Any])
        #expect(encodedJSON["color"] as? String == "rose")
        let roundTripped = try decoder.decode(SnippetRecord.self, from: encodedData)
        #expect(roundTripped.color == .rose)
        #expect(roundTripped.messageAnchor == anchor)

        var legacyJSON = encodedJSON
        legacyJSON.removeValue(forKey: "color")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let decodedLegacy = try decoder.decode(SnippetRecord.self, from: legacyData)
        #expect(decodedLegacy.color == .rose)

        let parsedCard = try #require(
            MemosWireFormat.parseMemo(id: "rw-color-1", rawContent: createdMultiColor, createdAt: now, now: now)
        )
        #expect(parsedCard.color == .rose)
        #expect(parsedCard.messageAnchor == anchor)

        let cardDraft = SnippetMetadataDraft(card: parsedCard)
        #expect(cardDraft.color == .rose)
        #expect(try cardDraft.parsedCustomTags() == ["swift"])
        #expect(!cardDraft.customTagsText.contains("color/rose"))
        #expect(try cardDraft.diffPatch(against: cardDraft) == nil)

        var changedColorDraft = cardDraft
        changedColorDraft.color = .blue
        let switchPatch = try #require(try changedColorDraft.diffPatch(against: cardDraft))
        #expect(switchPatch.addTags == ["color/blue"])
        #expect(switchPatch.removeTags == ["color/amber", "color/green", "color/purple", "color/rose"])

        var clearedColorDraft = cardDraft
        clearedColorDraft.color = nil
        let clearPatch = try #require(try clearedColorDraft.diffPatch(against: cardDraft))
        #expect(clearPatch.addTags.isEmpty)
        #expect(clearPatch.removeTags == SnippetColor.allTags)

        for badColorTag in ["#color/amber", "color/blue", "#color", "color/invalid"] {
            var badDraft = cardDraft
            badDraft.customTagsText = "swift \(badColorTag)"
            do {
                _ = try badDraft.parsedCustomTags()
                Issue.record("Expected invalidMetadataUpdate for \(badColorTag)")
            } catch let error as RewindError {
                guard case .invalidMetadataUpdate = error else {
                    Issue.record("Unexpected RewindError \(error) for \(badColorTag)")
                    continue
                }
            }
        }

        let dir = try makeTestDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let repo = SnippetRepository(paths: paths, environment: [:])
        let amberCreated = try await repo.createSnippet(
            SnippetCreateInput(
                text: exactBody,
                title: "Amber Repo Clip",
                tags: ["color/blue", "keep"],
                color: .amber,
                sourcePlatform: "antigravity",
                sourceTitle: "AGY",
                sourceURL: "conversation://repo-color-1",
                messageAnchor: anchor
            ),
            now: now
        )
        #expect(amberCreated.color == .amber)
        #expect(amberCreated.tags == ["keep", "color/amber"])
        #expect(amberCreated.messageAnchor == anchor)
        #expect(amberCreated.verbatimText == exactBody)

        let greenCreated = try await repo.createSnippet(
            SnippetCreateInput(
                text: "Green clip body",
                title: "Green Repo Clip",
                color: .green
            ),
            now: now.addingTimeInterval(-10)
        )
        #expect(greenCreated.color == .green)

        let amberList = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all, color: .amber), now: now)
        #expect(amberList.snippets.map(\.id) == [amberCreated.id])
        let roseList = try await repo.listSnippets(SnippetQuery(windowHours: nil, status: .all, color: .rose), now: now)
        #expect(roseList.snippets.isEmpty)

        let projectRef = try #require(PlaceRef(tag: "project/alpha"))
        let projection = LibraryProjector.project(
            hotCards: [parsedCard],
            libraryRecords: [amberCreated, greenCreated],
            activePlaces: [PlaceRecord(ref: projectRef, title: "Alpha")],
            scope: .all,
            now: now
        )
        let projectedCardItem = try #require(projection.visibleItems.first(where: { $0.id == "rw-color-1" }))
        #expect(projectedCardItem.color == .rose)
        #expect(projectedCardItem.customTags == ["swift"])
        let projectedAmberItem = try #require(projection.visibleItems.first(where: { $0.id == amberCreated.id }))
        #expect(projectedAmberItem.color == .amber)
        #expect(projectedAmberItem.customTags == ["keep"])
        let itemDraft = SnippetMetadataDraft(item: projectedAmberItem)
        #expect(itemDraft.color == .amber)
        #expect(try itemDraft.parsedCustomTags() == ["keep"])

        let clearedRaw = MemosWireFormat.updatingSnippetMetadata(
            rawContent: createdMultiColor,
            removeTags: SnippetColor.allTags
        )
        let clearedCard = try #require(
            MemosWireFormat.parseMemo(id: "rw-color-1", rawContent: clearedRaw, createdAt: now, now: now)
        )
        #expect(clearedCard.color == nil)
        let clearedRecord = try #require(MemosWireFormat.parseSnippetRecord(
            id: "rw-color-1", rawContent: clearedRaw, createdAt: now, dataOrigin: .remote
        ))
        let mergedClearedProjection = LibraryProjector.project(
            hotCards: [parsedCard],
            libraryRecords: [clearedRecord],
            activePlaces: [PlaceRecord(ref: projectRef, title: "Alpha")],
            scope: .all,
            now: now
        )
        let clearedItem = try #require(mergedClearedProjection.visibleItems.first(where: { $0.id == "rw-color-1" }))
        #expect(clearedItem.color == nil)
        #expect(clearedItem.places == [projectRef])
        #expect(clearedItem.customTags == ["swift"])
    }

    @Test("W2-C: Unified user custom tag classification excludes reserved/place/color/role namespaces while sanitizeCustomTag keeps metadata updates working")
    func unifiedUserCustomTagClassifierAndRoleColorMetadataUpdates() throws {
        let excludedTags = [
            "#rewind", "#rewind/ready", "rewind/pending", "#rewind/original",
            "#source", "#source/chatgpt", "source/macos",
            "#color", "#color/rose", "color/unknown",
            "#role", "#role/claim", "role/unknown",
            "#project/alpha", "project/Invalid_Slug",
            "#topic/swift", "topic/Bad_Slug",
            "#person/ada", "person/Bad_Slug",
            "", "#", "has space"
        ]
        for tag in excludedTags {
            #expect(!MemosWireFormat.isUserCustomTag(tag), "Expected '\(tag)' to be excluded from user custom tags")
            #expect(MemosWireFormat.sanitizeUserCustomTag(tag) == nil, "Expected nil for '\(tag)'")
            #expect(CapturePreferences.normalizedTag(tag) == nil, "Expected CapturePreferences to exclude '\(tag)'")
        }

        let mixed = excludedTags + ["#Swift", "swift", "#Architecture", "colorful/tag", "roleplay"]
        let extracted = MemosWireFormat.extractUserCustomTags(fromTags: mixed)
        #expect(extracted == ["Swift", "Architecture", "colorful/tag", "roleplay"])

        // LibraryProjector, SnippetMetadataDraft, and RewindCard all agree on user custom tags.
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let record = SnippetRecord(
            id: "rw-tag-sync",
            status: .ready,
            sourcePlatform: "chatgpt",
            sourceTitle: "ChatGPT",
            verbatimText: "Exact body",
            createdAt: now,
            dataOrigin: .remote,
            tags: ["project/alpha", "project/Invalid_Slug", "color/amber", "role/evidence", "Swift", "swift", "Architecture"]
        )
        let card = LibraryProjector.synthesizeRewindCard(from: record)
        let projection = LibraryProjector.project(
            hotCards: [card],
            libraryRecords: [record],
            activePlaces: [],
            scope: .all,
            now: now
        )
        let item = try #require(projection.visibleItems.first)
        #expect(card.customTags == ["Swift", "Architecture"])
        #expect(item.customTags == ["Swift", "Architecture"])
        #expect(try SnippetMetadataDraft(card: card).parsedCustomTags() == ["Swift", "Architecture"])
        #expect(try SnippetMetadataDraft(item: item).parsedCustomTags() == ["Swift", "Architecture"])

        // Guardrail: sanitizeCustomTag still accepts structured color/role/place tags for wire metadata updates.
        #expect(MemosWireFormat.sanitizeCustomTag("#color/blue") == "color/blue")
        #expect(MemosWireFormat.sanitizeCustomTag("#role/decision") == "role/decision")
        #expect(MemosWireFormat.sanitizeCustomTag("#project/alpha") == "project/alpha")

        let baseRaw = "#rewind/ready #source/chatgpt #project/alpha #color/amber #role/claim #Swift\n\nExact body\n"
        let updatedRaw = MemosWireFormat.updatingSnippetMetadata(
            rawContent: baseRaw,
            addTags: ["color/blue", "role/decision", "new-tag"],
            removeTags: ["Swift"]
        )
        let updatedCard = try #require(
            MemosWireFormat.parseMemo(id: "rw-tag-sync", rawContent: updatedRaw, createdAt: now, now: now)
        )
        #expect(updatedCard.color == .blue)
        #expect(updatedCard.role == .decision)
        #expect(updatedCard.places == [try #require(PlaceRef(tag: "project/alpha"))])
        #expect(updatedCard.customTags == ["new-tag"])
        #expect(updatedCard.verbatimText == "Exact body\n")
    }
}
