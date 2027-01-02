// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import os
import Testing
import TestSynchronization
@testable import CodingRewindApp
@testable import CodingRewindCore
@testable import KeyboardShortcuts

private final class LibraryWindowMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data) throws -> (Int, Data)

    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(suiteID: String, handler: @escaping Handler) {
        handlers.withLock { $0[suiteID] = handler }
    }

    static func unregister(suiteID: String) {
        _ = handlers.withLock { $0.removeValue(forKey: suiteID) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".librarywin.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".librarywin.mock.local", with: "")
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

private final class LibraryWindowMockServer: @unchecked Sendable {
    private let lock = NSLock()
    private var memos: [String: MemoWireDTO]
    private var comments: [String: [MemoWireDTO]]
    private var failingCommentMemoIDs: Set<String> = []
    private var commentFetchCounts: [String: Int] = [:]
    private let isoNow: String

    init(memos: [String: MemoWireDTO], comments: [String: [MemoWireDTO]] = [:], isoNow: String) {
        self.memos = memos
        self.comments = comments
        self.isoNow = isoNow
    }

    func setFailComments(_ shouldFail: Bool, for memoID: String) {
        lock.lock()
        defer { lock.unlock() }
        if shouldFail {
            failingCommentMemoIDs.insert(memoID)
        } else {
            failingCommentMemoIDs.remove(memoID)
        }
    }

    func commentFetchCount(for memoID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return commentFetchCounts[memoID] ?? 0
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
            let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-created-\(memos.count + 1)"
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let content = obj["content"] as? String ?? ""
            let dto = MemoWireDTO(name: "memos/\(memoID)", content: content, createTime: isoNow)
            memos[memoID] = dto
            return (200, (try? enc.encode(dto)) ?? Data())
        }
        if path.hasPrefix("/api/memos/") && path.hasSuffix("/comments") {
            let mid = path.replacingOccurrences(of: "/api/memos/", with: "").replacingOccurrences(of: "/comments", with: "")
            if method == "POST" {
                let cid = comps?.queryItems?.first(where: { $0.name == "commentId" })?.value ?? "rw-note-1"
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let dto = MemoWireDTO(name: "memos/\(cid)", content: obj["content"] as? String ?? "", createTime: isoNow)
                comments[mid, default: []].append(dto)
                return (200, (try? enc.encode(dto)) ?? Data())
            }
            commentFetchCounts[mid, default: 0] += 1
            if failingCommentMemoIDs.contains(mid) {
                return (503, Data("Service Unavailable".utf8))
            }
            return (200, (try? enc.encode(["memos": comments[mid] ?? []])) ?? Data())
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
            if method == "DELETE" {
                let existed = memos.removeValue(forKey: mid) != nil
                return (existed ? 200 : 404, Data("{}".utf8))
            }
        }
        return (404, Data())
    }
}

private struct LibraryWindowUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.ioError("Unused")
    }
}

@MainActor
private func makeLibraryKeyEvent(
    windowNumber: Int,
    keyCode: UInt16,
    characters: String,
    charactersIgnoringModifiers: String? = nil,
    modifiers: NSEvent.ModifierFlags = []
) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: windowNumber,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
        isARepeat: false,
        keyCode: keyCode
    ))
}

@MainActor
private func libraryAXChildren(_ node: Any) -> [Any] {
    if let element = node as? any NSAccessibilityProtocol,
       let children = element.accessibilityChildren() {
        return children
    }
    return (node as AnyObject).accessibilityChildren?() ?? []
}

@MainActor
private func libraryAXStrings(_ node: Any) -> [String] {
    var result: [String] = []
    if let element = node as? any NSAccessibilityProtocol {
        if let label = element.accessibilityLabel() { result.append(label) }
        if let title = element.accessibilityTitle() { result.append(title) }
        if let value = element.accessibilityValue() as? String { result.append(value) }
        return result
    }
    let object = node as AnyObject
    if let label = object.accessibilityLabel?() { result.append(label) }
    if let title = object.accessibilityTitle?() { result.append(title) }
    let valueSelector = NSSelectorFromString("accessibilityValue")
    if object.responds(to: valueSelector),
       let value = object.perform(valueSelector)?.takeUnretainedValue() as? String {
        result.append(value)
    }
    if let element = node as? any NSAccessibilityStaticText,
       let value = element.accessibilityValue() {
        result.append(value)
    }
    return result
}

@MainActor
private func hasLibraryAXText(_ substring: String, in root: Any) -> Bool {
    func walk(_ node: Any, visited: inout Set<ObjectIdentifier>) -> Bool {
        autoreleasepool {
            let object = node as AnyObject
            if !visited.insert(ObjectIdentifier(object)).inserted {
                return false
            }
            if libraryAXStrings(node).contains(where: { $0.contains(substring) }) {
                return true
            }
            for child in libraryAXChildren(node) {
                if walk(child, visited: &visited) {
                    return true
                }
            }
            return false
        }
    }
    var visited: Set<ObjectIdentifier> = []
    return walk(root, visited: &visited)
}

@MainActor
private func libraryAXIdentifier(_ node: Any) -> String? {
    if let element = node as? any NSAccessibilityProtocol {
        return element.accessibilityIdentifier()
    }
    return (node as AnyObject).accessibilityIdentifier?()
}

@MainActor
private func findLibraryAXElement(
    identifier: String,
    in root: Any,
    visited: inout Set<ObjectIdentifier>
) -> Any? {
    autoreleasepool {
        let object = root as AnyObject
        if !visited.insert(ObjectIdentifier(object)).inserted {
            return nil
        }
        if libraryAXIdentifier(root) == identifier {
            return root
        }
        for child in libraryAXChildren(root) {
            if let match = findLibraryAXElement(identifier: identifier, in: child, visited: &visited) {
                return match
            }
        }
        return nil
    }
}

@MainActor
private func hasLibraryAXIdentifier(_ identifier: String, in root: Any) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    return findLibraryAXElement(identifier: identifier, in: root, visited: &visited) != nil
}

@MainActor
@discardableResult
private func pressLibraryAXElement(identifier: String, in root: Any) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    guard let element = findLibraryAXElement(identifier: identifier, in: root, visited: &visited) else {
        return false
    }
    if let button = element as? any NSAccessibilityButton {
        return button.accessibilityPerformPress()
    }
    if let ax = element as? any NSAccessibilityProtocol {
        return ax.accessibilityPerformPress()
    }
    return (element as AnyObject).accessibilityPerformPress?() == true
}

@MainActor
private func findLibraryAXDescendant(
    matching predicate: (Any) -> Bool,
    in root: Any,
    visited: inout Set<ObjectIdentifier>
) -> Any? {
    autoreleasepool {
        let object = root as AnyObject
        if !visited.insert(ObjectIdentifier(object)).inserted {
            return nil
        }
        if predicate(root) {
            return root
        }
        for child in libraryAXChildren(root) {
            if let match = findLibraryAXDescendant(matching: predicate, in: child, visited: &visited) {
                return match
            }
        }
        return nil
    }
}

@MainActor
@discardableResult
private func pressLibraryAXButton(titled title: String, inside containerIdentifier: String, in root: Any) -> Bool {
    var containerVisited: Set<ObjectIdentifier> = []
    guard let container = findLibraryAXElement(identifier: containerIdentifier, in: root, visited: &containerVisited) else {
        return false
    }
    var buttonVisited: Set<ObjectIdentifier> = []
    guard let button = findLibraryAXDescendant(
        matching: { node in
            guard libraryAXStrings(node).contains(title) else { return false }
            if node is any NSAccessibilityButton { return true }
            if let ax = node as? any NSAccessibilityProtocol {
                return ax.accessibilityRole() == .button
            }
            return (node as AnyObject).accessibilityRole?() == .button
        },
        in: container,
        visited: &buttonVisited
    ) else {
        return false
    }
    if let axButton = button as? any NSAccessibilityButton {
        return axButton.accessibilityPerformPress()
    }
    if let ax = button as? any NSAccessibilityProtocol {
        return ax.accessibilityPerformPress()
    }
    return (button as AnyObject).accessibilityPerformPress?() == true
}

private func headerTags(from rawContent: String?) -> [String] {
    guard let firstLine = rawContent?.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first else {
        return []
    }
    return firstLine.split(whereSeparator: \.isWhitespace).map(String.init)
}

@MainActor
private func isLibraryAXEnabled(identifier: String, in root: Any) -> Bool? {
    var visited: Set<ObjectIdentifier> = []
    guard let element = findLibraryAXElement(identifier: identifier, in: root, visited: &visited) else {
        return nil
    }
    if let ax = element as? any NSAccessibilityProtocol {
        return ax.isAccessibilityEnabled()
    }
    return (element as AnyObject).isAccessibilityEnabled?() ?? true
}

@MainActor
private func setLibraryAXTextValue(_ value: String, identifier: String, in window: NSWindow) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    guard let field = findLibraryAXElement(identifier: identifier, in: window, visited: &visited) as? NSTextField else {
        return false
    }
    return editTextField(field, in: window, value: value)
}

@MainActor
private func focusLibrarySearch(in window: NSWindow) throws {
    let root = try #require(window.contentView as? LibrarySplitRootView)
    let search = try #require(root.editableField(AXID.Library.searchField))
    try #require(window.makeFirstResponder(search))
    let editor = try #require(search.currentEditor() as? NSTextView)
    #expect(window.firstResponder === editor)
}

extension AppShortcutsTests {
    @Suite(.serialized)
    @MainActor
    struct LibraryWindowTests {
        nonisolated private static let suitePrefix = "dev.codingrewind.qa.library-window"

        init() {
            _ = AppShortcutsTests.defaults
        }

        private func makeTestRoot() throws -> URL {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let dir = repoRoot.appendingPathComponent(".test-data/test-library-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        nonisolated private static func cleanSuite(_ suiteName: String, defaults: UserDefaults? = nil) {
            defaults?.removePersistentDomain(forName: suiteName)
            _ = CFPreferencesAppSynchronize(suiteName as CFString)
            let plistURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plistURL)
        }

        private struct LibraryHarness {
            let dir: URL
            let suiteID: String
            let wasEnhancedAXEnabled: Bool
            let coordinator: AppCoordinator
            let delegate: CodingRewindAppDelegate
            let shortcuts: AppShortcuts
            let hudPanel: QuickPeekHUDPanel
            let controller: LibraryWindowController

            @MainActor
            func tearDown() {
                controller.unmountContentIfNeeded()
                controller.close()
                hudPanel.orderOut(nil)
                let setEnhancedSelector = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
                if NSApplication.shared.responds(to: setEnhancedSelector) {
                    _ = NSApplication.shared.perform(setEnhancedSelector, with: NSNumber(value: wasEnhancedAXEnabled))
                }
                shortcuts.stop()
                NSApplication.shared.mainMenu = nil
                LibraryWindowMockURLProtocol.unregister(suiteID: suiteID)
                try? FileManager.default.removeItem(at: dir)
            }
        }

        private func makeHarness(
            server: LibraryWindowMockServer,
            language: AppLanguage = .zhHans,
            lockedCardIDs: [String] = []
        ) throws -> LibraryHarness {
            let getEnhancedSelector = Selector(("accessibilityEnhancedUserInterfaceAttribute"))
            let setEnhancedSelector = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
            let wasEnhancedAXEnabled: Bool = {
                guard NSApplication.shared.responds(to: getEnhancedSelector),
                      let unmanaged = NSApplication.shared.perform(getEnhancedSelector) else {
                    return false
                }
                return (unmanaged.takeUnretainedValue() as? NSNumber)?.boolValue ?? false
            }()
            if NSApplication.shared.responds(to: setEnhancedSelector) {
                _ = NSApplication.shared.perform(setEnhancedSelector, with: NSNumber(value: true))
            }

            let dir = try makeTestRoot()
            let suiteID = UUID().uuidString.lowercased()

            LibraryWindowMockURLProtocol.register(suiteID: suiteID) { req, body in
                server.handle(req, body)
            }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LibraryWindowMockURLProtocol.self]
            let client = MemosClient(session: URLSession(configuration: config))

            let paths = try StoragePaths(
                dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
                antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
            )
            if !lockedCardIDs.isEmpty {
                let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .antigravity)
                _ = try store.submit(prompt: "Locked library clip", cardIDs: lockedCardIDs, markSynthesized: false)
            }
            let env: [String: String] = [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1",
                StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).librarywin.mock.local",
                StoragePaths.memosTokenEnvironmentKey: "qa-library-token"
            ]
            let coordinator = try AppCoordinator(
                paths: paths,
                environment: env,
                memosClient: client,
                capturer: LibraryWindowUnusedCapturer(),
                language: language
            )
            let delegate = CodingRewindAppDelegate()
            delegate.coordinator = coordinator
            let shortcuts = AppShortcuts(language: language) { delegate.perform($0) }
            let hudPanel = QuickPeekHUDPanel(coordinator: coordinator, shortcuts: shortcuts) { delegate.perform($0) }
            let controller = LibraryWindowController(
                coordinator: coordinator,
                language: language,
                onCommand: { delegate.perform($0) }
            )
            delegate.hudPanel = hudPanel
            delegate.libraryWindowController = controller

            return LibraryHarness(
                dir: dir,
                suiteID: suiteID,
                wasEnhancedAXEnabled: wasEnhancedAXEnabled,
                coordinator: coordinator,
                delegate: delegate,
                shortcuts: shortcuts,
                hudPanel: hudPanel,
                controller: controller
            )
        }

        @Test func cachedPresentationRetainsDisclosureAndConsumesCoveredSearch() async throws {
            let harness = try makeHarness(server: makeSeededServer().server)
            defer { harness.tearDown() }
            let c = harness.coordinator
            let context = CaptureContext(sessionTitle: "Test", prompt: "Prompt",
                                         recentTurns: [.init(role: "user", text: "Earlier")])
            let now = Date()
            let records = ["first", "second"].map {
                SnippetRecord(id: $0, status: .ready, sourcePlatform: "chatgpt", sourceTitle: "ChatGPT",
                              verbatimText: $0, createdAt: now, dataOrigin: .remote, conversationContext: context)
            }
            let url = try #require(c.paths.resolveMemosBaseURL(environment: c.environment))
            let token = try #require(c.environment[StoragePaths.memosTokenEnvironmentKey])
            try LibraryCache(fileURL: c.paths.libraryCacheFileURL).save(snippets: records, places: [], baseURL: url,
                                                                        token: token, syncedAt: now)
            c.libraryFocusedClipID = "first"
            harness.controller.presentAndFocus()
            #expect(c.libraryRecords?.map(\.id) == ["first", "second"])
            let window = try #require(harness.controller.window)
            let root = try #require(window.contentView)
            try await flushAppKitUpdates()
            func turns() throws -> RewindButton {
                try #require(root.control(RewindButton.self, identifiedBy: AXID.Library.Inspector.toggleTurns))
            }
            let toggle = try turns()
            #expect(toggle.isAccessibilityExpanded())
            #expect(toggle.accessibilityPerformPress())
            c.cardDetailStates["first"] = .loaded(.init(context: context, notes: [], isCompleteFromServer: true))
            try await flushAppKitUpdates()
            #expect(try !turns().isAccessibilityExpanded())
            c.libraryFocusedClipID = "second"
            try await flushAppKitUpdates()
            #expect(try turns().isAccessibilityExpanded())
            let search = try #require(root.editableField(AXID.Library.searchField))
            let event = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 3,
                                                characters: "f", modifiers: .command)
            c.placePicker = PlacePickerState(targetID: "second", query: "")
            #expect(window.performKeyEquivalent(with: event))
            try await flushAppKitUpdates()
            #expect(search.currentEditor() == nil)
            c.closePlacePicker()
            try await flushAppKitUpdates()
            #expect(search.currentEditor() == nil)
            #expect(window.performKeyEquivalent(with: event))
            try await flushAppKitUpdates()
            #expect(search.currentEditor() != nil)
        }

        @Test func repeatedTensionRowsRebindFocusAndShareExpansion() async throws {
            let harness = try makeHarness(server: makeSeededServer().server)
            defer { harness.tearDown() }
            let c = harness.coordinator
            let now = Date()
            c.libraryRecords = ["a", "b", "c"].map { id in
                SnippetRecord(id: id, status: .ready, sourcePlatform: "chatgpt", title: id, sourceTitle: "ChatGPT",
                    verbatimText: "Excerpt \(id)", createdAt: now, dataOrigin: .offlinePending,
                    links: id == "a" ? [.init(kind: .contradicts, targetID: "b"), .init(kind: .contradicts, targetID: "c")] : [])
            }
            c.libraryScope = .tensions
            c.libraryLayoutMode = .readingStrip
            c.libraryFocusedClipID = "b"
            harness.controller.presentAndFocus()
            let window = try #require(harness.controller.window)
            try await flushAppKitUpdates()
            let groups = c.libraryProjection.tensions.filter { $0.kind == .contradiction }
            try #require(groups.count == 2)
            let first = groups[0].id
            let second = groups[1].id
            typealias ID = AXID.Library
            func row(_ scope: String) -> ClipSurface? {
                var visited = Set<ObjectIdentifier>()
                return findLibraryAXElement(identifier: ID.readingStripRow("a", scopeID: scope),
                                            in: window, visited: &visited) as? ClipSurface
            }
            let original = try #require(row(first))
            let sibling = try #require(row(second))
            #expect(original !== sibling)
            #expect(original.accessibilityPerformPress())
            try await flushAppKitUpdates()
            #expect(c.libraryFocusedClipID == "a")
            #expect(row(first) === original && row(second) === sibling)
            #expect(sibling.accessibilityPerformPress())
            try await flushAppKitUpdates()
            for group in [first, second] {
                #expect(hasLibraryAXIdentifier(ID.readingStripExpanded("a", scopeID: group), in: window))
                #expect(!hasLibraryAXIdentifier(ID.readingStripFocus("a", scopeID: group), in: window))
            }
            let expanded = try #require(row(first))
            await c.handleLibraryIntent(.focusClip("b"))
            try await flushAppKitUpdates()
            #expect(row(first) === expanded)
            #expect(hasLibraryAXIdentifier(ID.readingStripFocus("a", scopeID: first), in: window))
            #expect(expanded.accessibilityPerformPress())
            try await flushAppKitUpdates()
            #expect(c.libraryFocusedClipID == "a")
            #expect(hasLibraryAXIdentifier(ID.readingStripExpanded("a", scopeID: second), in: window))
            c.librarySearchText = "missing"
            try await flushAppKitUpdates()
            c.librarySearchText = ""
            try await flushAppKitUpdates()
            #expect(!hasLibraryAXIdentifier(ID.readingStripExpanded("a", scopeID: first), in: window))
        }

        @Test func virtualizedRowsAndInspectorRefreshVerbatimBytes() async throws {
            let harness = try makeHarness(server: makeSeededServer().server)
            defer { harness.tearDown() }
            try #require(LibraryRendering.windowed)
            let c = harness.coordinator
            let now = Date()
            let id = "rw-normalization"
            let nfd = "cafe\u{301}", nfc = "caf\u{E9}"
            var copied: [UInt8] = []
            c.onCopyText = { copied = Array($0.utf8) }
            c.libraryFocusedClipID = id
            func record(_ text: String) -> SnippetRecord {
                SnippetRecord(id: id, status: .ready, sourcePlatform: "chatgpt", title: "Clip",
                              sourceTitle: "ChatGPT", sourceURL: "conversation://shared", verbatimText: text,
                              createdAt: now, dataOrigin: .offlinePending)
            }
            func shows(_ text: String, in view: NSView) -> Bool {
                if let field = view as? NSTextField, field.stringValue.utf8.elementsEqual(text.utf8) { return true }
                return view.subviews.contains { shows(text, in: $0) }
            }
            c.libraryRecords = [record(nfd)]
            harness.controller.presentAndFocus()
            let root = try #require(harness.controller.window?.contentView as? LibrarySplitRootView)
            for mode in LibraryLayoutMode.allCases {
                c.libraryLayoutMode = mode
                let identifier = switch mode {
                case .bentoCards: AXID.Library.card(id)
                case .readingStrip: AXID.Library.readingStripRow(id)
                case .sessionTimeline: AXID.Library.sessionCard(id)
                }
                for text in [nfd, nfc] {
                    // Mutate in place so Observation delivers even canonically equal strings to the root.
                    c.libraryRecords?[0] = record(text)
                    try await flushAppKitUpdates()
                    var visited = Set<ObjectIdentifier>()
                    let row = try #require(findLibraryAXElement(identifier: identifier, in: root, visited: &visited) as? ClipSurface)
                    #expect(shows(text, in: row), "\(mode)")
                    copied.removeAll()
                    #expect(pressLibraryAXElement(identifier: AXID.Library.Inspector.copyExcerpt, in: root))
                    #expect(copied == Array(text.utf8), "\(mode)")
                }
            }
        }

        @Test func keyboardJumpMountsBothEndsOfEachLayoutAndRollback() async throws {
            let harness = try makeHarness(server: makeSeededServer().server)
            defer { harness.tearDown() }
            let c = harness.coordinator
            let now = Date()
            let records = (0..<64).map { i in
                SnippetRecord(id: "row-\(i)", status: .ready, sourcePlatform: "chatgpt", title: "Clip \(i)",
                              sourceTitle: "ChatGPT", sourceURL: "conversation://shared", verbatimText: "Excerpt \(i)",
                              createdAt: now.addingTimeInterval(-Double(i)), dataOrigin: .offlinePending)
            }
            c.libraryRecords = records
            let first = records[0].id
            let last = records[63].id
            c.libraryFocusedClipID = first
            harness.controller.presentAndFocus()
            let window = try #require(harness.controller.window)
            let flag = "CODING_REWIND_NO_LIBRARY_VIRTUALIZATION"
            let saved = ProcessInfo.processInfo.environment[flag]
            defer { if let saved { setenv(flag, saved, 1) } else { unsetenv(flag) } }
            for mode in LibraryLayoutMode.allCases {
                c.libraryLayoutMode = mode
                c.libraryFocusedClipID = first
                try await flushAppKitUpdates()
                func mounted(_ id: String) -> Bool {
                    let identifier = switch mode {
                    case .bentoCards: AXID.Library.card(id)
                    case .readingStrip: AXID.Library.readingStripRow(id)
                    case .sessionTimeline: AXID.Library.sessionCard(id)
                    }
                    return hasLibraryAXIdentifier(identifier, in: window)
                }
                #expect(mounted(first) && !mounted(last))
                await c.handleLibraryIntent(.stepFocus(delta: 63))
                try await flushAppKitUpdates()
                #expect(c.libraryFocusedClipID == last)
                #expect(mounted(last) && !mounted(first))
                c.applyFilter(.searchLibrary("Excerpt 63"))
                try await flushAppKitUpdates()
                #expect(c.libraryProjection.visibleItems.map(\.id) == [last])
                #expect(mounted(last))
                c.applyFilter(.searchLibrary(""))
                try await flushAppKitUpdates()
                await c.handleLibraryIntent(.focusClip(first))
                try await flushAppKitUpdates()
                #expect(mounted(first) && !mounted(last))
                c.libraryRecords = Array(records.prefix(6))
                setenv(flag, "1", 1)
                try await flushAppKitUpdates()
                #expect(records.prefix(6).allSatisfy { mounted($0.id) })
                unsetenv(flag)
                c.libraryRecords = records
                try await flushAppKitUpdates()
                #expect(mounted(first) && !mounted(last))
            }
        }

        private func makeSeededServer(
            now: Date = Date(),
            chatExcerpt: String = "Hot ChatGPT excerpt inheriting session place."
        ) throws -> (
            server: LibraryWindowMockServer,
            projectRef: PlaceRef,
            topicRef: PlaceRef
        ) {
            let projectRef = try #require(PlaceRef(tag: "project/paper-02"))
            let topicRef = try #require(PlaceRef(tag: "topic/swift"))
            let projectPlace = PlaceRecord(ref: projectRef, title: "Paper 02", aliases: ["论文02", "embodiment"])
            let topicPlace = PlaceRecord(ref: topicRef, title: "Swift Concurrency", aliases: ["actor"])

            let nowISO = MemosWireFormat.formatISO8601UTC(now)
            let hotChatISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1800))
            let hotGemISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-3600))
            let oldAGISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-5 * 86400))
            let oldGemISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-8 * 86400))
            let archivedISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-12 * 86400))

            let memos: [String: MemoWireDTO] = [
                "pl-p-paper-02": MemoWireDTO(
                    name: "memos/pl-p-paper-02",
                    content: MemosWireFormat.formatPlaceMemo(projectPlace),
                    createTime: oldGemISO
                ),
                "pl-t-swift": MemoWireDTO(
                    name: "memos/pl-t-swift",
                    content: MemosWireFormat.formatPlaceMemo(topicPlace),
                    createTime: oldGemISO
                ),
                "clip-hot-chatgpt": MemoWireDTO(
                    name: "memos/clip-hot-chatgpt",
                    content: "#rewind/ready #source/chatgpt\n\n> **Title:** ChatGPT Hot Unplaced\n> **Source:** [ChatGPT](https://chatgpt.com/c/sess-shared) · \(hotChatISO)\n\n\(chatExcerpt)",
                    createTime: hotChatISO
                ),
                "clip-hot-gemini": MemoWireDTO(
                    name: "memos/clip-hot-gemini",
                    content: "#rewind/ready #source/gemini\n\n> **Title:** Gemini Hot Unplaced\n> **Keywords:** actor\n> **Source:** [Gemini](https://gemini.google.com/app/gem-1) · \(hotGemISO)\n\nHot Gemini excerpt discussing actor isolation.",
                    createTime: hotGemISO
                ),
                "clip-old-ag": MemoWireDTO(
                    name: "memos/clip-old-ag",
                    content: "#rewind/ready #source/antigravity #project/paper-02\n\n> **Title:** Older AG Placed\n> **Source:** [Antigravity](conversation://ag-sess-99) · \(oldAGISO)\n\nOlder >72h Antigravity design note.",
                    createTime: oldAGISO
                ),
                "clip-old-gemini": MemoWireDTO(
                    name: "memos/clip-old-gemini",
                    content: "#rewind/ready #source/gemini #project/paper-02\n\n> **Title:** Older Gemini Placed\n> **Source:** [Gemini](https://gemini.google.com/app/sess-shared-gem) · \(oldGemISO)\n\nOlder >72h Gemini reference.",
                    createTime: oldGemISO
                ),
                "clip-old-chatgpt-placed": MemoWireDTO(
                    name: "memos/clip-old-chatgpt-placed",
                    content: "#rewind/ready #source/chatgpt #project/paper-02\n\n> **Title:** ChatGPT Session Anchor\n> **Source:** [ChatGPT](https://chatgpt.com/c/sess-shared) · \(oldAGISO)\n\nPlaced sibling in shared ChatGPT session.",
                    createTime: oldAGISO
                ),
                "clip-archived-ag": MemoWireDTO(
                    name: "memos/clip-archived-ag",
                    content: "#rewind/synthesized #source/antigravity #topic/swift\n\n> **Title:** Archived AG Summary\n> **Source:** [Antigravity](conversation://ag-arch-1) · \(archivedISO)\n\nArchived Antigravity snippet.",
                    createTime: archivedISO
                )
            ]

            let server = LibraryWindowMockServer(memos: memos, isoNow: nowISO)
            return (server, projectRef, topicRef)
        }

        @Test("Window lifecycle mounts lazily, sets minSize, clears non-text firstResponder, and unmounts on orderOut/close")
        func windowLifecycleAndOffscreenUnmount() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .zhHans)
            defer { harness.tearDown() }

            let window = try #require(harness.controller.window)
            #expect(harness.controller.isContentMounted == false)
            #expect(window.contentView?.subviews.isEmpty == true)
            #expect(window.minSize == NSSize(width: 980, height: 640))

            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            #expect(harness.controller.isContentMounted == true)
            #expect(window.isVisible)
            weak var mountedRoot = window.contentView as? LibrarySplitRootView
            #expect(mountedRoot != nil)
            #expect(!(window.firstResponder is NSTextView))
            #expect(window.firstResponder == nil || window.firstResponder === window)

            window.orderOut(nil)
            try await flushAppKitUpdates()
            #expect(harness.controller.isContentMounted == false)
            #expect(!window.isVisible)
            #expect(mountedRoot == nil)
            #expect(window.contentView?.subviews.isEmpty == true)

            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            #expect(harness.controller.isContentMounted == true)
            #expect(window.isVisible)
            mountedRoot = window.contentView as? LibrarySplitRootView
            #expect(mountedRoot != nil)
            try focusLibrarySearch(in: window)

            window.close()
            try await flushAppKitUpdates()
            #expect(harness.controller.isContentMounted == false)
            #expect(!window.isVisible)
            #expect(mountedRoot == nil)

            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            #expect(harness.controller.isContentMounted == true)
            #expect(window.isVisible)
            #expect(window.contentView is LibrarySplitRootView)
        }

        @Test("Three-pane scope switching updates visibleItems and preserves non-nil inspectedItem across all non-empty scopes")
        func threePaneScopeAndInspectorContinuity() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let expectedCounts: [(LibraryScope, [String])] = [
                (.all, ["clip-hot-chatgpt", "clip-hot-gemini", "clip-old-ag", "clip-old-chatgpt-placed", "clip-old-gemini"]),
                (.unplacedInbox, ["clip-hot-chatgpt", "clip-hot-gemini"]),
                (.hot72Hours, ["clip-hot-chatgpt", "clip-hot-gemini"]),
                (.source(.geminiWeb), ["clip-hot-gemini", "clip-old-gemini"]),
                (.source(.antigravity), ["clip-old-ag"]),
                (.source(.chatGPTApp), ["clip-hot-chatgpt", "clip-old-chatgpt-placed"]),
                (.place(seeded.projectRef), ["clip-old-ag", "clip-old-chatgpt-placed", "clip-old-gemini"]),
                (.archived, ["clip-archived-ag"])
            ]

            for (scope, expectedIDs) in expectedCounts {
                await harness.coordinator.handleLibraryIntent(.selectScope(scope))
                try await flushAppKitUpdates()
                let projection = harness.coordinator.libraryProjection
                #expect(Set(projection.visibleItems.map(\.id)) == Set(expectedIDs))
                #expect(projection.visibleItems.count == expectedIDs.count)
                #expect(projection.inspectedItem != nil)
            }
        }

        @Test("Layout switching, keyboard shortcuts, closed-vocabulary inbox triage, and NSTextView guard")
        func layoutSwitchingAndKeyboardShortcuts() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            #expect(harness.coordinator.libraryLayoutMode == .bentoCards)
            #expect(harness.coordinator.isLibraryInspectorPresented == true)

            let opt2 = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 19,
                characters: "2",
                charactersIgnoringModifiers: "2",
                modifiers: [.option]
            )
            #expect(autoreleasepool { window.performKeyEquivalent(with: opt2) })
            #expect(try await waitForState { harness.coordinator.libraryLayoutMode == .sessionTimeline })

            let opt1 = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 18,
                characters: "1",
                charactersIgnoringModifiers: "1",
                modifiers: [.option]
            )
            #expect(autoreleasepool { window.performKeyEquivalent(with: opt1) })
            #expect(try await waitForState { harness.coordinator.libraryLayoutMode == .bentoCards })

            let cmdI = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 34,
                characters: "i",
                charactersIgnoringModifiers: "i",
                modifiers: [.command]
            )
            #expect(autoreleasepool { window.performKeyEquivalent(with: cmdI) })
            #expect(harness.coordinator.isLibraryInspectorPresented == false)
            #expect(autoreleasepool { window.performKeyEquivalent(with: cmdI) })
            #expect(harness.coordinator.isLibraryInspectorPresented == true)

            let visibleAllIDs = harness.coordinator.libraryProjection.visibleItems.map(\.id)
            #expect(visibleAllIDs.count >= 2)
            #expect(harness.coordinator.libraryProjection.inspectedItem?.id == visibleAllIDs[0])

            let keyJ = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 38, characters: "j")
            let keyK = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 40, characters: "k")
            autoreleasepool { window.keyDown(with: keyJ) }
            #expect(try await waitForState { harness.coordinator.libraryFocusedClipID == visibleAllIDs[1] })
            autoreleasepool { window.keyDown(with: keyK) }
            #expect(try await waitForState { harness.coordinator.libraryFocusedClipID == visibleAllIDs[0] })

            await harness.coordinator.handleLibraryIntent(.selectScope(.unplacedInbox))
            try await flushAppKitUpdates()
            let inboxBefore = harness.coordinator.libraryProjection
            #expect(inboxBefore.visibleItems.map(\.id) == ["clip-hot-chatgpt", "clip-hot-gemini"])
            #expect(inboxBefore.inspectedItem?.id == "clip-hot-chatgpt")
            #expect(inboxBefore.inspectedItem?.suggestedPlaces.first?.place.ref == seeded.projectRef)
            #expect(harness.coordinator.triagedInSessionCount == 0)

            let key1 = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 18, characters: "1")
            autoreleasepool { window.keyDown(with: key1) }
            #expect(try await waitForState {
                harness.coordinator.triagedInSessionCount == 1
                    && harness.coordinator.libraryProjection.visibleItems.map(\.id) == ["clip-hot-gemini"]
            })

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-hot-gemini"))
            try await flushAppKitUpdates()
            #expect(harness.coordinator.libraryProjection.inspectedItem?.suggestedPlaces.first?.place.ref == seeded.topicRef)

            let returnKey = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 36, characters: "\r")
            autoreleasepool { window.keyDown(with: returnKey) }
            #expect(try await waitForState {
                harness.coordinator.triagedInSessionCount == 2
                    && harness.coordinator.libraryProjection.visibleItems.isEmpty
            })

            await harness.coordinator.handleLibraryIntent(.selectScope(.all))
            try await flushAppKitUpdates()
            let allIDsBeforeTextFocus = harness.coordinator.libraryProjection.visibleItems.map(\.id)
            #expect(allIDsBeforeTextFocus.count >= 2)
            await harness.coordinator.handleLibraryIntent(.focusClip(allIDsBeforeTextFocus[0]))

            try focusLibrarySearch(in: window)
            #expect(window.firstResponder is NSTextView)

            let focusedBefore = harness.coordinator.libraryFocusedClipID
            let triagedBefore = harness.coordinator.triagedInSessionCount
            autoreleasepool {
                window.keyDown(with: keyJ)
                window.keyDown(with: keyK)
                window.keyDown(with: key1)
            }
            try await flushAppKitUpdates()
            #expect(harness.coordinator.libraryFocusedClipID == focusedBefore)
            #expect(harness.coordinator.triagedInSessionCount == triagedBefore)
        }

        @Test("Live language switching relocalizes window title and labels while Dock reopen opens Library independently of HUD")
        func liveLanguageSwitchingAndDockReopen() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .zhHans)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            let appearanceSuite = "dev.codingrewind.qa.shortcuts.library-window"
            let defaults = try #require(UserDefaults(suiteName: appearanceSuite))
            Self.cleanSuite(appearanceSuite, defaults: defaults)
            defer { Self.cleanSuite(appearanceSuite, defaults: defaults) }
            let appearance = AppAppearancePreferences(
                defaults: defaults,
                applyPolicy: { _ in true },
                preferredLanguagesProvider: { ["zh-Hans-CN"] }
            )
            appearance.onEffectiveLanguageChange = { [weak coordinator = harness.coordinator, weak controller = harness.controller, weak shortcuts = harness.shortcuts] lang in
                coordinator?.setLanguage(lang)
                shortcuts?.language = lang
                controller?.updateLanguage(lang)
            }

            let window = try #require(harness.controller.window)
            #expect(window.title == "Coding Rewind 资料库")
            #expect(AppStrings.libraryLayoutTitle(.bentoCards, in: harness.coordinator.language) == "卡片墙")

            harness.controller.presentAndFocus()
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(try await waitForState {
                hasLibraryAXText("全部片段", in: window)
            })

            appearance.setLanguagePreference(.en)
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(harness.coordinator.language == .en)
            #expect(window.title == "Coding Rewind Library")
            #expect(AppStrings.libraryLayoutTitle(.bentoCards, in: harness.coordinator.language) == "Cards")
            #expect(AppStrings.libraryLayoutTitle(.sessionTimeline, in: harness.coordinator.language) == "Sessions")
            #expect(AppStrings.libraryScopeTitle(.all, placeTitle: { harness.coordinator.placeTitle(for: $0) }, in: .en) == "All Clips")
            #expect(try await waitForState {
                hasLibraryAXText("All Clips", in: window)
            })

            window.close()
            try await flushAppKitUpdates()
            #expect(!window.isVisible)
            #expect(!harness.hudPanel.isVisible)

            let reopened = harness.delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false)
            #expect(reopened == true)
            #expect(try await waitForState {
                window.isVisible && harness.controller.isContentMounted
            })
            #expect(!harness.hudPanel.isVisible)

            #expect(ShortcutAction.toggleHUD.command == .toggleHUD)
            harness.delegate.perform(.toggleHUD)
            try await flushAppKitUpdates()
            #expect(harness.hudPanel.isVisible)
            #expect(window.isVisible)

            harness.delegate.perform(.toggleHUD)
            try await flushAppKitUpdates()
            #expect(!harness.hudPanel.isVisible)
            #expect(window.isVisible)
        }

        @Test func draftCardAbsorbsClicksAndBackdropDismisses() async throws {
            let harness = try makeHarness(server: makeSeededServer().server, language: .en)
            defer { harness.tearDown() }
            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            await harness.coordinator.handleLibraryIntent(.stageAndOpenHandoff(clipIDs: ["clip-hot-chatgpt"]))
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            let root = try #require(window.contentView)
            let split = try #require(root.subviews.first as? NSSplitView)
            let workspace = try #require(split.arrangedSubviews.dropFirst().first)
            let draft = try #require(harness.coordinator.conversationDraft)
            let parent = try #require(root.superview)
            func click(_ x: CGFloat) throws {
                let point = workspace.convert(NSPoint(x: x, y: workspace.bounds.midY), to: nil)
                let hit = try #require(root.hitTest(parent.convert(point, from: nil)))
                let event = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 1,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                hit.mouseDown(with: event)
            }
            try click(28) // Six points inside the card's padding.
            #expect(harness.coordinator.conversationDraft == draft)
            try click(10)
            #expect(harness.coordinator.conversationDraft == nil)
        }

        @Test("Related clips merge handoff stages hot and >72h clips into in-place draft without popping HUD")
        func relatedClipsMergeHandoff() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            #expect(window.isVisible)
            #expect(!harness.hudPanel.isVisible)

            let clipIDs = ["clip-hot-chatgpt", "clip-old-ag"]
            await harness.coordinator.handleLibraryIntent(.stageAndOpenHandoff(clipIDs: clipIDs))
            try await flushAppKitUpdates()

            #expect(harness.coordinator.checkedCardIDs == Set(clipIDs))
            let draft = try #require(harness.coordinator.conversationDraft)
            #expect(Set(draft.cardIDs) == Set(clipIDs))
            #expect(draft.text.contains("clip-hot-chatgpt"))
            #expect(draft.text.contains("clip-old-ag"))
            #expect(draft.text.contains("Hot ChatGPT excerpt inheriting session place."))
            #expect(draft.text.contains("Older >72h Antigravity design note."))
            #expect(!harness.hudPanel.isVisible)
            #expect(window.isVisible)

            harness.delegate.perform(.launchConversation)
            try await flushAppKitUpdates()
            #expect(!harness.hudPanel.isVisible)
            #expect(window.isVisible)
        }

        @Test("Miniaturize and NSApplication hide unmount native content, while deminiaturize and unhide remount")
        func miniaturizeAndHideUnmountContent() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            let window = try #require(harness.controller.window)
            #expect(window.isVisible)
            #expect(harness.controller.isContentMounted)

            harness.controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
            #expect(!harness.controller.isContentMounted)

            harness.controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
            #expect(harness.controller.isContentMounted)

            NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApplication.shared)
            #expect(!harness.controller.isContentMounted)

            NotificationCenter.default.post(name: NSApplication.didUnhideNotification, object: NSApplication.shared)
            #expect(harness.controller.isContentMounted)
        }

        @Test("Library inspector renders metadata lines, toggles inline editor, saves via updateMetadata preserving Places, resets on clip switch, and respects lock")
        func inspectorInlineMetadataEditSaveResetAndLock() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(
                server: seeded.server,
                language: .en,
                lockedCardIDs: ["clip-hot-gemini"]
            )
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            await harness.coordinator.handleLibraryIntent(.focusClip("clip-old-ag"))
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.editMetadata", in: window)
            })
            #expect(isLibraryAXEnabled(identifier: "library.inspector.editMetadata", in: window) == true)

            #expect(pressLibraryAXElement(identifier: "library.inspector.editMetadata", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata", in: window)
            })
            #expect(hasLibraryAXIdentifier("library.inspector.metadata.title", in: window))
            #expect(hasLibraryAXIdentifier("library.inspector.metadata.session", in: window))
            #expect(hasLibraryAXIdentifier("library.inspector.metadata.context", in: window))
            #expect(hasLibraryAXIdentifier("library.inspector.metadata.keywords", in: window))
            #expect(hasLibraryAXIdentifier("library.inspector.metadata.tags", in: window))
            #expect(isLibraryAXEnabled(identifier: "library.inspector.metadata.save", in: window) == false)

            #expect(setLibraryAXTextValue("#rewind/ready", identifier: "library.inspector.metadata.tags", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata.error", in: window)
            })
            #expect(isLibraryAXEnabled(identifier: "library.inspector.metadata.save", in: window) == false)

            #expect(setLibraryAXTextValue("Library Updated Title", identifier: "library.inspector.metadata.title", in: window))
            #expect(setLibraryAXTextValue("Design Review", identifier: "library.inspector.metadata.session", in: window))
            #expect(setLibraryAXTextValue("Key library architecture note", identifier: "library.inspector.metadata.context", in: window))
            #expect(setLibraryAXTextValue("library, inspector", identifier: "library.inspector.metadata.keywords", in: window))
            #expect(setLibraryAXTextValue("architecture", identifier: "library.inspector.metadata.tags", in: window))
            #expect(try await waitForState {
                !hasLibraryAXIdentifier("library.inspector.metadata.error", in: window)
                    && isLibraryAXEnabled(identifier: "library.inspector.metadata.save", in: window) == true
            })

            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.save", in: window))
            #expect(try await waitForState {
                !hasLibraryAXIdentifier("library.inspector.metadata", in: window)
                    && harness.coordinator.libraryProjection.inspectedItem?.metadataTitle == "Library Updated Title"
            })

            let updatedItem = try #require(harness.coordinator.libraryProjection.inspectedItem)
            #expect(updatedItem.id == "clip-old-ag")
            #expect(updatedItem.title == "Library Updated Title")
            #expect(updatedItem.metadataTitle == "Library Updated Title")
            #expect(updatedItem.sessionTopic == "Design Review")
            #expect(updatedItem.contextSummary == "Key library architecture note")
            #expect(updatedItem.keywords == ["library", "inspector"])
            #expect(updatedItem.customTags == ["architecture"])
            #expect(updatedItem.places == [seeded.projectRef])
            #expect(updatedItem.verbatimMarkdown == "Older >72h Antigravity design note.")

            #expect(try await waitForState {
                hasLibraryAXText("Design Review", in: window)
                    && hasLibraryAXText("Key library architecture note", in: window)
                    && hasLibraryAXText("#architecture", in: window)
            })

            #expect(pressLibraryAXElement(identifier: "library.inspector.editMetadata", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata", in: window)
            })

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-hot-gemini"))
            #expect(try await waitForState {
                harness.coordinator.libraryProjection.inspectedItem?.id == "clip-hot-gemini"
                    && !hasLibraryAXIdentifier("library.inspector.metadata", in: window)
            })
            #expect(isLibraryAXEnabled(identifier: "library.inspector.editMetadata", in: window) == false)

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-old-ag"))
            #expect(try await waitForState {
                harness.coordinator.libraryProjection.inspectedItem?.id == "clip-old-ag"
                    && isLibraryAXEnabled(identifier: "library.inspector.editMetadata", in: window) == true
                    && !hasLibraryAXIdentifier("library.inspector.colorPill", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.editMetadata", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata.color.blue", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.color.blue", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata.color.clear", in: window)
                    && isLibraryAXEnabled(identifier: "library.inspector.metadata.save", in: window) == true
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.save", in: window))
            #expect(try await waitForState {
                !hasLibraryAXIdentifier("library.inspector.metadata", in: window)
                    && harness.coordinator.libraryProjection.inspectedItem?.color == .blue
                    && hasLibraryAXIdentifier("library.inspector.colorPill", in: window)
            })
            let coloredItem = try #require(harness.coordinator.libraryProjection.inspectedItem)
            #expect(coloredItem.customTags == ["architecture"])
            #expect(coloredItem.places == [seeded.projectRef])

            await harness.coordinator.handleLibraryIntent(.setLayoutMode(.sessionTimeline))
            try await flushAppKitUpdates()
            #expect(hasLibraryAXIdentifier("library.sessionTimeline", in: window))

            #expect(pressLibraryAXElement(identifier: "library.inspector.editMetadata", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata.color.clear", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.color.clear", in: window))
            #expect(try await waitForState {
                !hasLibraryAXIdentifier("library.inspector.metadata.color.clear", in: window)
                    && isLibraryAXEnabled(identifier: "library.inspector.metadata.save", in: window) == true
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.save", in: window))
            #expect(try await waitForState {
                !hasLibraryAXIdentifier("library.inspector.metadata", in: window)
                    && harness.coordinator.libraryProjection.inspectedItem?.color == nil
                    && !hasLibraryAXIdentifier("library.inspector.colorPill", in: window)
            })
        }

        private func makeBatchPlaceServer(now: Date = Date()) throws -> (
            server: LibraryWindowMockServer,
            alphaRef: PlaceRef,
            betaRef: PlaceRef
        ) {
            let alphaRef = try #require(PlaceRef(tag: "project/alpha"))
            let betaRef = try #require(PlaceRef(tag: "topic/beta"))
            let alphaPlace = PlaceRecord(ref: alphaRef, title: "Alpha Project", aliases: ["alpha"])
            let betaPlace = PlaceRecord(ref: betaRef, title: "Beta Topic", aliases: ["beta"])

            let nowISO = MemosWireFormat.formatISO8601UTC(now)
            let c1ISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-600))
            let c2ISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1200))
            let c3ISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-5 * 86400))
            let placeISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-10 * 86400))

            let memos: [String: MemoWireDTO] = [
                alphaRef.memoID: MemoWireDTO(
                    name: "memos/\(alphaRef.memoID)",
                    content: MemosWireFormat.formatPlaceMemo(alphaPlace),
                    createTime: placeISO
                ),
                betaRef.memoID: MemoWireDTO(
                    name: "memos/\(betaRef.memoID)",
                    content: MemosWireFormat.formatPlaceMemo(betaPlace),
                    createTime: placeISO
                ),
                "clip-batch-1": MemoWireDTO(
                    name: "memos/clip-batch-1",
                    content: "#rewind/ready #source/chatgpt #project/alpha\n\n> **Title:** Batch Clip One\n> **Source:** [ChatGPT](https://chatgpt.com/c/batch-1) · \(c1ISO)\n\nFirst checked clip already in alpha.",
                    createTime: c1ISO
                ),
                "clip-batch-2": MemoWireDTO(
                    name: "memos/clip-batch-2",
                    content: "#rewind/ready #source/gemini\n\n> **Title:** Batch Clip Two\n> **Source:** [Gemini](https://gemini.google.com/app/batch-2) · \(c2ISO)\n\nSecond checked clip unplaced.",
                    createTime: c2ISO
                ),
                "clip-batch-3": MemoWireDTO(
                    name: "memos/clip-batch-3",
                    content: "#rewind/ready #source/antigravity\n\n> **Title:** Batch Clip Three\n> **Source:** [Antigravity](conversation://batch-3) · \(c3ISO)\n\nThird checked older clip unplaced.",
                    createTime: c3ISO
                )
            ]

            let server = LibraryWindowMockServer(memos: memos, isoNow: nowISO)
            return (server, alphaRef, betaRef)
        }

        @Test("Dock Batch Place button applies committed place to all checked hot and >72h cards")
        func batchPlaceDockButtonTagsAllCheckedCards() async throws {
            let seeded = try makeBatchPlaceServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            let targetIDs = ["clip-batch-1", "clip-batch-2", "clip-batch-3"]
            for id in targetIDs {
                await harness.coordinator.handleLibraryIntent(.toggleChecked(id))
            }
            #expect(Set(harness.coordinator.checkedActionableCardIDs) == Set(targetIDs))

            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.handoffDock", in: window)
            })
            #expect(pressLibraryAXButton(
                titled: AppStrings.libraryBatchPlaceButton(in: .en),
                inside: "library.handoffDock",
                in: window
            ))
            #expect(try await waitForState {
                harness.coordinator.placePicker != nil
                    && hasLibraryAXIdentifier("hud.placePicker.option.topic/beta", in: window)
            })

            #expect(pressLibraryAXElement(identifier: "hud.placePicker.option.topic/beta", in: window))
            let submission = try #require(window.contentView?.placePickerSubmission())
            await submission.value

            let itemsByID = Dictionary(uniqueKeysWithValues: harness.coordinator.libraryProjection.visibleItems.map { ($0.id, $0) })
            #expect(itemsByID["clip-batch-1"]?.places.contains(seeded.alphaRef) == true)
            #expect(itemsByID["clip-batch-1"]?.places.contains(seeded.betaRef) == true)
            #expect(itemsByID["clip-batch-2"]?.places.contains(seeded.betaRef) == true)
            #expect(itemsByID["clip-batch-3"]?.places.contains(seeded.betaRef) == true)
            for id in targetIDs {
                #expect(headerTags(from: seeded.server.memoContent(id: id)).contains("#topic/beta"))
            }
        }

        @Test("Pressing p with multiple checked cards applies committed place to every checked card")
        func batchPlaceKeyboardShortcutTagsAllCheckedCards() async throws {
            let seeded = try makeBatchPlaceServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            let targetIDs = ["clip-batch-1", "clip-batch-2", "clip-batch-3"]
            for id in targetIDs {
                await harness.coordinator.handleLibraryIntent(.toggleChecked(id))
            }
            await harness.coordinator.handleLibraryIntent(.focusClip("clip-batch-1"))
            try await flushAppKitUpdates()

            let keyP = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 35, characters: "p")
            autoreleasepool { window.keyDown(with: keyP) }
            #expect(try await waitForState {
                harness.coordinator.placePicker != nil
                    && hasLibraryAXIdentifier("hud.placePicker.option.topic/beta", in: window)
            })

            #expect(pressLibraryAXElement(identifier: "hud.placePicker.option.topic/beta", in: window))
            let submission = try #require(window.contentView?.placePickerSubmission())
            await submission.value

            let itemsByID = Dictionary(uniqueKeysWithValues: harness.coordinator.libraryProjection.visibleItems.map { ($0.id, $0) })
            #expect(itemsByID["clip-batch-1"]?.places.contains(seeded.betaRef) == true)
            #expect(itemsByID["clip-batch-2"]?.places.contains(seeded.betaRef) == true)
            #expect(itemsByID["clip-batch-3"]?.places.contains(seeded.betaRef) == true)
            for id in targetIDs {
                #expect(headerTags(from: seeded.server.memoContent(id: id)).contains("#topic/beta"))
            }
        }

        @Test("Batch Place offers partially assigned places and tags missing cards without duplicating on already-tagged cards")
        func batchPlacePartialAssignmentOffersPlaceAndAvoidsDuplication() async throws {
            let seeded = try makeBatchPlaceServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            let pairIDs = ["clip-batch-1", "clip-batch-2"]
            for id in pairIDs {
                await harness.coordinator.handleLibraryIntent(.toggleChecked(id))
            }
            await harness.coordinator.handleLibraryIntent(.focusClip("clip-batch-1"))

            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.handoffDock", in: window)
            })
            #expect(pressLibraryAXButton(
                titled: AppStrings.libraryBatchPlaceButton(in: .en),
                inside: "library.handoffDock",
                in: window
            ))
            #expect(try await waitForState {
                harness.coordinator.placePicker != nil
                    && hasLibraryAXIdentifier("hud.placePicker", in: window)
            })

            #expect(harness.coordinator.placePickerMatches.map(\.ref).contains(seeded.alphaRef))
            #expect(hasLibraryAXIdentifier("hud.placePicker.option.project/alpha", in: window))

            let pressedAlpha = pressLibraryAXElement(identifier: "hud.placePicker.option.project/alpha", in: window)
            #expect(pressedAlpha)
            if pressedAlpha {
                let submission = try #require(window.contentView?.placePickerSubmission())
                await submission.value
            }

            let itemsByID = Dictionary(uniqueKeysWithValues: harness.coordinator.libraryProjection.visibleItems.map { ($0.id, $0) })
            #expect(itemsByID["clip-batch-1"]?.places == [seeded.alphaRef])
            #expect(itemsByID["clip-batch-2"]?.places == [seeded.alphaRef])
            #expect(headerTags(from: seeded.server.memoContent(id: "clip-batch-1")).filter { $0.lowercased() == "#project/alpha" }.count == 1)
            #expect(headerTags(from: seeded.server.memoContent(id: "clip-batch-2")).filter { $0.lowercased() == "#project/alpha" }.count == 1)
            #expect(seeded.server.memoContent(id: "clip-batch-1")?.hasSuffix("First checked clip already in alpha.") == true)
        }

        @Test("Tensions scope, inspector knowledge links, superseded banner, link removal, role edit, and active-reading draft mode work end to end")
        func tensionsScopeInspectorLinksRoleEditAndActiveReadingDraft() async throws {
            let now = Date()
            let nowISO = MemosWireFormat.formatISO8601UTC(now)
            let t1 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-600))
            let t2 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1200))
            let t3 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1800))

            let memos: [String: MemoWireDTO] = [
                "clip-kg-claim": MemoWireDTO(
                    name: "memos/clip-kg-claim",
                    content: "#rewind/ready #source/antigravity #role/claim\n\n> **Title:** Blockquote Links Claim\n> **Link:** contradicts `clip-kg-old` · Conflicts with legacy local DB\n> **Link:** supersedes `clip-kg-old` · Replaces legacy design\n> **Source:** [Antigravity](conversation://kg-1) · \(t1)\n\nVerbatim claim body.",
                    createTime: t1
                ),
                "clip-kg-old": MemoWireDTO(
                    name: "memos/clip-kg-old",
                    content: "#rewind/ready #source/dsh #role/claim\n\n> **Title:** Legacy Local SQLite Claim\n> **Source:** [DSH](dsh-session://kg-2) · \(t2)\n\nVerbatim legacy body.",
                    createTime: t2
                ),
                "clip-kg-q": MemoWireDTO(
                    name: "memos/clip-kg-q",
                    content: "#rewind/ready #source/gemini #role/question\n\n> **Title:** Open Persistence Question\n> **Source:** [Gemini](https://gemini.google.com/app/kg-3) · \(t3)\n\nVerbatim question body.",
                    createTime: t3
                )
            ]

            let server = LibraryWindowMockServer(memos: memos, isoNow: nowISO)
            let harness = try makeHarness(server: server, language: .zhHans)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            #expect(hasLibraryAXIdentifier("library.scope.tensions", in: window))
            #expect(pressLibraryAXElement(identifier: "library.scope.tensions", in: window))
            #expect(try await waitForState {
                harness.coordinator.libraryScope == .tensions
                    && hasLibraryAXIdentifier("library.tensionsBanner", in: window)
            })

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-kg-old"))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.supersededBanner", in: window)
                    && hasLibraryAXIdentifier("library.inspector.rolePill", in: window)
                    && hasLibraryAXIdentifier("library.inspector.knowledgeLinks", in: window)
            })

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-kg-claim"))
            #expect(try await waitForState {
                harness.coordinator.libraryProjection.inspectedItem?.id == "clip-kg-claim"
                    && hasLibraryAXIdentifier("library.inspector.link.remove.outgoing:contradicts:clip-kg-old", in: window)
            })

            #expect(pressLibraryAXElement(identifier: "library.inspector.link.remove.outgoing:contradicts:clip-kg-old", in: window))
            #expect(try await waitForState(timeout: 1) {
                let item = harness.coordinator.libraryProjection.inspectedItem
                return item?.id == "clip-kg-claim"
                    && item?.links.contains(where: { $0.kind == .contradicts }) == false
            })
            let updatedClaimRaw = server.memoContent(id: "clip-kg-claim")
            #expect(updatedClaimRaw?.contains("> **Link:** contradicts") == false)
            #expect(updatedClaimRaw?.contains("> **Link:** supersedes `clip-kg-old`") == true)
            #expect(updatedClaimRaw?.hasSuffix("Verbatim claim body.") == true)

            #expect(pressLibraryAXElement(identifier: "library.inspector.editMetadata", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.metadata.role.decision", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.role.decision", in: window))
            #expect(pressLibraryAXElement(identifier: "library.inspector.metadata.save", in: window))
            #expect(try await waitForState(timeout: 1) {
                !hasLibraryAXIdentifier("library.inspector.metadata", in: window)
                    && harness.coordinator.libraryProjection.inspectedItem?.role == .decision
            })
            #expect(headerTags(from: server.memoContent(id: "clip-kg-claim")).contains("#role/decision"))

            await harness.coordinator.handleLibraryIntent(.stageAndOpenHandoff(clipIDs: ["clip-kg-claim", "clip-kg-q"]))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("hud.draft.mode.activeReading", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "hud.draft.mode.activeReading", in: window))
            #expect(try await waitForState {
                harness.coordinator.conversationDraft?.mode == .activeReading
                    && harness.coordinator.conversationDraft?.text.contains("apply_knowledge_graph") == true
            })
        }

        @Test("Option+3 Reading Strip, tension pairing, Option+D Compare Bench link adjustment, synthesis creation, and Esc close work end to end")
        func readingStripAndCompareBenchSynthesisAndLinkAdjustment() async throws {
            let now = Date()
            let nowISO = MemosWireFormat.formatISO8601UTC(now)
            let t1 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-600))
            let t2 = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-1200))
            let placeISO = MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-86400))

            let projectRef = try #require(PlaceRef(tag: "project/active-reading"))
            let placeRecord = PlaceRecord(ref: projectRef, title: "Active Reading", aliases: ["reading"])

            let memos: [String: MemoWireDTO] = [
                projectRef.memoID: MemoWireDTO(
                    name: "memos/\(projectRef.memoID)",
                    content: MemosWireFormat.formatPlaceMemo(placeRecord),
                    createTime: placeISO
                ),
                "clip-s2-a": MemoWireDTO(
                    name: "memos/clip-s2-a",
                    content: "#rewind/ready #source/antigravity #project/active-reading #role/claim\n\n> **Title:** Claim Alpha\n> **Link:** contradicts `clip-s2-b` · Direct storage conflict\n> **Source:** [Antigravity](conversation://s2-1) · \(t1)\n\nVerbatim alpha body with detailed rationale.",
                    createTime: t1
                ),
                "clip-s2-b": MemoWireDTO(
                    name: "memos/clip-s2-b",
                    content: "#rewind/ready #source/dsh #project/active-reading #role/claim\n\n> **Title:** Claim Beta\n> **Source:** [DSH](dsh-session://s2-2) · \(t2)\n\nVerbatim beta body with alternate proposal.",
                    createTime: t2
                )
            ]

            let server = LibraryWindowMockServer(memos: memos, isoNow: nowISO)
            let harness = try makeHarness(server: server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)

            let opt3 = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 20,
                characters: "3",
                charactersIgnoringModifiers: "3",
                modifiers: [.option]
            )
            #expect(autoreleasepool { window.performKeyEquivalent(with: opt3) })
            #expect(try await waitForState {
                harness.coordinator.libraryLayoutMode == .readingStrip
                    && hasLibraryAXIdentifier("library.readingStrip", in: window)
                    && hasLibraryAXIdentifier("library.readingStrip.toggle.clip-s2-a", in: window)
            })

            #expect(!hasLibraryAXIdentifier("library.readingStrip.expanded.clip-s2-a", in: window))
            #expect(pressLibraryAXElement(identifier: "library.readingStrip.toggle.clip-s2-a", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.readingStrip.expanded.clip-s2-a", in: window)
            })

            await harness.coordinator.handleLibraryIntent(.selectScope(.tensions))
            #expect(try await waitForState {
                harness.coordinator.libraryScope == .tensions
                    && hasLibraryAXIdentifier("library.readingStrip.tension.contradiction:clip-s2-a|clip-s2-b", in: window)
            })

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-s2-a"))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.inspector.link.compare.outgoing:contradicts:clip-s2-b", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.inspector.link.compare.outgoing:contradicts:clip-s2-b", in: window))
            #expect(try await waitForState {
                harness.coordinator.libraryProjection.compareBench.isActive
                    && harness.coordinator.libraryCompareBenchClipIDs == ["clip-s2-a", "clip-s2-b"]
                    && hasLibraryAXIdentifier("library.compareBench", in: window)
                    && hasLibraryAXIdentifier("library.compareBench.column.clip-s2-a", in: window)
                    && hasLibraryAXIdentifier("library.compareBench.column.clip-s2-b", in: window)
            })

            #expect(pressLibraryAXElement(identifier: "library.compareBench.tab.links", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.compareBench.link.add", in: window)
            })
            #expect(setLibraryAXTextValue("Aligned after comparison", identifier: "library.compareBench.link.rationale", in: window))
            #expect(pressLibraryAXElement(identifier: "library.compareBench.link.add", in: window))
            #expect(try await waitForState(timeout: 1.2) {
                server.memoContent(id: "clip-s2-a")?.contains("> **Link:** supports `clip-s2-b` · Aligned after comparison") == true
            })
            #expect(server.memoContent(id: "clip-s2-a")?.hasSuffix("Verbatim alpha body with detailed rationale.") == true)

            #expect(pressLibraryAXElement(identifier: "library.compareBench.tab.synthesis", in: window))
            #expect(try await waitForState {
                hasLibraryAXIdentifier("library.compareBench.synth.create", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.compareBench.synth.role.decision", in: window))
            #expect(setLibraryAXTextValue("Unified Reading Decision", identifier: "library.compareBench.synth.title", in: window))
            #expect(setLibraryAXTextValue("Adopt transient compare bench without local DB.", identifier: "library.compareBench.synth.body", in: window))
            #expect(try await waitForState {
                isLibraryAXEnabled(identifier: "library.compareBench.synth.create", in: window) == true
            })

            let beforeIDs = server.allMemoIDs()
            #expect(pressLibraryAXElement(identifier: "library.compareBench.synth.create", in: window))
            #expect(try await waitForState(timeout: 1.2) {
                !server.allMemoIDs().subtracting(beforeIDs).isEmpty
            })

            let synthID = try #require(server.allMemoIDs().subtracting(beforeIDs).first)
            let synthRaw = try #require(server.memoContent(id: synthID))
            #expect(headerTags(from: synthRaw).contains("#role/decision"))
            #expect(headerTags(from: synthRaw).contains("#project/active-reading"))
            #expect(synthRaw.contains("> **Title:** Unified Reading Decision"))
            #expect(synthRaw.contains("> **Link:** derives-from `clip-s2-a`"))
            #expect(synthRaw.contains("> **Link:** derives-from `clip-s2-b`"))
            #expect(synthRaw.hasSuffix("Adopt transient compare bench without local DB."))

            let escKey = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 53,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                modifiers: []
            )
            #expect(autoreleasepool { window.performKeyEquivalent(with: escKey) })
            #expect(try await waitForState {
                !harness.coordinator.libraryProjection.compareBench.isActive
                    && harness.coordinator.libraryCompareBenchClipIDs.isEmpty
                    && !hasLibraryAXIdentifier("library.compareBench", in: window)
            })

            await harness.coordinator.handleLibraryIntent(.focusClip("clip-s2-a"))
            try await flushAppKitUpdates()
            let optD = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 2,
                characters: "d",
                charactersIgnoringModifiers: "d",
                modifiers: [.option]
            )
            #expect(autoreleasepool { window.performKeyEquivalent(with: optD) })
            #expect(try await waitForState {
                harness.coordinator.libraryProjection.compareBench.isActive
                    && hasLibraryAXIdentifier("library.compareBench", in: window)
            })
            #expect(pressLibraryAXElement(identifier: "library.compareBench.close", in: window))
            #expect(try await waitForState {
                !harness.coordinator.libraryProjection.compareBench.isActive
            })
        }

        @Test("Pausing global shortcuts refreshes settings without ending recording")
        func shortcutRecordingSurvivesRefresh() async throws {
            let harness = try makeHarness(server: makeSeededServer().server)
            defer { harness.tearDown() }
            let root = SettingsRootView(coordinator: harness.coordinator,
                appearance: AppAppearancePreferences(defaults: AppShortcutsTests.defaults, applyPolicy: { _ in true }),
                shortcuts: harness.shortcuts, navigationModel: SettingsNavigationModel(selectedPage: .keyboard),
                onCommand: { _ in }, onClose: {})
            let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = root
            defer { window.contentView = nil }
            try await flushAppKitUpdates()
            let recorder = try #require(root.control(KeyboardShortcuts.RecorderCocoa.self,
                identifiedBy: AXID.Settings.shortcutRecorder(.captureSelection)))
            let revision = harness.shortcuts.revision
            try #require(window.makeFirstResponder(recorder))
            try #require(KeyboardShortcuts.isPaused)
            try await flushAppKitUpdates()
            #expect(harness.shortcuts.revision > revision)
            #expect(KeyboardShortcuts.isPaused)
            #expect(recorder.currentEditor() === window.firstResponder)
        }

        enum PickerChange: CaseIterable { case unmount, remap, reopen }

        @Test("Place creation follows the original picker across unmount and remap", arguments: PickerChange.allCases)
        func placeCreationSurvivesRefresh(change: PickerChange) async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server)
            defer { harness.tearDown() }
            let coordinator = harness.coordinator
            let target = "clip-hot-chatgpt"
            await coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try #require(coordinator.openPlacePicker(for: change == .remap ? "offline-id" : target))
            coordinator.updatePlacePickerQuery("Orchard")
            try await flushAppKitUpdates()
            let root = try #require(harness.controller.window?.contentView)
            let create = try #require(root.control(RewindButton.self, identifiedBy: AXID.PlacePicker.create))
            try #require(create.accessibilityPerformPress())
            let submission = try #require(root.placePickerSubmission())
            // Change state before the submitted task can resume on the main actor.
            switch change {
            case .remap:
                coordinator.reconcileIDRemap(from: "offline-id", to: target)
            case .unmount:
                harness.controller.unmountContentIfNeeded()
                #expect(create.window == nil)
            case .reopen:
                coordinator.closePlacePicker()
                try #require(coordinator.openPlacePicker(for: target))
                coordinator.updatePlacePickerQuery("Orchard")
                await submission.value
                #expect(coordinator.activePlaces.contains { $0.title == "Orchard" })
                #expect(coordinator.placePicker?.targetID == target)
                #expect(!headerTags(from: seeded.server.memoContent(id: target)).contains("#project/orchard"))
                return
            }
            await submission.value
            #expect(coordinator.currentPlaces(of: target).contains { $0.tag == "project/orchard" })
            #expect(headerTags(from: seeded.server.memoContent(id: target)).contains("#project/orchard"))
            #expect(coordinator.activePlaces.contains { $0.title == "Orchard" })
            #expect(coordinator.placePicker == nil)
        }

        @Test("Compare bench retains selection and scroll offset through focus and Cmd+I", arguments: [2, 4])
        func compareBenchPreservesReadingPosition(count: Int) async throws {
            let excerpt = String(repeating: "Some text to compare.\n", count: 100)
            let seeded = try makeSeededServer(chatExcerpt: excerpt)
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }
            let coordinator = harness.coordinator
            await coordinator.refreshLibraryWorkspace()
            let ids = ["clip-hot-chatgpt", "clip-hot-gemini", "clip-old-ag", "clip-old-gemini"]
            await coordinator.handleLibraryIntent(.openCompareBench(Array(ids.prefix(count))))
            try #require(coordinator.libraryProjection.compareBench.items.count == count)
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            let window = try #require(harness.controller.window)
            let root = try #require(window.contentView)
            func findExcerpt(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isSelectable, field.stringValue.hasPrefix("Some text to compare.") {
                    return field
                }
                for child in view.subviews {
                    if let match = findExcerpt(child) { return match }
                }
                return nil
            }
            let field = try #require(findExcerpt(root))
            let scroll = try #require(field.enclosingScrollView)
            field.selectText(nil)
            let editor = try #require(field.currentEditor() as? NSTextView)
            let selection = NSRange(location: 220, length: 9)
            editor.setSelectedRange(selection)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 100))
            let offset = scroll.contentView.bounds.origin
            try #require(offset.y > 0)
            func expectReadingPosition() {
                #expect(findExcerpt(root) === field)
                #expect(field.enclosingScrollView === scroll)
                #expect(field.currentEditor() === editor)
                #expect(scroll.contentView.bounds.origin == offset)
                #expect(editor.selectedRange() == selection)
            }

            await coordinator.handleLibraryIntent(.focusClip(ids[1]))
            try await flushAppKitUpdates()
            #expect(coordinator.libraryProjection.inspectedItem?.id == ids[1])
            expectReadingPosition()

            let cmdI = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 34,
                                               characters: "i", modifiers: [.command])
            for _ in 0..<2 {
                let wasOpen = coordinator.isLibraryInspectorPresented
                try #require(window.performKeyEquivalent(with: cmdI))
                try await flushAppKitUpdates()
                #expect(coordinator.isLibraryInspectorPresented != wasOpen)
                expectReadingPosition()
            }
        }

        @Test("Return advances from the synthesis title and submits a link rationale")
        func compareBenchReturnKey() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            let ids = ["clip-hot-chatgpt", "clip-hot-gemini"]
            await harness.coordinator.handleLibraryIntent(.openCompareBench(ids))
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            let window = try #require(harness.controller.window)
            let root = try #require(window.contentView)
            typealias ID = AXID.Library.CompareBench
            let enter = try makeLibraryKeyEvent(windowNumber: window.windowNumber, keyCode: 36, characters: "\r")
            let title = try #require(root.editableField(ID.synthTitle))
            #expect(window.makeFirstResponder(title))
            window.sendEvent(enter)
            let body = try #require(root.editableField(ID.synthBody))
            #expect(body.currentEditor() != nil)

            #expect(pressLibraryAXElement(identifier: ID.tabLinks, in: window))
            try await flushAppKitUpdates()
            let reason = try #require(root.editableField(ID.linkRationale))
            #expect(window.makeFirstResponder(reason))
            reason.setAccessibilityValue("Return key test")
            window.sendEvent(enter)
            #expect(try await waitForState {
                seeded.server.memoContent(id: ids[0])?.contains("Return key test") == true
            })
        }

        @Test("Option+D does not open or close Compare Bench while editing text input, and still toggles when not editing")
        func optionDRespectsTextInputFocusForCompareBench() async throws {
            let seeded = try makeSeededServer()
            let harness = try makeHarness(server: seeded.server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()

            let window = try #require(harness.controller.window)
            await harness.coordinator.handleLibraryIntent(.toggleChecked("clip-hot-chatgpt"))
            await harness.coordinator.handleLibraryIntent(.toggleChecked("clip-hot-gemini"))
            try await flushAppKitUpdates()

            let optD = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 2,
                characters: "∂",
                charactersIgnoringModifiers: "d",
                modifiers: [.option]
            )

            // Focus an editable text input while Compare Bench is closed: Option+D must NOT open it.
            try focusLibrarySearch(in: window)
            #expect(WorkspaceKeyInput.isEditingTextInput(responder: window.firstResponder))
            #expect(autoreleasepool { window.performKeyEquivalent(with: optD) } == false)
            try await flushAppKitUpdates()
            #expect(harness.coordinator.libraryProjection.compareBench.isActive == false)

            // Resign text focus: Option+D opens Compare Bench from checked clips.
            WorkspaceKeyInput.resignTextInputIfNeeded(in: window)
            try await flushAppKitUpdates()
            #expect(!WorkspaceKeyInput.isEditingTextInput(responder: window.firstResponder))
            #expect(autoreleasepool { window.performKeyEquivalent(with: optD) } == true)
            #expect(try await waitForState {
                harness.coordinator.libraryProjection.compareBench.isActive
                    && harness.coordinator.libraryCompareBenchClipIDs.count == 2
                    && hasLibraryAXIdentifier("library.compareBench", in: window)
                    && hasLibraryAXIdentifier("library.compareBench.synth.title", in: window)
            })

            // Focus a text field inside the open Compare Bench drawer: Option+D must NOT close Compare Bench.
            #expect(setLibraryAXTextValue("Draft synthesis title", identifier: AXID.Library.CompareBench.synthTitle, in: window))
            #expect(WorkspaceKeyInput.isEditingTextInput(responder: window.firstResponder))
            #expect(autoreleasepool { window.performKeyEquivalent(with: optD) } == false)
            try await flushAppKitUpdates()
            #expect(harness.coordinator.libraryProjection.compareBench.isActive == true)
            #expect(harness.coordinator.libraryCompareBenchClipIDs.count == 2)

            // Resign text focus again: Option+D closes Compare Bench when not editing text.
            WorkspaceKeyInput.resignTextInputIfNeeded(in: window)
            try await flushAppKitUpdates()
            #expect(!WorkspaceKeyInput.isEditingTextInput(responder: window.firstResponder))
            #expect(autoreleasepool { window.performKeyEquivalent(with: optD) } == true)
            #expect(try await waitForState {
                !harness.coordinator.libraryProjection.compareBench.isActive
                    && harness.coordinator.libraryCompareBenchClipIDs.isEmpty
                    && !hasLibraryAXIdentifier("library.compareBench", in: window)
            })
        }

        @Test("Library inspector exposes centralized retry AXID on .failed detail load and reloads provenance via reloadCardDetail")
        func inspectorFailedDetailShowsRetryButtonAndReloadsProvenance() async throws {
            let now = Date()
            let nowISO = MemosWireFormat.formatISO8601UTC(now)
            let clipID = "clip-retry-1"
            let rawMemo = try MemosWireFormat.formatRawMemoContent(
                verbatimText: "Library inspector retry excerpt",
                sourcePlatform: "chatgpt",
                sourceTitle: "Retry Session",
                sourceURL: "https://chatgpt.com/c/retry-sess-1",
                capturedAt: now,
                hasContext: true
            )
            let context = CaptureContext(
                sessionTitle: "Retry Session",
                sessionID: "retry-sess-1",
                lead: .sessionOpening("Opening topic before retry"),
                prompt: "Why did Library inspector miss retry?",
                recentTurns: [
                    ConversationTurn(role: "User", text: "Why did Library inspector miss retry?"),
                    ConversationTurn(role: "Assistant", text: "Now shared via ClipProvenanceSectionView.")
                ]
            )
            let server = LibraryWindowMockServer(
                memos: [clipID: MemoWireDTO(name: "memos/\(clipID)", content: rawMemo, createTime: nowISO)],
                comments: [
                    clipID: [
                        MemoWireDTO(
                            name: "memos/c-retry-1",
                            content: context.formattedCommentMarkdown(),
                            createTime: nowISO
                        )
                    ]
                ],
                isoNow: nowISO
            )
            server.setFailComments(true, for: clipID)

            let harness = try makeHarness(server: server, language: .en)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            await harness.coordinator.handleLibraryIntent(.focusClip(clipID))

            #expect(try await waitForState {
                if case .failed = harness.coordinator.libraryProjection.inspectedDetailState {
                    return true
                }
                return false
            })
            let window = try #require(harness.controller.window)
            #expect(try await waitForState {
                hasLibraryAXIdentifier(AXID.Library.Inspector.retry, in: window)
            })
            let fetchesBeforeRetry = server.commentFetchCount(for: clipID)
            #expect(fetchesBeforeRetry >= 1)

            server.setFailComments(false, for: clipID)
            #expect(pressLibraryAXElement(identifier: AXID.Library.Inspector.retry, in: window))
            #expect(try await waitForState {
                if case .loaded = harness.coordinator.libraryProjection.inspectedDetailState {
                    return server.commentFetchCount(for: clipID) > fetchesBeforeRetry
                }
                return false
            })
            try await flushAppKitUpdates()
            #expect(!hasLibraryAXIdentifier(AXID.Library.Inspector.retry, in: window))
            #expect(hasLibraryAXText("Why did Library inspector miss retry?", in: window))
            #expect(hasLibraryAXText("Now shared via ClipProvenanceSectionView.", in: window))
        }

        @Test("Cmd+K in LibraryWorkspaceWindow opens and focuses the Rewind Palette search field")
        func cmdKOpensRewindPaletteFromLibraryWindow() async throws {
            let nowISO = MemosWireFormat.formatISO8601UTC(Date())
            let server = LibraryWindowMockServer(
                memos: [
                    "rw-cmdk-1": MemoWireDTO(
                        name: "memos/rw-cmdk-1",
                        content: "#rewind/ready #source/chatgpt\n\n> **Title:** Palette Target\n\nCmd+K palette excerpt",
                        createTime: nowISO
                    )
                ],
                isoNow: nowISO
            )
            let harness = try makeHarness(server: server, language: .zhHans)
            defer { harness.tearDown() }

            await harness.coordinator.refreshLibraryWorkspace()
            harness.controller.presentAndFocus()
            try await flushAppKitUpdates()
            #expect(!harness.hudPanel.isVisible)

            let window = try #require(harness.controller.window)
            let cmdK = try makeLibraryKeyEvent(
                windowNumber: window.windowNumber,
                keyCode: 40,
                characters: "k",
                modifiers: [.command]
            )
            #expect(window.performKeyEquivalent(with: cmdK))
            try await flushAppKitUpdates()

            #expect(harness.hudPanel.isVisible)
            #expect(WorkspaceKeyInput.isEditingTextInput(responder: harness.hudPanel.firstResponder))
        }
    }
}
