// SPDX-License-Identifier: MIT

import AppKit
@testable import CodingRewindCore
import Foundation
import SwiftUI
import Testing
@testable import CodingRewindApp

private struct AXRegistryUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

@MainActor
private func withEnhancedAXEnabled<T>(_ body: () async throws -> T) async rethrows -> T {
    let getEnhanced = Selector(("accessibilityEnhancedUserInterfaceAttribute"))
    let setEnhanced = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
    let wasEnhanced = (NSApplication.shared.responds(to: getEnhanced)
        ? (NSApplication.shared.perform(getEnhanced)?.takeUnretainedValue() as? NSNumber)?.boolValue
        : nil) ?? false
    if NSApplication.shared.responds(to: setEnhanced) {
        _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: true))
    }
    defer {
        if NSApplication.shared.responds(to: setEnhanced) {
            _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: wasEnhanced))
        }
    }
    return try await body()
}

@MainActor
private func drainAXRunLoop(_ seconds: TimeInterval = 0.03) {
    autoreleasepool {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }
}

@MainActor
private func axChildren(of node: Any) -> [Any] {
    var result: [Any] = []
    if let element = node as? any NSAccessibilityProtocol, let children = element.accessibilityChildren() {
        result.append(contentsOf: children)
    } else if let children = (node as AnyObject).accessibilityChildren?() {
        result.append(contentsOf: children)
    }
    if let window = node as? NSWindow, let contentView = window.contentView {
        let contentObj = ObjectIdentifier(contentView as AnyObject)
        if !result.contains(where: { ObjectIdentifier($0 as AnyObject) == contentObj }) {
            result.append(contentView)
        }
    }
    return result
}

@MainActor
private func axIdentifier(of node: Any) -> String? {
    let raw: String?
    if let element = node as? any NSAccessibilityProtocol {
        raw = element.accessibilityIdentifier()
    } else {
        raw = (node as AnyObject).accessibilityIdentifier?()
    }
    guard let raw, !raw.isEmpty else { return nil }
    return raw
}

@MainActor
private func axValue(of node: Any) -> String? {
    if let element = node as? any NSAccessibilityProtocol {
        if let value = element.accessibilityValue() as? String, !value.isEmpty {
            return value
        }
        if let valueDesc = element.accessibilityValueDescription(), !valueDesc.isEmpty {
            return valueDesc
        }
        return element.accessibilityValue() as? String
    }
    let obj = node as AnyObject
    let valueSel = NSSelectorFromString("accessibilityValue")
    if obj.responds(to: valueSel),
       let value = obj.perform(valueSel)?.takeUnretainedValue() as? String,
       !value.isEmpty {
        return value
    }
    let valueDescSel = NSSelectorFromString("accessibilityValueDescription")
    if obj.responds(to: valueDescSel),
       let valueDesc = obj.perform(valueDescSel)?.takeUnretainedValue() as? String,
       !valueDesc.isEmpty {
        return valueDesc
    }
    if obj.responds(to: valueSel) {
        return obj.perform(valueSel)?.takeUnretainedValue() as? String
    }
    return nil
}

@MainActor
private func axLabel(of node: Any) -> String? {
    let raw: String?
    if let element = node as? any NSAccessibilityProtocol {
        raw = element.accessibilityLabel()
    } else {
        raw = (node as AnyObject).accessibilityLabel?()
    }
    guard let raw, !raw.isEmpty else { return nil }
    return raw
}

@MainActor
private func collectAXElements(in root: Any) -> [(identifier: String, node: Any)] {
    var visited: Set<ObjectIdentifier> = []
    var collected: [(String, Any)] = []

    func walk(_ node: Any) {
        autoreleasepool {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
            if let identifier = axIdentifier(of: node) {
                collected.append((identifier, node))
            }
            for child in axChildren(of: node) {
                walk(child)
            }
        }
    }

    walk(root)
    return collected
}

@MainActor
private func findAXNode(identifier: String, in root: Any) -> Any? {
    collectAXElements(in: root).first { $0.identifier == identifier }?.node
}

@MainActor
private func ownedAXIDCounts(in root: Any) -> [String: Int] {
    let ownedPrefixes = ["hud.", "library.", "settings.", "tray.", "quickCapture.", "selectionPopup."]
    var counts: [String: Int] = [:]
    for entry in collectAXElements(in: root) {
        if ownedPrefixes.contains(where: { entry.identifier.hasPrefix($0) }) {
            counts[entry.identifier, default: 0] += 1
        }
    }
    return counts
}

@MainActor
private func pressAXElement(identifier: String, in root: Any) -> Bool {
    guard let node = findAXNode(identifier: identifier, in: root) else { return false }
    if let button = node as? any NSAccessibilityButton {
        return button.accessibilityPerformPress()
    }
    let obj = node as AnyObject
    let sel = NSSelectorFromString("accessibilityPerformPress")
    guard obj.responds(to: sel) else { return false }
    _ = obj.perform(sel)
    return true
}

@MainActor
private func collectViewIdentifiers(in view: NSView) -> [String] {
    var result: [String] = []
    if let id = axIdentifier(of: view) {
        result.append(id)
    }
    for subview in view.subviews {
        result.append(contentsOf: collectViewIdentifiers(in: subview))
    }
    return result
}

@Suite(.serialized)
@MainActor
struct AccessibilityRegistryTests {
    private static let suiteName = "dev.codingrewind.qa.shortcuts.axregistry"

    nonisolated private static func cleanSuite(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        _ = CFPreferencesAppSynchronize(suite as CFString)
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suite).plist")
        try? FileManager.default.removeItem(at: plistURL)
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/ax-registry-\(name)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("All static AXID constants are unique, non-empty, and namespace factories stay disjoint")
    func staticAXIDUniquenessAndNamespaces() {
        let all = AXID.allStaticIdentifiers
        #expect(!all.isEmpty)
        #expect(all.count == Set(all).count)
        let prefixes = ["hud.", "library.", "settings.", "tray.", "quickCapture.", "selectionPopup."]
        for identifier in all {
            #expect(!identifier.isEmpty)
            #expect(!identifier.contains(" "))
            #expect(prefixes.contains { identifier.hasPrefix($0) }, "Unexpected AXID prefix: \(identifier)")
        }

        let chipIDs = AXID.PlaceChipNamespace.allCases.map { $0.chip(snippetID: "rw-1", tag: "project/alpha") }
        let removeIDs = AXID.PlaceChipNamespace.allCases.map { $0.remove(snippetID: "rw-1", tag: "project/alpha") }
        #expect(chipIDs.count == Set(chipIDs).count)
        #expect(removeIDs.count == Set(removeIDs).count)
        #expect(Set(chipIDs).isDisjoint(with: Set(removeIDs)))
        #expect(AXID.PlaceChipNamespace.hud.chip(snippetID: "rw-1", tag: "project/alpha") == "hud.card.place.rw-1.project/alpha")
        #expect(AXID.PlaceChipNamespace.hud.remove(snippetID: "rw-1", tag: "project/alpha") == "hud.card.place.remove.rw-1.project/alpha")
        #expect(AXID.PlaceChipNamespace.libraryCard.chip(snippetID: "rw-1", tag: "project/alpha") == "library.card.place.rw-1.project/alpha")
        #expect(AXID.PlaceChipNamespace.libraryInspector.chip(snippetID: "rw-1", tag: "project/alpha") == "library.inspector.place.rw-1.project/alpha")

        let editorContainers = AXID.MetadataEditor.allCases.map(\.container)
        #expect(editorContainers.count == Set(editorContainers).count)

        let provenanceIDs = AXID.ProvenanceNamespace.allCases.flatMap { ns in
            [ns.loading, ns.retry, ns.copySessionID, ns.toggleTurns]
        }
        #expect(provenanceIDs.count == Set(provenanceIDs).count)
        #expect(all.contains(AXID.Library.Inspector.loading))
        #expect(all.contains(AXID.Library.Inspector.retry))
        #expect(AXID.Library.Inspector.retry == "library.inspector.retry")
        #expect(AXID.Library.Inspector.copySessionID != AXID.Library.Inspector.provenanceCopySessionID)
    }

    @Test("Rendered Library and Inspector tree has zero duplicate AX IDs and exposes handoff dock, delete bar, and locale-invariant root value")
    func libraryWindowHasNoDuplicateAXIDsAndExposesSemanticValues() async throws {
        try await withEnhancedAXEnabled {
            let dir = try makeTempDir("library")
            defer {
                try? FileManager.default.removeItem(at: dir)
            }
            let paths = try StoragePaths(
                dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
                antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
            )
            let env = [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ]
            let placeRef = try #require(PlaceRef(tag: "project/alpha"))
            let cardA = try #require(MemosWireFormat.parseMemo(
                id: "rw-lib-1",
                rawContent: "#rewind/ready #source/antigravity #project/alpha #role/claim\n\n> **Title:** Alpha Clip\n\nAlpha body text",
                createdAt: Date()
            ))
            let cardB = try #require(MemosWireFormat.parseMemo(
                id: "rw-lib-2",
                rawContent: "#rewind/ready #source/antigravity #project/alpha #role/evidence\n\n> **Title:** Beta Clip\n\nBeta body text",
                createdAt: Date().addingTimeInterval(-30)
            ))
            try HotCache(fileURL: paths.hotCacheFileURL).saveCards([cardA, cardB])

            let coord = try AppCoordinator(paths: paths, environment: env, capturer: AXRegistryUnusedCapturer(), language: .zhHans)
            let recordA = try #require(MemosWireFormat.parseSnippetRecord(
                id: cardA.id,
                rawContent: cardA.rawContent,
                createdAt: cardA.createdAt,
                dataOrigin: .remote
            ))
            let recordB = try #require(MemosWireFormat.parseSnippetRecord(
                id: cardB.id,
                rawContent: cardB.rawContent,
                createdAt: cardB.createdAt,
                dataOrigin: .remote
            ))
            coord.libraryRecords = [recordA, recordB]
            coord.places = [PlaceRecord(ref: placeRef, title: "Alpha Project", aliases: [], externalRef: nil, archived: false)]
            coord.libraryFocusedClipID = cardA.id
            coord.isLibraryInspectorPresented = true
            coord.checkedCardIDs = [cardA.id, cardB.id]
            coord.pendingDeleteConfirmation = PendingDeleteConfirmation(cardIDs: [cardA.id], allOfflinePending: false)

            let controller = LibraryWindowController(coordinator: coord, language: .zhHans) { _ in }
            controller.presentAndFocus()
            defer {
                controller.window?.orderOut(nil)
                drainAXRunLoop(0.03)
            }
            drainAXRunLoop(0.08)

            let window = try #require(controller.window)
            let counts = ownedAXIDCounts(in: window)
            let duplicates = counts.filter { $0.value > 1 }
            #expect(duplicates.isEmpty, "Unexpected duplicate AX identifiers in Library window: \(duplicates)")

            let idSet = Set(counts.keys)
            #expect(counts[AXID.Library.cardRole(cardA.id)] == 1)
            #expect(counts[AXID.Library.cardRole(cardB.id)] == 1)
            #expect(idSet.contains(AXID.PlaceChipNamespace.libraryCard.chip(snippetID: cardA.id, tag: placeRef.tag)))
            #expect(idSet.contains(AXID.PlaceChipNamespace.libraryCard.remove(snippetID: cardA.id, tag: placeRef.tag)))
            #expect(idSet.contains(AXID.PlaceChipNamespace.libraryInspector.chip(snippetID: cardA.id, tag: placeRef.tag)))
            #expect(idSet.contains(AXID.PlaceChipNamespace.libraryInspector.remove(snippetID: cardA.id, tag: placeRef.tag)))
            #expect(!idSet.contains(AXID.PlaceChipNamespace.hud.chip(snippetID: cardA.id, tag: placeRef.tag)))

            #expect(idSet.contains(AXID.Library.handoffDock))
            #expect(idSet.contains(AXID.Library.handoffDockClear))
            #expect(idSet.contains(AXID.Library.handoffDockPlace))
            #expect(idSet.contains(AXID.Library.handoffDockCompare))
            #expect(idSet.contains(AXID.Library.handoffDockLaunch))
            #expect(idSet.contains(AXID.Library.deleteConfirm))
            #expect(idSet.contains(AXID.Library.deleteConfirmCancel))
            #expect(idSet.contains(AXID.Library.deleteConfirmConfirm))
            #expect(idSet.contains(AXID.Library.Inspector.choosePlace))
            #expect(idSet.contains(AXID.Library.Inspector.archive))
            #expect(idSet.contains(AXID.Library.Inspector.delete))

            let zhRootNode = try #require(findAXNode(identifier: AXID.Library.root, in: window))
            let zhDockNode = try #require(findAXNode(identifier: AXID.Library.handoffDock, in: window))
            let zhRootValue = try #require(axValue(of: zhRootNode))
            #expect(zhRootValue == "scope=all;layout=bentoCards;items=2;selected=2;compare=0;tensions=1;inspector=open")

            let zhDockValue = try #require(axValue(of: zhDockNode))
            #expect(zhDockValue == "selected=2;compareEnabled=true")

            coord.setLanguage(.en)
            controller.updateLanguage(.en)
            drainAXRunLoop(0.06)

            let enRootNode = try #require(findAXNode(identifier: AXID.Library.root, in: window))
            let enDockNode = try #require(findAXNode(identifier: AXID.Library.handoffDock, in: window))
            #expect(axValue(of: enRootNode) == zhRootValue)
            #expect(axValue(of: enDockNode) == zhDockValue)
        }
    }

    @Test("LibraryReadingStripView keeps zero duplicate AX IDs across multi-link pairs and overlapping tensions")
    func libraryReadingStripMultiLinkAndOverlappingTensionsHaveZeroDuplicateAXIDs() async throws {
        try await withEnhancedAXEnabled {
            let dir = try makeTempDir("reading-strip-tensions")
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = try StoragePaths(
                dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
                antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
            )
            let env = [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ]
            let placeRef = try #require(PlaceRef(tag: "project/alpha"))
            let recordA = try #require(MemosWireFormat.parseSnippetRecord(
                id: "rw-strip-a",
                rawContent: "#rewind/ready #source/antigravity #project/alpha #role/claim\n\n> **Title:** Claim Alpha\n> **Link:** contradicts `rw-strip-b` · Direct conflict\n> **Link:** supersedes `rw-strip-b` · Newer draft\n\nClaim Alpha body",
                createdAt: Date(),
                dataOrigin: .remote
            ))
            let recordB = try #require(MemosWireFormat.parseSnippetRecord(
                id: "rw-strip-b",
                rawContent: "#rewind/ready #source/antigravity #project/alpha #role/claim\n\n> **Title:** Claim Beta\n\nClaim Beta body",
                createdAt: Date().addingTimeInterval(-30),
                dataOrigin: .remote
            ))

            let coord = try AppCoordinator(paths: paths, environment: env, capturer: AXRegistryUnusedCapturer(), language: .en)
            coord.libraryRecords = [recordA, recordB]
            coord.places = [PlaceRecord(ref: placeRef, title: "Alpha Project", aliases: [], externalRef: nil, archived: false)]
            coord.libraryLayoutMode = .readingStrip
            coord.libraryScope = .all
            coord.libraryFocusedClipID = recordA.id
            coord.isLibraryInspectorPresented = true

            let controller = LibraryWindowController(coordinator: coord, language: .en) { _ in }
            controller.presentAndFocus()
            defer {
                controller.window?.orderOut(nil)
                drainAXRunLoop(0.03)
            }
            drainAXRunLoop(0.08)

            let window = try #require(controller.window)
            let allScopeCounts = ownedAXIDCounts(in: window)
            let allScopeDupes = allScopeCounts.filter { $0.value > 1 }
            #expect(allScopeDupes.isEmpty, "Unexpected duplicate AX IDs in ReadingStrip (.all): \(allScopeDupes)")
            #expect(allScopeCounts[AXID.Library.readingStripLink("rw-strip-a", linkID: "outgoing:contradicts:rw-strip-b")] == 1)
            #expect(allScopeCounts[AXID.Library.readingStripLink("rw-strip-a", linkID: "outgoing:supersedes:rw-strip-b")] == 1)

            coord.libraryScope = .tensions
            drainAXRunLoop(0.08)
            #expect(coord.libraryProjection.tensions.count >= 2)
            let tensionCollapsedCounts = ownedAXIDCounts(in: window)
            let tensionCollapsedDupes = tensionCollapsedCounts.filter { $0.value > 1 }
            #expect(tensionCollapsedDupes.isEmpty, "Unexpected duplicate AX IDs in ReadingStrip (.tensions collapsed): \(tensionCollapsedDupes)")

            #expect(pressAXElement(identifier: AXID.Library.readingStripExpandAll, in: window))
            drainAXRunLoop(0.08)
            let tensionExpandedCounts = ownedAXIDCounts(in: window)
            let tensionExpandedDupes = tensionExpandedCounts.filter { $0.value > 1 }
            #expect(tensionExpandedDupes.isEmpty, "Unexpected duplicate AX IDs in ReadingStrip (.tensions expanded): \(tensionExpandedDupes)")

            let contradictionID = "contradiction:rw-strip-a|rw-strip-b"
            let unsupportedID = "unsupported_claim:rw-strip-a"
            #expect(tensionExpandedCounts[AXID.Library.readingStripRow("rw-strip-a", scopeID: contradictionID)] == 1)
            #expect(tensionExpandedCounts[AXID.Library.readingStripRow("rw-strip-a", scopeID: unsupportedID)] == 1)
            #expect(tensionExpandedCounts[AXID.PlaceChipNamespace.libraryCard.chip(snippetID: "rw-strip-a", tag: placeRef.tag, scopeID: contradictionID)] == 1)
            #expect(tensionExpandedCounts[AXID.PlaceChipNamespace.libraryCard.chip(snippetID: "rw-strip-a", tag: placeRef.tag, scopeID: unsupportedID)] == 1)
            #expect(tensionExpandedCounts[AXID.PlaceChipNamespace.libraryInspector.chip(snippetID: "rw-strip-a", tag: placeRef.tag)] == 1)
        }
    }

    @Test("QuickCapturePanel exposes all AppKit control IDs and locale-invariant panel semantic value without touching editor AXValue")
    func quickCapturePanelIDsAndSemanticValue() throws {
        let panel = QuickCapturePanel(language: .zhHans) { _, _, _ in
            .saved(cardID: "rw-qc-1", sourceTitle: "Quick Capture")
        }
        panel.present(preferences: CapturePreferences(enrichWithAI: true), places: [])
        defer {
            panel.panelWindow.orderOut(nil)
            drainAXRunLoop(0.02)
        }
        drainAXRunLoop(0.03)

        let window = panel.panelWindow
        #expect(axIdentifier(of: window) == AXID.QuickCapture.panel)
        let zhValue = axValue(of: window)
        #expect(zhValue == "hasOriginal=false;ai=true")

        let contentView = try #require(window.contentView)
        let viewIDs = Set(collectViewIdentifiers(in: contentView))
        let axIDs = Set(collectAXElements(in: window).map(\.identifier))
        for expected in [
            AXID.QuickCapture.editor,
            AXID.QuickCapture.save,
            AXID.QuickCapture.close,
            AXID.QuickCapture.chooseFile,
            AXID.QuickCapture.pasteImage,
            AXID.QuickCapture.removeFile,
            AXID.QuickCapture.status,
            AXID.QuickCapture.fileLabel,
            AXID.QuickCapture.place,
            AXID.QuickCapture.tags,
            AXID.QuickCapture.ai
        ] {
            #expect(viewIDs.contains(expected), "Missing QuickCapture view AX ID: \(expected)")
        }
        for expectedVisibleAX in [
            AXID.QuickCapture.panel,
            AXID.QuickCapture.editor,
            AXID.QuickCapture.save,
            AXID.QuickCapture.close,
            AXID.QuickCapture.chooseFile,
            AXID.QuickCapture.pasteImage,
            AXID.QuickCapture.place,
            AXID.QuickCapture.tags,
            AXID.QuickCapture.ai
        ] {
            #expect(axIDs.contains(expectedVisibleAX), "Missing QuickCapture live AX tree ID: \(expectedVisibleAX)")
        }

        panel.updateLanguage(.en)
        #expect(axValue(of: window) == zhValue)

        panel.present(preferences: CapturePreferences(enrichWithAI: false), places: [])
        #expect(axValue(of: window) == "hasOriginal=false;ai=false")

        if let editorNode = findAXNode(identifier: AXID.QuickCapture.editor, in: window) {
            #expect(axValue(of: editorNode) == "")
        }
    }

    @Test("StatusTextTray exposes tray IDs and locale-invariant semantic value on tray.panel")
    func statusTextTrayIDsAndSemanticValue() async throws {
        try await withEnhancedAXEnabled {
            Self.cleanSuite(Self.suiteName)
            let dir = try makeTempDir("tray")
            let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
            defer {
                Self.cleanSuite(Self.suiteName)
                try? FileManager.default.removeItem(at: dir)
            }

            let paths = try StoragePaths(
                dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
                antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
            )
            let env = [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ]
            let card = try #require(MemosWireFormat.parseMemo(
                id: "rw-tray-1",
                rawContent: "#rewind/ready #source/web\n\n> **Title:** Tray Clip\n\nTray verbatim",
                createdAt: Date()
            ))
            try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])
            let coord = try AppCoordinator(paths: paths, environment: env, capturer: AXRegistryUnusedCapturer(), language: .zhHans)
            let appearance = AppAppearancePreferences(defaults: defaults, applyPolicy: { _ in true })
            appearance.setShowsRecentTrayClips(true)

            let tray = StatusTextTray(
                coordinator: coord,
                appearance: appearance,
                onCommand: { _ in },
                onMore: {},
                onSaved: {}
            )
            let display = StatusTrayDisplayGeometry(
                frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: NSRect(x: 0, y: 40, width: 1440, height: 830),
                fallbackMenuBarHeight: 30
            )
            let anchor = StatusTrayAnchorContext(anchorRect: NSRect(x: 900, y: 870, width: 28, height: 30), display: display)
            let zhSnapshot = MenuStatusSnapshot(
                isHUDVisible: false,
                hotCardCount: 1,
                checkedCardCount: 0,
                pendingOutboxCount: 2,
                connection: .configured(hostSummary: "memos.example.com", baseURL: URL(string: "https://memos.example.com")!),
                isPluginReady: true,
                isDSHPluginReady: true,
                pluginSummary: "ok",
                isAccessibilityTrusted: true,
                recentCards: [MenuStatusSnapshot.RecentCardItem(id: card.id, titlePreview: "Tray Clip", sourcePlatform: "web", isChecked: false)],
                conversationHost: .antigravity,
                language: .zhHans
            )
            tray.show(anchorContext: anchor, snapshot: zhSnapshot)
            defer {
                tray.close()
                drainAXRunLoop(0.02)
            }
            drainAXRunLoop(0.06)

            let panel = tray.panelWindow
            #expect(axIdentifier(of: panel) == AXID.StatusTray.panel)
            let zhPanelValue = try #require(axValue(of: panel))
            #expect(zhPanelValue == "pending=2;cards=1")

            let ids = Set(collectAXElements(in: panel).map(\.identifier))
            #expect(ids.contains(AXID.StatusTray.openLibrary))
            #expect(ids.contains(AXID.StatusTray.more))
            #expect(ids.contains(AXID.StatusTray.captureSelection))
            #expect(ids.contains(AXID.StatusTray.quickCapture))
            #expect(ids.contains(AXID.StatusTray.toggleHUD))
            #expect(ids.contains(AXID.StatusTray.pendingSync))
            #expect(ids.contains(AXID.StatusTray.card(card.id)))

            let enSnapshot = MenuStatusSnapshot(
                isHUDVisible: false,
                hotCardCount: 1,
                checkedCardCount: 0,
                pendingOutboxCount: 2,
                connection: .configured(hostSummary: "memos.example.com", baseURL: URL(string: "https://memos.example.com")!),
                isPluginReady: true,
                isDSHPluginReady: true,
                pluginSummary: "ok",
                isAccessibilityTrusted: true,
                recentCards: [MenuStatusSnapshot.RecentCardItem(id: card.id, titlePreview: "Tray Clip", sourcePlatform: "web", isChecked: false)],
                conversationHost: .antigravity,
                language: .en
            )
            tray.update(enSnapshot)
            drainAXRunLoop(0.04)
            #expect(axValue(of: panel) == zhPanelValue)

            let emptySnapshot = MenuStatusSnapshot(
                isHUDVisible: false,
                hotCardCount: 0,
                checkedCardCount: 0,
                pendingOutboxCount: 0,
                connection: .unconfigured,
                isPluginReady: true,
                isDSHPluginReady: true,
                pluginSummary: "ok",
                isAccessibilityTrusted: true,
                recentCards: [],
                conversationHost: .antigravity,
                language: .en
            )
            tray.update(emptySnapshot)
            tray.captureState = .idle
            drainAXRunLoop(0.06)
            let idleCounts = ownedAXIDCounts(in: panel)
            #expect(idleCounts.filter { $0.value > 1 }.isEmpty, "Duplicate AX IDs in tray .idle: \(idleCounts.filter { $0.value > 1 })")
            #expect(idleCounts[AXID.StatusTray.dropWell] == 1)

            tray.captureState = .saving
            drainAXRunLoop(0.06)
            let savingCounts = ownedAXIDCounts(in: panel)
            #expect(savingCounts.filter { $0.value > 1 }.isEmpty, "Duplicate AX IDs in tray .saving: \(savingCounts.filter { $0.value > 1 })")
            #expect(savingCounts[AXID.StatusTray.savingStatus] == 1)

            tray.captureState = .retry("dropped text", message: "Save failed")
            drainAXRunLoop(0.06)
            let retryCounts = ownedAXIDCounts(in: panel)
            #expect(retryCounts.filter { $0.value > 1 }.isEmpty, "Duplicate AX IDs in tray .retry: \(retryCounts.filter { $0.value > 1 })")
            #expect(retryCounts[AXID.StatusTray.retryStatus] == 1)
            #expect(retryCounts[AXID.StatusTray.retrySave] == 1)
            #expect(retryCounts[AXID.StatusTray.discardDrop] == 1)
            tray.captureState = .idle
        }
    }

    @Test("StatusItemController preserves toolTip == nil and exposes locale-invariant semantic accessibilityValue")
    func statusItemButtonToolTipNilAndSemanticValue() throws {
        _ = AppShortcutsTests.defaults

        var snapshot = MenuStatusSnapshot(
            isHUDVisible: false,
            hotCardCount: 0,
            checkedCardCount: 0,
            pendingOutboxCount: 0,
            connection: .unconfigured,
            isPluginReady: true,
            isDSHPluginReady: true,
            pluginSummary: "ok",
            isAccessibilityTrusted: true,
            recentCards: [],
            language: .zhHans
        )
        let shortcuts = AppShortcuts(language: .zhHans) { _ in }
        let controller = StatusItemController(
            shortcuts: shortcuts,
            snapshotProvider: { snapshot },
            onCommand: { _ in }
        )
        defer {
            NSStatusBar.system.removeStatusItem(controller.statusItem)
            shortcuts.stop()
        }

        let button = try #require(controller.statusItem.button)
        #expect(button.toolTip == nil)
        #expect(button.accessibilityValue() as? String == "pending=0;online=false")
        #expect(button.cell?.accessibilityValue() as? String == "pending=0;online=false")

        snapshot = MenuStatusSnapshot(
            isHUDVisible: false,
            hotCardCount: 1,
            checkedCardCount: 0,
            pendingOutboxCount: 3,
            connection: .configured(hostSummary: "memos.example.com", baseURL: URL(string: "https://memos.example.com")!),
            isPluginReady: true,
            isDSHPluginReady: true,
            pluginSummary: "ok",
            isAccessibilityTrusted: true,
            recentCards: [],
            language: .zhHans
        )
        controller.refreshIcon()
        #expect(button.toolTip == nil)
        let zhOnlineValue = button.accessibilityValue() as? String
        #expect(zhOnlineValue == "pending=3;online=true")
        #expect(button.cell?.accessibilityValue() as? String == "pending=3;online=true")

        snapshot = MenuStatusSnapshot(
            isHUDVisible: false,
            hotCardCount: 1,
            checkedCardCount: 0,
            pendingOutboxCount: 5,
            connection: .configured(hostSummary: "memos.example.com", baseURL: URL(string: "https://memos.example.com")!),
            isPluginReady: true,
            isDSHPluginReady: true,
            pluginSummary: "ok",
            isAccessibilityTrusted: true,
            recentCards: [],
            language: .en
        )
        controller.refreshIcon()
        #expect(button.toolTip == nil)
        #expect(button.accessibilityValue() as? String == "pending=5;online=true")
        #expect(button.cell?.accessibilityValue() as? String == "pending=5;online=true")
    }

    @Test("HUD and Settings expose locale-invariant semantic accessibilityValue across zh-Hans and en and label hidden pickers")
    func hudAndSettingsSemanticValuesAcrossLocales() async throws {
        try await withEnhancedAXEnabled {
            _ = AppShortcutsTests.defaults
            Self.cleanSuite(Self.suiteName)
            let dir = try makeTempDir("hud-settings")
            let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
            defer {
                Self.cleanSuite(Self.suiteName)
                try? FileManager.default.removeItem(at: dir)
            }

            let paths = try StoragePaths(
                dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
                antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
            )
            let env = [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ]
            let card = try #require(MemosWireFormat.parseMemo(
                id: "rw-hud-1",
                rawContent: "#rewind/ready #source/antigravity\n\n> **Title:** HUD Clip\n\nHUD body",
                createdAt: Date()
            ))
            try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])
            let coord = try AppCoordinator(paths: paths, environment: env, capturer: AXRegistryUnusedCapturer(), language: .zhHans)
            let shortcuts = AppShortcuts(language: .zhHans) { _ in }
            let panel = QuickPeekHUDPanel(coordinator: coord, shortcuts: shortcuts) { _ in }
            panel.presentNonActivating()
            defer {
                panel.orderOut(nil)
                shortcuts.stop()
                drainAXRunLoop(0.02)
            }
            drainAXRunLoop(0.06)

            let zhHUDRoot = try #require(findAXNode(identifier: AXID.HUD.root, in: panel))
            let zhLaunch = try #require(findAXNode(identifier: AXID.HUD.launch, in: panel))
            let zhHost = try #require(findAXNode(identifier: AXID.HUD.conversationHost, in: panel))
            #expect(axLabel(of: zhHost) == AppStrings.conversationHostLabel(in: .zhHans))
            let zhHUDRootVal = try #require(axValue(of: zhHUDRoot))
            #expect(zhHUDRootVal == "section=hot;filter=all;selected=0;host=antigravity;cards=1")
            #expect(axValue(of: zhLaunch) == "enabled=false;selected=0;host=antigravity")
            #expect(findAXNode(identifier: AXID.HUD.card(card.id), in: panel) != nil)

            coord.toggleCheck(for: card.id)
            drainAXRunLoop(0.05)
            let checkedRootNode = try #require(findAXNode(identifier: AXID.HUD.root, in: panel))
            let checkedLaunchNode = try #require(findAXNode(identifier: AXID.HUD.launch, in: panel))
            let checkedRootVal = try #require(axValue(of: checkedRootNode))
            let checkedLaunchVal = try #require(axValue(of: checkedLaunchNode))
            #expect(checkedRootVal == "section=hot;filter=all;selected=1;host=antigravity;cards=1")
            #expect(checkedLaunchVal == "enabled=true;selected=1;host=antigravity")

            coord.setLanguage(.en)
            drainAXRunLoop(0.05)
            let enHUDRootNode = try #require(findAXNode(identifier: AXID.HUD.root, in: panel))
            let enHUDLaunchNode = try #require(findAXNode(identifier: AXID.HUD.launch, in: panel))
            #expect(axValue(of: enHUDRootNode) == checkedRootVal)
            #expect(axValue(of: enHUDLaunchNode) == checkedLaunchVal)

            let appearance = AppAppearancePreferences(
                defaults: defaults,
                applyPolicy: { _ in true },
                preferredLanguagesProvider: { ["zh-Hans-CN"] }
            )
            appearance.setLanguagePreference(.zhHans)
            coord.setLanguage(.zhHans)
            let nav = SettingsNavigationModel(selectedPage: .agents)
            let settingsWindow = NSWindow(
                contentRect: NSRect(origin: .zero, size: SettingsLayout.contentSize),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            settingsWindow.isReleasedWhenClosed = false
            settingsWindow.contentView = NSHostingView(rootView: SettingsRootView(
                coordinator: coord,
                appearance: appearance,
                shortcuts: shortcuts,
                permissionState: AccessibilityPermissionState { true },
                navigationModel: nav,
                onCommand: { _ in },
                onClose: { settingsWindow.orderOut(nil) }
            ))
            settingsWindow.orderFrontRegardless()
            defer {
                settingsWindow.orderOut(nil)
                drainAXRunLoop(0.02)
            }
            drainAXRunLoop(0.06)

            let zhAIModeNode = try #require(findAXNode(identifier: AXID.Settings.aiAccessMode, in: settingsWindow))
            #expect(axLabel(of: zhAIModeNode) == AppStrings.aiAccessPermissionRowTitle(in: .zhHans))
            let zhAIStatusNode = try #require(findAXNode(identifier: AXID.Settings.aiAccessStatus, in: settingsWindow))
            let zhAIVal = try #require(axValue(of: zhAIStatusNode))
            #expect(zhAIVal == "mode=read_write;envManaged=false")
            #expect(axValue(of: zhAIModeNode) != zhAIVal)

            appearance.setLanguagePreference(.en)
            coord.setLanguage(.en)
            drainAXRunLoop(0.06)
            let enAIModeNode = try #require(findAXNode(identifier: AXID.Settings.aiAccessMode, in: settingsWindow))
            #expect(axLabel(of: enAIModeNode) == AppStrings.aiAccessPermissionRowTitle(in: .en))
            let enAIStatusNode = try #require(findAXNode(identifier: AXID.Settings.aiAccessStatus, in: settingsWindow))
            #expect(axValue(of: enAIStatusNode) == zhAIVal)

            coord.environment[StoragePaths.aiAccessEnvironmentKey] = "read_only"
            drainAXRunLoop(0.06)
            let lockedAIStatusNode = try #require(findAXNode(identifier: AXID.Settings.aiAccessStatus, in: settingsWindow))
            #expect(axValue(of: lockedAIStatusNode) == "mode=read_only;envManaged=true")

            nav.selectedPage = .general
            drainAXRunLoop(0.06)
            let langPickerNode = try #require(findAXNode(identifier: AXID.Settings.language, in: settingsWindow))
            #expect(axLabel(of: langPickerNode) == AppStrings.displayLanguageTitle(in: .en))

            nav.selectedPage = .capture
            drainAXRunLoop(0.06)
            let placePickerNode = try #require(findAXNode(identifier: AXID.Settings.capturePlace, in: settingsWindow))
            #expect(axLabel(of: placePickerNode) == "Default Place")
        }
    }
}
