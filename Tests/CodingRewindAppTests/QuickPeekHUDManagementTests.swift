// SPDX-License-Identifier: MIT

import AppKit
@testable import CodingRewindCore
import Foundation
import os
import Testing
import TestSynchronization
@testable import CodingRewindApp

private final class HUDManagementMockURLProtocol: URLProtocol {
    struct RecordedRequest: Equatable, Sendable {
        let method: String
        let path: String
        let query: String?
    }

    private struct SuiteState {
        var memos: [MemoWireDTO] = []
        var requests: [RecordedRequest] = []
    }

    private static let suites = OSAllocatedUnfairLock<[String: SuiteState]>(initialState: [:])

    static func setMemos(_ memos: [MemoWireDTO], for suiteID: String) {
        suites.withLock { state in
            var suite = state[suiteID] ?? SuiteState()
            suite.memos = memos
            state[suiteID] = suite
        }
    }

    static func recordedRequests(for suiteID: String) -> [RecordedRequest] {
        suites.withLock { $0[suiteID]?.requests ?? [] }
    }

    static func clearRecordedRequests(for suiteID: String) {
        suites.withLock { state in
            guard var suite = state[suiteID] else { return }
            suite.requests.removeAll()
            state[suiteID] = suite
        }
    }

    static func clear(suiteID: String) {
        _ = suites.withLock { $0.removeValue(forKey: suiteID) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".hudmgmt.mock.local") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let suiteID = host.replacingOccurrences(of: ".hudmgmt.mock.local", with: "")
        let method = request.httpMethod ?? "GET"
        let path = url.path
        let query = url.query
        let bodyData = readRequestBody(from: request)

        let (statusCode, responseData) = Self.suites.withLock { state -> (Int, Data) in
            var suite = state[suiteID] ?? SuiteState()
            suite.requests.append(RecordedRequest(method: method, path: path, query: query))

            if method == "POST", path == "/api/memos" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let memoID = comps?.queryItems?.first(where: { $0.name == "memoId" })?.value ?? "rw-created-\(suite.memos.count + 1)"
                let decodedBody = bodyData.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
                let content = decodedBody?["content"] ?? ""
                let created = MemoWireDTO(
                    name: "memos/\(memoID)",
                    content: content,
                    createTime: ISO8601DateFormatter().string(from: Date())
                )
                suite.memos.removeAll { $0.name == created.name }
                suite.memos.append(created)
                let encoded = (try? JSONEncoder().encode(created)) ?? Data("{}".utf8)
                state[suiteID] = suite
                return (200, encoded)
            }

            if method == "GET", path == "/api/memos" {
                let encoded = (try? JSONEncoder().encode(["memos": suite.memos])) ?? Data("{\"memos\":[]}".utf8)
                state[suiteID] = suite
                return (200, encoded)
            }

            if method == "GET", path.hasPrefix("/api/memos/") {
                let id = String(path.dropFirst("/api/memos/".count))
                state[suiteID] = suite
                if let existing = suite.memos.first(where: { $0.name == "memos/\(id)" }),
                   let encoded = try? JSONEncoder().encode(existing) {
                    return (200, encoded)
                }
                return (404, Data("{}".utf8))
            }

            if method == "PATCH", path.hasPrefix("/api/memos/") {
                let id = String(path.dropFirst("/api/memos/".count))
                let decodedBody = bodyData.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
                let updatedContent = decodedBody?["content"] ?? "#rewind/synthesized"
                if let index = suite.memos.firstIndex(where: { $0.name == "memos/\(id)" }) {
                    let existing = suite.memos[index]
                    let updated = MemoWireDTO(
                        name: existing.name,
                        content: updatedContent,
                        createTime: existing.createTime
                    )
                    if updatedContent.contains("#rewind/synthesized") {
                        suite.memos.remove(at: index)
                    } else {
                        suite.memos[index] = updated
                    }
                    let encoded = (try? JSONEncoder().encode(updated)) ?? Data("{}".utf8)
                    state[suiteID] = suite
                    return (200, encoded)
                }
                state[suiteID] = suite
                return (404, Data("{}".utf8))
            }

            if method == "DELETE", path.hasPrefix("/api/memos/") {
                let id = String(path.dropFirst("/api/memos/".count))
                suite.memos.removeAll { $0.name == "memos/\(id)" }
                state[suiteID] = suite
                return (200, Data("{}".utf8))
            }

            state[suiteID] = suite
            return (404, Data("{}".utf8))
        }

        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readRequestBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

@MainActor
private func mgmtAXChildren(_ node: Any) -> [Any] {
    if let element = node as? any NSAccessibilityProtocol,
       let children = element.accessibilityChildren() {
        return children
    }
    return (node as AnyObject).accessibilityChildren?() ?? []
}

@MainActor
private func mgmtAXIdentifier(_ node: Any) -> String? {
    if let element = node as? any NSAccessibilityProtocol {
        return element.accessibilityIdentifier()
    }
    return (node as AnyObject).accessibilityIdentifier?()
}

@MainActor
private func mgmtAXStrings(_ node: Any) -> [String] {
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
private func mgmtFindAXElement(
    identifier: String,
    in root: Any,
    visited: inout Set<ObjectIdentifier>
) -> Any? {
    autoreleasepool {
        let object = root as AnyObject
        if !visited.insert(ObjectIdentifier(object)).inserted {
            return nil
        }
        if mgmtAXIdentifier(root) == identifier {
            return root
        }
        for child in mgmtAXChildren(root) {
            if let match = mgmtFindAXElement(identifier: identifier, in: child, visited: &visited) {
                return match
            }
        }
        return nil
    }
}

@MainActor
private func findMgmtAXElement(identifier: String, in root: Any) -> Any? {
    var visited: Set<ObjectIdentifier> = []
    return mgmtFindAXElement(identifier: identifier, in: root, visited: &visited)
}

@MainActor
private func hasMgmtAXIdentifier(_ identifier: String, in root: Any) -> Bool {
    findMgmtAXElement(identifier: identifier, in: root) != nil
}

@MainActor
private func hasMgmtAXText(_ substring: String, in root: Any, visited: inout Set<ObjectIdentifier>) -> Bool {
    autoreleasepool {
        let object = root as AnyObject
        if !visited.insert(ObjectIdentifier(object)).inserted {
            return false
        }
        if mgmtAXStrings(root).contains(where: { $0.contains(substring) }) {
            return true
        }
        for child in mgmtAXChildren(root) {
            if hasMgmtAXText(substring, in: child, visited: &visited) {
                return true
            }
        }
        return false
    }
}

@MainActor
private func containsMgmtAXText(_ substring: String, in root: Any) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    return hasMgmtAXText(substring, in: root, visited: &visited)
}

@MainActor
private func isMgmtAXEnabled(_ element: Any) -> Bool {
    if let ax = element as? any NSAccessibilityProtocol {
        return ax.isAccessibilityEnabled()
    }
    return (element as AnyObject).isAccessibilityEnabled?() ?? true
}

@MainActor
private func isMgmtAXSelected(_ element: Any) -> Bool {
    if let ax = element as? any NSAccessibilityProtocol {
        return ax.isAccessibilitySelected()
    }
    return (element as AnyObject).isAccessibilitySelected?() ?? false
}

@MainActor
private func mgmtAXParent(_ element: Any) -> Any? {
    if let ax = element as? any NSAccessibilityProtocol {
        return ax.accessibilityParent()
    }
    return (element as AnyObject).accessibilityParent?()
}

@MainActor
private func mgmtAXHasSelectedAncestor(identifier: String, in root: Any) -> Bool {
    guard var current: Any = findMgmtAXElement(identifier: identifier, in: root) else {
        return false
    }
    var visited: Set<ObjectIdentifier> = []
    while let parent = mgmtAXParent(current) {
        let obj = parent as AnyObject
        if !visited.insert(ObjectIdentifier(obj)).inserted {
            break
        }
        if isMgmtAXSelected(parent) {
            return true
        }
        if obj === (root as AnyObject) {
            break
        }
        current = parent
    }
    return false
}

@MainActor
@discardableResult
private func pressMgmtAXElement(identifier: String, in root: Any) -> Bool {
    guard let element = findMgmtAXElement(identifier: identifier, in: root) else {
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
private func makeKeyEvent(
    windowNumber: Int,
    keyCode: UInt16,
    characters: String,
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
        charactersIgnoringModifiers: characters,
        isARepeat: false,
        keyCode: keyCode
    ))
}

private struct HUDManagementHarness {
    let dir: URL
    let suiteID: String
    let paths: StoragePaths
    let wasEnhancedAXEnabled: Bool
    let coordinator: AppCoordinator
    let delegate: CodingRewindAppDelegate
    let shortcuts: AppShortcuts
    let panel: QuickPeekHUDPanel

    @MainActor
    static func make(lockedCardIDs: [String] = []) throws -> HUDManagementHarness {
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

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = repoRoot.appendingPathComponent(".test-data/hud-mgmt-\(UUID().uuidString)")
        let suiteID = UUID().uuidString.lowercased()

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data"),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config")
        )
        if !lockedCardIDs.isEmpty {
            let store = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .antigravity)
            _ = try store.submit(prompt: "Locked conversation", cardIDs: lockedCardIDs, markSynthesized: false)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HUDManagementMockURLProtocol.self]
        let memosClient = MemosClient(session: URLSession(configuration: config))

        let environment: [String: String] = [
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1",
            StoragePaths.memosURLEnvironmentKey: "https://\(suiteID).hudmgmt.mock.local",
            StoragePaths.memosTokenEnvironmentKey: "qa-hud-mgmt-token"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: environment,
            memosClient: memosClient,
            capturer: HUDManagementUnusedCapturer()
        )
        let delegate = CodingRewindAppDelegate()
        delegate.coordinator = coordinator
        let shortcuts = AppShortcuts { delegate.perform($0) }
        let panel = QuickPeekHUDPanel(coordinator: coordinator, shortcuts: shortcuts) { delegate.perform($0) }
        delegate.hudPanel = panel

        return HUDManagementHarness(
            dir: dir,
            suiteID: suiteID,
            paths: paths,
            wasEnhancedAXEnabled: wasEnhancedAXEnabled,
            coordinator: coordinator,
            delegate: delegate,
            shortcuts: shortcuts,
            panel: panel
        )
    }

    @MainActor
    func tearDown() {
        if NSApplication.shared.isHidden {
            NSApplication.shared.unhideWithoutActivation()
        }
        panel.orderOut(nil)
        let setEnhancedSelector = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
        if NSApplication.shared.responds(to: setEnhancedSelector) {
            _ = NSApplication.shared.perform(setEnhancedSelector, with: NSNumber(value: wasEnhancedAXEnabled))
        }
        shortcuts.stop()
        HUDManagementMockURLProtocol.clear(suiteID: suiteID)
        try? FileManager.default.removeItem(at: dir)
    }

    @MainActor
    func seedMemos(_ specs: [(id: String, text: String)]) async throws {
        let formatter = ISO8601DateFormatter()
        let baseDate = Date()
        let dtos = specs.enumerated().map { index, spec in
            MemoWireDTO(
                name: "memos/\(spec.id)",
                content: "#rewind/ready #source/macos\n\n\(spec.text)",
                createTime: formatter.string(from: baseDate.addingTimeInterval(TimeInterval(-index * 5)))
            )
        }
        HUDManagementMockURLProtocol.setMemos(dtos, for: suiteID)
        await coordinator.refresh()
        let loaded = try await waitForState {
            coordinator.cards.map(\.id) == specs.map(\.id)
        }
        #expect(loaded)
        HUDManagementMockURLProtocol.clearRecordedRequests(for: suiteID)
    }
}

private struct HUDManagementUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.ioError("Unused")
    }
}

extension AppShortcutsTests {
    @Test func quickPeekHUDManagementTestsRefreshVerbatimBytes() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }
        try #require(LibraryRendering.windowed)
        let c = harness.coordinator
        let id = "rw-normalization"
        let now = Date()
        let nfd = "cafe\u{301}", nfc = "caf\u{E9}"
        var copies: [[UInt8]] = []
        c.onCopyText = { copies.append(Array($0.utf8)) }
        c.focusedCardID = id
        c.cardDetailStates[id] = .loaded(.init(context: nil, notes: [], isCompleteFromServer: true))
        func card(_ text: String) -> RewindCard {
            RewindCard(id: id, rawContent: text, status: .ready, sourcePlatform: "macos",
                       sourceTitle: "Mac", verbatimText: text, createdAt: now, isOfflinePending: true)
        }
        func shows(_ text: String, in view: NSView) -> Bool {
            if let field = view as? NSTextField, field.stringValue.utf8.elementsEqual(text.utf8) { return true }
            return view.subviews.contains { shows(text, in: $0) }
        }
        c.cards = [card(nfd)]
        harness.panel.presentNonActivating()
        for text in [nfd, nfc] {
            c.cards[0] = card(text)
            try await flushAppKitUpdates()
            let row = try #require(findMgmtAXElement(identifier: AXID.HUD.card(id), in: harness.panel) as? ClipSurface)
            let menu = try #require(row.menu)
            let index = try #require(menu.items.firstIndex { $0.title == AppStrings.copyClipTextMenu(in: c.language) })
            let inspector = try #require(findMgmtAXElement(identifier: AXID.HUD.Inspector.container, in: harness.panel) as? HUDCardInspectorView)
            #expect(shows(text, in: inspector))
            copies.removeAll()
            menu.performActionForItem(at: index)
            #expect(pressMgmtAXElement(identifier: AXID.HUD.Inspector.copyText, in: inspector))
            #expect(copies == [Array(text.utf8), Array(text.utf8)])
        }
    }

    @Test func quickPeekHUDManagementTestsWindowedStateAndJump() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }
        let c = harness.coordinator
        let now = Date()
        let ref = try #require(PlaceRef(tag: "project/rewind"))
        let records = (0..<96).map { i in
            SnippetRecord(id: "hud-\(i)", status: .ready, sourcePlatform: "chatgpt", title: "Clip \(i)",
                          sourceTitle: "ChatGPT", verbatimText: "Snippet \(i)", createdAt: now.addingTimeInterval(-Double(i)),
                          dataOrigin: .offlinePending, tags: i.isMultiple(of: 2) ? [] : [ref.tag])
        }
        c.places = [PlaceRecord(ref: ref, title: "Rewind")]
        c.libraryRecords = records
        c.cards = records.map(LibraryProjector.synthesizeRewindCard(from:))
        let id = records[0].id
        let last = records[95].id
        c.focusedCardID = id
        harness.panel.presentNonActivating()
        try await flushAppKitUpdates()
        let panel = harness.panel
        typealias ID = AXID.HUD
        let row = try #require(findMgmtAXElement(identifier: ID.card(id), in: panel) as? ClipSurface)
        let archive = try #require(row.control(RewindButton.self, identifiedBy: ID.cardArchive(id)))
        let delete = try #require(row.control(RewindButton.self, identifiedBy: ID.cardDelete(id)))
        let preview = try #require(row.control(RewindButton.self, identifiedBy: ID.cardPreview(id)))
        let menu = try #require(row.menu)
        let title = menu.items.first?.title
        #expect(preview.isAccessibilitySelected())
        c.toggleCheck(for: id)
        c.lockedConversationCardIDs = [id]
        try await flushAppKitUpdates()
        #expect((findMgmtAXElement(identifier: ID.card(id), in: panel) as? ClipSurface) === row)
        #expect(mgmtAXHasSelectedAncestor(identifier: ID.cardArchive(id), in: panel))
        #expect(!archive.isEnabled && !delete.isEnabled)
        #expect(menu.items.last?.isEnabled == false)
        c.lockedConversationCardIDs = []
        c.isMutatingCards = true
        c.pendingDeleteConfirmation = PendingDeleteConfirmation(cardIDs: [id], allOfflinePending: true)
        try await flushAppKitUpdates()
        #expect(!archive.isEnabled && !delete.isEnabled && menu.items.last?.isEnabled == false)
        #expect(delete.contentTintColor == NSColor.systemRed)
        c.cancelDeleteConfirmation()
        c.isMutatingCards = false
        c.toggleCheck(for: id)
        c.stepHUDFocus(delta: 1)
        try await flushAppKitUpdates()
        #expect(archive.isEnabled && delete.isEnabled && menu.items.last?.isEnabled == true)
        #expect(!row.isAccessibilitySelected() && !preview.isAccessibilitySelected())
        #expect(menu.items.first?.title != title)
        row.hover?(true)
        #expect(delete.alphaValue == 1)
        row.hover?(false)
        #expect(delete.alphaValue < 1)
        for section in [HUDSection.hot, .allHistory, .unplaced, .place(ref)] {
            c.hudSection = section
            let visible = c.hudVisibleCards
            let start = try #require(visible.first?.id)
            let end = try #require(visible.last?.id)
            let browse = section != .hot && section != .allHistory
            func mounted(_ clip: String) -> Bool {
                hasMgmtAXIdentifier(browse ? ID.record(clip) : ID.card(clip), in: panel)
            }
            c.focusHUDCard(id: start)
            try await flushAppKitUpdates()
            #expect(mounted(start) && !mounted(end))
            c.stepHUDFocus(delta: 95)
            try await flushAppKitUpdates()
            #expect(mounted(end) && !mounted(start))
            #expect(c.hudFocusedCard?.id == end)
        }
        c.searchText = "Snippet"
        c.focusHUDCard(id: last)
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier(ID.card(last), in: panel))
        #expect(!hasMgmtAXIdentifier(ID.card(id), in: panel))
        let flag = "CODING_REWIND_NO_LIBRARY_VIRTUALIZATION"
        let saved = ProcessInfo.processInfo.environment[flag]
        defer { if let saved { setenv(flag, saved, 1) } else { unsetenv(flag) } }
        setenv(flag, "1", 1)
        c.searchText = "Snippet 9"
        c.toggleCheck(for: last)
        try await flushAppKitUpdates()
        #expect(c.filteredCards.allSatisfy { hasMgmtAXIdentifier(ID.card($0.id), in: panel) })
        #expect(mgmtAXHasSelectedAncestor(identifier: ID.cardArchive(last), in: panel))
        unsetenv(flag)
        c.searchText = "Snippet"
        try await flushAppKitUpdates()
        #expect(!hasMgmtAXIdentifier(ID.card(id), in: panel))
        #expect(mgmtAXHasSelectedAncestor(identifier: ID.cardArchive(last), in: panel))
    }

    @Test func quickPeekHUDCardButtonsWorkInNonActivatingAndActiveModesWithoutHover() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        try await harness.seedMemos([
            ("rw-card-1", "First non-activating clip"),
            ("rw-card-2", "Second active clip")
        ])

        autoreleasepool { harness.panel.presentNonActivating() }
        try await flushAppKitUpdates()
        #expect(harness.panel.isVisible)
        #expect(hasMgmtAXIdentifier("hud.card.archive.rw-card-1", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.card.delete.rw-card-1", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-card-1", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-card-1"] })
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.confirmDelete.cancel", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.confirmDelete.confirm", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.confirmDelete.cancel", in: harness.panel))
        try await flushAppKitUpdates()
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.card.archive.rw-card-1", in: harness.panel))
        #expect(try await waitForState { !harness.coordinator.cards.contains(where: { $0.id == "rw-card-1" }) })
        let patchRequests = HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .filter { $0.method == "PATCH" }
        #expect(patchRequests.count == 1)
        #expect(patchRequests.first?.path == "/api/memos/rw-card-1")
        #expect(!harness.coordinator.hotCache.loadCards().contains(where: { $0.id == "rw-card-1" }))

        autoreleasepool { harness.panel.orderOut(nil) }
        try await flushAppKitUpdates()

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier("hud.card.archive.rw-card-2", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.card.delete.rw-card-2", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-card-2", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-card-2"] })
        try await flushAppKitUpdates()
        #expect(pressMgmtAXElement(identifier: "hud.confirmDelete.confirm", in: harness.panel))
        #expect(try await waitForState { !harness.coordinator.cards.contains(where: { $0.id == "rw-card-2" }) })
        let deleteRequests = HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .filter { $0.method == "DELETE" }
        #expect(deleteRequests.map(\.path) == ["/api/memos/rw-card-2"])
        #expect(!harness.coordinator.hotCache.loadCards().contains(where: { $0.id == "rw-card-2" }))
    }

    @Test func quickPeekHUDTwoStepEscapePreservesPanelAndThenUnmountsNativeView() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        try await harness.seedMemos([("rw-esc-1", "Two step escape clip")])

        autoreleasepool { harness.panel.presentNonActivating() }
        try await flushAppKitUpdates()

        weak var hudRoot1: QuickPeekHUDRootView?
        autoreleasepool {
            hudRoot1 = harness.panel.contentView?.subviews.first as? QuickPeekHUDRootView
        }
        #expect(hudRoot1 != nil)

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-esc-1", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-esc-1"] })
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))

        autoreleasepool { harness.panel.cancelOperation(nil) }
        try await flushAppKitUpdates()
        #expect(harness.panel.isVisible)
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))
        #expect(harness.coordinator.cards.contains(where: { $0.id == "rw-esc-1" }))

        autoreleasepool { harness.panel.cancelOperation(nil) }
        try await flushAppKitUpdates()
        #expect(!harness.panel.isVisible)
        #expect(harness.panel.contentView?.subviews.isEmpty == true)
        #expect(hudRoot1 == nil)

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()

        weak var hudRoot2: QuickPeekHUDRootView?
        autoreleasepool {
            hudRoot2 = harness.panel.contentView?.subviews.first as? QuickPeekHUDRootView
        }
        #expect(hudRoot2 != nil)

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-esc-1", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-esc-1"] })
        try await flushAppKitUpdates()

        let escEvent1 = try makeKeyEvent(windowNumber: harness.panel.windowNumber, keyCode: 53, characters: "\u{1b}")
        let handled1 = autoreleasepool { harness.panel.performKeyEquivalent(with: escEvent1) }
        #expect(handled1)
        try await flushAppKitUpdates()
        #expect(harness.panel.isVisible)
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))

        let escEvent2 = try makeKeyEvent(windowNumber: harness.panel.windowNumber, keyCode: 53, characters: "\u{1b}")
        let handled2 = autoreleasepool { harness.panel.performKeyEquivalent(with: escEvent2) }
        #expect(handled2)
        try await flushAppKitUpdates()
        #expect(!harness.panel.isVisible)
        #expect(harness.panel.contentView?.subviews.isEmpty == true)
        #expect(hudRoot2 == nil)
    }

    @Test func quickPeekHUDBatchArchiveAndBatchDeleteCheckedCards() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        try await harness.seedMemos([
            ("rw-batch-1", "Batch clip 1"),
            ("rw-batch-2", "Batch clip 2"),
            ("rw-batch-3", "Batch clip 3")
        ])

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()
        #expect(!hasMgmtAXIdentifier("hud.archiveSelected", in: harness.panel))
        #expect(!hasMgmtAXIdentifier("hud.deleteSelected", in: harness.panel))

        harness.coordinator.toggleCheck(for: "rw-batch-1")
        harness.coordinator.toggleCheck(for: "rw-batch-2")
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier("hud.archiveSelected", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.deleteSelected", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.archiveSelected", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.cards.map(\.id) == ["rw-batch-3"] })
        let patches = HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .filter { $0.method == "PATCH" }
            .map(\.path)
        #expect(Set(patches) == ["/api/memos/rw-batch-1", "/api/memos/rw-batch-2"])
        #expect(harness.coordinator.hotCache.loadCards().map(\.id) == ["rw-batch-3"])

        try await flushAppKitUpdates()
        #expect(!hasMgmtAXIdentifier("hud.archiveSelected", in: harness.panel))
        #expect(!hasMgmtAXIdentifier("hud.deleteSelected", in: harness.panel))

        try await harness.seedMemos([
            ("rw-batch-4", "Batch clip 4"),
            ("rw-batch-5", "Batch clip 5")
        ])
        harness.coordinator.toggleCheck(for: "rw-batch-4")
        harness.coordinator.toggleCheck(for: "rw-batch-5")
        try await flushAppKitUpdates()

        #expect(pressMgmtAXElement(identifier: "hud.deleteSelected", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-batch-4", "rw-batch-5"] })
        try await flushAppKitUpdates()
        #expect(containsMgmtAXText("2", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.confirmDelete.confirm", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.cards.isEmpty })
        let deletes = HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .filter { $0.method == "DELETE" }
            .map(\.path)
        #expect(Set(deletes) == ["/api/memos/rw-batch-4", "/api/memos/rw-batch-5"])
        #expect(harness.coordinator.hotCache.loadCards().isEmpty)
    }

    @Test func quickPeekHUDKeyboardShortcutsAndSearchFocusGuard() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        try await harness.seedMemos([
            ("rw-key-1", "Shortcut archive card"),
            ("rw-key-2", "Shortcut confirm delete card"),
            ("rw-key-3", "Shortcut immediate delete card"),
            ("rw-key-4", "Search guard card")
        ])

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()
        // Rewind Palette auto-focuses the search field on open.
        #expect(WorkspaceKeyInput.isEditingTextInput(responder: harness.panel.firstResponder))

        // While search is focused, destructive card shortcuts are guarded.
        HUDManagementMockURLProtocol.clearRecordedRequests(for: harness.suiteID)
        harness.coordinator.focusedCardID = "rw-key-4"
        let initialGuardedDelete = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 51,
            characters: "\u{7f}",
            modifiers: [.command]
        )
        #expect(autoreleasepool { !harness.panel.performKeyEquivalent(with: initialGuardedDelete) })
        let initialGuardedArchive = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 14,
            characters: "e",
            modifiers: [.command]
        )
        #expect(autoreleasepool { !harness.panel.performKeyEquivalent(with: initialGuardedArchive) })
        try await flushAppKitUpdates()
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID).contains(where: { $0.method != "GET" }))

        // Resign search focus to test unfocused card management shortcuts.
        _ = harness.panel.makeFirstResponder(nil)
        try await flushAppKitUpdates()

        harness.coordinator.focusedCardID = "rw-key-1"
        let cmdE = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 14,
            characters: "e",
            modifiers: [.command]
        )
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: cmdE) })
        #expect(try await waitForState { !harness.coordinator.cards.contains(where: { $0.id == "rw-key-1" }) })
        #expect(HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .contains(where: { $0.method == "PATCH" && $0.path == "/api/memos/rw-key-1" }))

        harness.coordinator.focusedCardID = "rw-key-2"
        let cmdDelete = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 51,
            characters: "\u{7f}",
            modifiers: [.command]
        )
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: cmdDelete) })
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-key-2"] })
        try await flushAppKitUpdates()

        let unmodifiedReturn = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 36,
            characters: "\r",
            modifiers: []
        )
        autoreleasepool { harness.panel.sendEvent(unmodifiedReturn) }
        #expect(try await waitForState { !harness.coordinator.cards.contains(where: { $0.id == "rw-key-2" }) })
        #expect(HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .contains(where: { $0.method == "DELETE" && $0.path == "/api/memos/rw-key-2" }))

        harness.coordinator.focusedCardID = "rw-key-3"
        let optCmdDelete = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 51,
            characters: "\u{7f}",
            modifiers: [.command, .option]
        )
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: optCmdDelete) })
        #expect(try await waitForState { !harness.coordinator.cards.contains(where: { $0.id == "rw-key-3" }) })
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .contains(where: { $0.method == "DELETE" && $0.path == "/api/memos/rw-key-3" }))

        HUDManagementMockURLProtocol.clearRecordedRequests(for: harness.suiteID)
        harness.coordinator.focusedCardID = "rw-key-4"
        #expect(focusHUDSearchField(in: harness.panel))

        let guardedDelete = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 51,
            characters: "\u{7f}",
            modifiers: [.command]
        )
        #expect(autoreleasepool { !harness.panel.performKeyEquivalent(with: guardedDelete) })
        let guardedArchive = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 14,
            characters: "e",
            modifiers: [.command]
        )
        #expect(autoreleasepool { !harness.panel.performKeyEquivalent(with: guardedArchive) })
        try await flushAppKitUpdates()
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID).contains(where: { $0.method != "GET" }))
        #expect(harness.coordinator.cards.map(\.id) == ["rw-key-4"])

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-key-4", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-key-4"] })
        try await flushAppKitUpdates()

        let confirmAfterButtonClick = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 36,
            characters: "\r",
            modifiers: []
        )
        autoreleasepool { harness.panel.sendEvent(confirmAfterButtonClick) }
        #expect(try await waitForState { harness.coordinator.cards.isEmpty })
        #expect(HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
            .contains(where: { $0.method == "DELETE" && $0.path == "/api/memos/rw-key-4" }))
    }

    @Test func quickPeekHUDLockedConversationCardsBlockButtonsAndShortcuts() async throws {
        let harness = try HUDManagementHarness.make(lockedCardIDs: ["rw-locked-1"])
        defer { harness.tearDown() }

        try await harness.seedMemos([
            ("rw-locked-1", "Active conversation card"),
            ("rw-unlocked-2", "Unlocked sibling card")
        ])

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()

        #expect(harness.coordinator.isCardLocked("rw-locked-1"))
        #expect(!harness.coordinator.isCardLocked("rw-unlocked-2"))

        let lockedArchiveBtn = try #require(findMgmtAXElement(identifier: "hud.card.archive.rw-locked-1", in: harness.panel))
        let lockedDeleteBtn = try #require(findMgmtAXElement(identifier: "hud.card.delete.rw-locked-1", in: harness.panel))
        let unlockedDeleteBtn = try #require(findMgmtAXElement(identifier: "hud.card.delete.rw-unlocked-2", in: harness.panel))
        #expect(!isMgmtAXEnabled(lockedArchiveBtn))
        #expect(!isMgmtAXEnabled(lockedDeleteBtn))
        #expect(isMgmtAXEnabled(unlockedDeleteBtn))

        _ = pressMgmtAXElement(identifier: "hud.card.archive.rw-locked-1", in: harness.panel)
        _ = pressMgmtAXElement(identifier: "hud.card.delete.rw-locked-1", in: harness.panel)
        try await flushAppKitUpdates()
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID).contains(where: { $0.method != "GET" }))

        #expect(harness.coordinator.checkedCardIDs.contains("rw-locked-1"))
        let batchArchiveBtn = try #require(findMgmtAXElement(identifier: "hud.archiveSelected", in: harness.panel))
        let batchDeleteBtn = try #require(findMgmtAXElement(identifier: "hud.deleteSelected", in: harness.panel))
        #expect(!isMgmtAXEnabled(batchArchiveBtn))
        #expect(!isMgmtAXEnabled(batchDeleteBtn))

        harness.coordinator.toggleCheck(for: "rw-unlocked-2")
        try await flushAppKitUpdates()
        let mixedArchiveBtn = try #require(findMgmtAXElement(identifier: "hud.archiveSelected", in: harness.panel))
        let mixedDeleteBtn = try #require(findMgmtAXElement(identifier: "hud.deleteSelected", in: harness.panel))
        #expect(!isMgmtAXEnabled(mixedArchiveBtn))
        #expect(!isMgmtAXEnabled(mixedDeleteBtn))
        harness.coordinator.toggleCheck(for: "rw-unlocked-2")
        try await flushAppKitUpdates()

        // Resign search focus so keyboard shortcuts reach locked-card guard rather than text-input guard.
        _ = harness.panel.makeFirstResponder(nil)
        try await flushAppKitUpdates()

        harness.coordinator.focusedCardID = "rw-locked-1"
        let cmdE = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 14,
            characters: "e",
            modifiers: [.command]
        )
        let cmdDelete = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 51,
            characters: "\u{7f}",
            modifiers: [.command]
        )
        let optCmdDelete = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 51,
            characters: "\u{7f}",
            modifiers: [.command, .option]
        )
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: cmdE) })
        try await flushAppKitUpdates()
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: cmdDelete) })
        try await flushAppKitUpdates()
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: optCmdDelete) })
        try await flushAppKitUpdates()

        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        #expect(!HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID).contains(where: { $0.method != "GET" }))
        #expect(harness.coordinator.cards.map(\.id) == ["rw-locked-1", "rw-unlocked-2"])
    }

    @Test func quickPeekHUDCancelsPendingDeleteOnSearchFilterAndCheckAndExposesCardSelectionAXTrait() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        try await harness.seedMemos([
            ("rw-ax-1", "Alpha AX clip"),
            ("rw-ax-2", "Beta AX clip")
        ])

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()

        #expect(hasMgmtAXIdentifier("hud.card.archive.rw-ax-1", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.card.delete.rw-ax-1", in: harness.panel))
        #expect(!mgmtAXHasSelectedAncestor(identifier: "hud.card.archive.rw-ax-1", in: harness.panel))
        #expect(!mgmtAXHasSelectedAncestor(identifier: "hud.card.archive.rw-ax-2", in: harness.panel))

        harness.coordinator.toggleCheck(for: "rw-ax-1")
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier("hud.card.archive.rw-ax-1", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.card.delete.rw-ax-1", in: harness.panel))
        #expect(mgmtAXHasSelectedAncestor(identifier: "hud.card.archive.rw-ax-1", in: harness.panel))
        #expect(!mgmtAXHasSelectedAncestor(identifier: "hud.card.archive.rw-ax-2", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-ax-1", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-ax-1"] })
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))

        #expect(focusHUDSearchField(in: harness.panel))
        let searchKey = try makeKeyEvent(windowNumber: harness.panel.windowNumber, keyCode: 0, characters: "a")
        autoreleasepool { harness.panel.sendEvent(searchKey) }
        #expect(try await waitForState {
            harness.coordinator.searchText == "a" && harness.coordinator.pendingDeleteConfirmation == nil
        })
        try await flushAppKitUpdates()
        #expect(!hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))

        harness.coordinator.searchText = ""
        try await flushAppKitUpdates()

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-ax-1", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-ax-1"] })
        try await flushAppKitUpdates()
        #expect(pressMgmtAXElement(identifier: "hud.filter.ready", in: harness.panel))
        #expect(try await waitForState {
            harness.coordinator.statusFilter == .ready && harness.coordinator.pendingDeleteConfirmation == nil
        })
        try await flushAppKitUpdates()
        #expect(!hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: "hud.filter.all", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.statusFilter == .all })
        try await flushAppKitUpdates()

        #expect(pressMgmtAXElement(identifier: "hud.card.delete.rw-ax-1", in: harness.panel))
        #expect(try await waitForState { harness.coordinator.pendingDeleteConfirmation?.cardIDs == ["rw-ax-1"] })
        try await flushAppKitUpdates()

        harness.coordinator.toggleCheck(for: "rw-ax-2")
        #expect(harness.coordinator.pendingDeleteConfirmation == nil)
        try await flushAppKitUpdates()
        #expect(!hasMgmtAXIdentifier("hud.confirmDelete.bar", in: harness.panel))
        #expect(mgmtAXHasSelectedAncestor(identifier: "hud.card.archive.rw-ax-2", in: harness.panel))

        harness.coordinator.toggleCheck(for: "rw-ax-1")
        try await flushAppKitUpdates()
        #expect(!mgmtAXHasSelectedAncestor(identifier: "hud.card.archive.rw-ax-1", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.card.archive.rw-ax-1", in: harness.panel))
        #expect(hasMgmtAXIdentifier("hud.card.delete.rw-ax-1", in: harness.panel))

        weak var hudRoot: QuickPeekHUDRootView?
        autoreleasepool {
            hudRoot = harness.panel.contentView?.subviews.first as? QuickPeekHUDRootView
            #expect(hudRoot != nil)
            harness.panel.orderOut(nil)
        }
        try await flushAppKitUpdates()
        #expect(!harness.panel.isVisible)
        #expect(harness.panel.contentView?.subviews.isEmpty == true)
        #expect(hudRoot == nil)
    }

    @Test func appDelegateUnifiedBackgroundRefreshLoadsHotStreamAndPlacesInSingleMemosScan() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        let formatter = ISO8601DateFormatter()
        let now = Date()
        let clipDTO = MemoWireDTO(
            name: "memos/rw-unified-1",
            content: "#rewind/ready #source/macos #project/coding-rewind\n\nUnified refresh body",
            createTime: formatter.string(from: now.addingTimeInterval(-60))
        )
        let placeDTO = MemoWireDTO(
            name: "memos/rw-place-cr",
            content: "#rewind/place #project/coding-rewind\n\n> **Title:** Coding Rewind\n\nProject place body",
            createTime: formatter.string(from: now.addingTimeInterval(-120))
        )
        HUDManagementMockURLProtocol.setMemos([clipDTO, placeDTO], for: harness.suiteID)
        HUDManagementMockURLProtocol.clearRecordedRequests(for: harness.suiteID)

        await harness.delegate.runUnifiedRefresh(harness.coordinator)

        let recorded = HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID)
        let listRequests = recorded.filter { $0.method == "GET" && $0.path == "/api/memos" }
        let detailRequests = recorded.filter { $0.method == "GET" && $0.path.hasPrefix("/api/memos/") }
        #expect(listRequests.count == 1)
        #expect(detailRequests.isEmpty)
        #expect(harness.coordinator.cards.map(\.id) == ["rw-unified-1"])
        #expect(harness.coordinator.places.map(\.ref.tag) == ["project/coding-rewind"])
        #expect(harness.coordinator.libraryRecords?.map(\.id) == ["rw-unified-1"])
        #expect(FileManager.default.fileExists(atPath: harness.coordinator.paths.libraryCacheFileURL.path))
    }

    @Test func quickPeekHUDDualPaneArrowNavigationCopyWithContextCmdOEscSearchAndInlinePlaceCreation() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }

        let now = Date()
        let nowISO = MemosWireFormat.formatISO8601UTC(now)
        let dtos = [
            MemoWireDTO(
                name: "memos/rw-pal-1",
                content: """
                #rewind/ready #source/chatgpt

                > **Title:** First Palette Clip
                > **Session:** Swift Concurrency Review
                > **Context:** Discussed actor isolation boundaries
                > **Source:** [ChatGPT](https://chatgpt.com/c/pal-1) · \(nowISO)

                First verbatim body
                """,
                createTime: nowISO
            ),
            MemoWireDTO(
                name: "memos/rw-pal-2",
                content: """
                #rewind/ready #source/web

                > **Title:** Second Palette Clip
                > **Session:** Copyright Theory
                > **Context:** Discussed embodiment assumptions
                > **Source:** [Paper](https://example.com/paper-2) · \(nowISO)

                Second verbatim body
                """,
                createTime: MemosWireFormat.formatISO8601UTC(now.addingTimeInterval(-20))
            )
        ]
        HUDManagementMockURLProtocol.setMemos(dtos, for: harness.suiteID)
        await harness.coordinator.refresh()

        var copiedTexts: [String] = []
        var openedURLs: [URL] = []
        harness.coordinator.onCopyText = { copiedTexts.append($0) }
        harness.coordinator.onOpenURL = { url in
            openedURLs.append(url)
            return true
        }

        autoreleasepool { harness.panel.presentAndFocus() }
        try await flushAppKitUpdates()

        // 1) Centered wide dual-pane dimensions + auto-focused search + always-visible right provenance card.
        #expect(harness.panel.frame.size == QuickPeekHUDPanel.defaultSize)
        #expect(WorkspaceKeyInput.isEditingTextInput(responder: harness.panel.firstResponder))
        #expect(hasMgmtAXIdentifier("hud.inspector", in: harness.panel))
        #expect(containsMgmtAXText("当时在讨论什么", in: harness.panel))
        #expect(containsMgmtAXText("Discussed actor isolation boundaries", in: harness.panel))
        #expect(harness.coordinator.hudFocusedCard?.id == "rw-pal-1")

        // 2) Down arrow navigates to second clip EVEN while search field is focused.
        let downArrow = try makeKeyEvent(windowNumber: harness.panel.windowNumber, keyCode: 125, characters: "")
        autoreleasepool { harness.panel.sendEvent(downArrow) }
        try await flushAppKitUpdates()
        #expect(harness.coordinator.hudFocusedCard?.id == "rw-pal-2")
        #expect(containsMgmtAXText("Discussed embodiment assumptions", in: harness.panel))

        // 3) Return copies focused clip WITH context while search is focused.
        let returnKey = try makeKeyEvent(windowNumber: harness.panel.windowNumber, keyCode: 36, characters: "\r")
        autoreleasepool { harness.panel.sendEvent(returnKey) }
        try await flushAppKitUpdates()
        let copied = try #require(copiedTexts.last)
        #expect(copied.contains("Copyright Theory"))
        #expect(copied.contains("Discussed embodiment assumptions"))
        #expect(copied.contains("Second verbatim body"))

        // 4) Cmd+O opens focused clip's source URL while search is focused.
        let cmdO = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 31,
            characters: "o",
            modifiers: [.command]
        )
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: cmdO) })
        try await flushAppKitUpdates()
        #expect(openedURLs.map(\.absoluteString) == ["https://example.com/paper-2"])

        // 5) Typing search text + Esc clears search text without closing the panel.
        harness.coordinator.searchText = "Concurrency"
        try await flushAppKitUpdates()
        #expect(harness.coordinator.filteredCards.map(\.id) == ["rw-pal-1"])
        let escClear = try makeKeyEvent(windowNumber: harness.panel.windowNumber, keyCode: 53, characters: "\u{1b}")
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: escClear) })
        try await flushAppKitUpdates()
        #expect(harness.panel.isVisible)
        #expect(harness.coordinator.searchText.isEmpty)

        // 6) Cmd+P opens place picker; typing non-matching project name shows inline "+ 新建项目「<query>」" row
        //    which creates the project online and immediately assigns it to the target clip.
        harness.coordinator.focusedCardID = "rw-pal-1"
        let cmdP = try makeKeyEvent(
            windowNumber: harness.panel.windowNumber,
            keyCode: 35,
            characters: "p",
            modifiers: [.command]
        )
        #expect(autoreleasepool { harness.panel.performKeyEquivalent(with: cmdP) })
        try await flushAppKitUpdates()
        harness.coordinator.updatePlacePickerQuery("论文测试")
        try await flushAppKitUpdates()
        #expect(hasMgmtAXIdentifier(AXID.PlacePicker.create, in: harness.panel))
        #expect(containsMgmtAXText("+ 新建项目「论文测试」", in: harness.panel))

        #expect(pressMgmtAXElement(identifier: AXID.PlacePicker.create, in: harness.panel))
        let submission = try #require(harness.panel.contentView?.placePickerSubmission())
        await submission.value
        #expect(harness.coordinator.placePicker == nil)
        #expect(harness.coordinator.places.contains { $0.title == "论文测试" })
        #expect(harness.coordinator.cards.first { $0.id == "rw-pal-1" }?.places.contains { $0.slug.rawValue == "lun-wen-ce-shi" } == true)
    }
}

extension AppShortcutsTests {
    @Test func hudCacheHydrationReconcilesOlderHotCard() async throws {
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }
        try await harness.seedMemos([("rw-cache", "Older hot card")])
        let coordinator = harness.coordinator
        let environment = coordinator.environment
        let record = try #require(MemosWireFormat.parseSnippetRecord(
            id: "rw-cache", rawContent: "#rewind/ready #source/macos\n\nUpdated on disk",
            createdAt: Date(), dataOrigin: .remote
        ))
        try LibraryCache(fileURL: harness.paths.libraryCacheFileURL).save(
            snippets: [record], places: [],
            baseURL: try #require(harness.paths.resolveMemosBaseURL(environment: environment)),
            token: try #require(environment[StoragePaths.memosTokenEnvironmentKey])
        )
        coordinator.hydrateLibraryCacheIfNeeded()
        await harness.delegate.runUnifiedRefresh(coordinator)
        #expect(coordinator.cards.first?.verbatimText == "Updated on disk")
        #expect(HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID).isEmpty)
    }

    @Test func hudCacheReuseParity() async throws {
        let flag = "CODING_REWIND_NO_HUD_CACHE_REUSE"
        let previous = ProcessInfo.processInfo.environment[flag]
        defer { if let previous { setenv(flag, previous, 1) } else { unsetenv(flag) } }
        let harness = try HUDManagementHarness.make()
        defer { harness.tearDown() }
        let coordinator = harness.coordinator
        let cache = LibraryCache(fileURL: harness.paths.libraryCacheFileURL)
        let clip = MemoWireDTO(name: "memos/rw-cache", content: "#rewind/ready #source/macos\n\nOriginal",
                               createTime: MemosWireFormat.formatISO8601UTC(Date()))
        HUDManagementMockURLProtocol.setMemos([clip], for: harness.suiteID)
        func listCount() -> Int {
            HUDManagementMockURLProtocol.recordedRequests(for: harness.suiteID).filter {
                $0.method == "GET" && $0.path == "/api/memos"
            }.count
        }
        func summon() async {
            harness.panel.presentNonActivating()
            await harness.delegate.runUnifiedRefresh(coordinator)
            harness.panel.orderOut(nil)
        }

        for expected in [10, 1] {
            if expected == 10 { setenv(flag, "1", 1) } else { unsetenv(flag) }
            try cache.clear()
            HUDManagementMockURLProtocol.clearRecordedRequests(for: harness.suiteID)
            for _ in 0..<10 { await summon() }
            #expect(listCount() == expected)
            #expect(coordinator.cards.first?.rawContent == clip.content)
            #expect(coordinator.libraryRecords?.map(\.id) == ["rw-cache"])
        }

        let updated = MemoWireDTO(name: clip.name, content: "#rewind/ready #source/macos\n\nRefreshed",
                                  createTime: clip.createTime)
        HUDManagementMockURLProtocol.setMemos([updated], for: harness.suiteID)
        harness.delegate.perform(.refreshHotStream)
        try #require(try await waitForState { coordinator.cards.first?.rawContent == updated.content })
        #expect(listCount() == 2)

        _ = try await coordinator.createPlace(title: "Cache test", customSlug: "cache-test")
        #expect(cache.load()?.isStale == true)
        await summon()
        #expect(listCount() == 3)
        #expect(coordinator.places.map(\.ref.tag) == ["project/cache-test"])

        let entry = try #require(cache.load())
        let token = try #require(coordinator.environment[StoragePaths.memosTokenEnvironmentKey])
        let url = try #require(URL(string: entry.memosBaseURL))
        try cache.save(snippets: entry.snippets, places: entry.places, baseURL: url, token: token,
                       syncedAt: Date().addingTimeInterval(-301))
        await summon()
        #expect(listCount() == 4)
        #expect(await coordinator.updateSnippetMetadata(id: "rw-cache", patch: .init(addTags: ["edited"])))
        #expect(cache.load()?.isStale == true)
        await summon()
        #expect(listCount() == 5)
        #expect(coordinator.cards.first?.verbatimText == "Refreshed")
        await coordinator.requestDeleteCards(ids: ["rw-cache"], bypassConfirmation: true)
        #expect(cache.load()?.isStale == true)
        await summon()
        #expect(listCount() == 6)
        #expect(coordinator.cards.isEmpty)
        #expect(coordinator.libraryRecords?.isEmpty == true)
        setenv(flag, "1", 1)
        await summon()
        #expect(listCount() == 7)
    }
}
