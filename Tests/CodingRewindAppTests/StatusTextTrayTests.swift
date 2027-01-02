// SPDX-License-Identifier: MIT

import AppKit
@testable import CodingRewindCore
import Foundation
@testable import CodingRewindApp
import Testing

private struct StatusTrayUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

extension AppShortcutsTests {
    @Suite(.serialized)
    @MainActor
    struct StatusTextTrayTests {
    private static let appearanceSuite = "dev.codingrewind.qa.appearance"
    private static let standardDisplay = StatusTrayDisplayGeometry(
        frame: NSRect(x: 0, y: 0, width: 2560, height: 1440),
        visibleFrame: NSRect(x: 0, y: 80, width: 2560, height: 1330),
        fallbackMenuBarHeight: 30
    )

    nonisolated private static func cleanSuite(_ suiteName: String) {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        _ = CFPreferencesAppSynchronize(suiteName as CFString)
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: plistURL)
    }

    @Test("The tray accepts selected text with its original UTF-8 bytes")
    func preservesText() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = "  if ready:\n\tsend(\"你好\")  \n"
        board.setString(original, forType: .string)
        let dropped = try #require(StatusTextDropView.text(from: board))
        #expect(Array(dropped.utf8) == Array(original.utf8))
    }

    @Test("Files and the tray's own cards cannot create a new text clip")
    func rejectsNonSelectionDrags() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("reference.txt", forType: .string)
        board.setString("file:///reference.txt", forType: .fileURL)
        #expect(StatusTextDropView.text(from: board) == nil)

        board.clearContents()
        board.setString("already saved", forType: .string)
        board.setData(Data(), forType: StatusTextDropView.cardMarker)
        #expect(StatusTextDropView.text(from: board) == nil)
    }

    @Test("Placement centers panel horizontally beneath status item with centered arrow")
    func placementCentersUnderStatusItem() {
        let anchor = NSRect(x: 1748, y: 1410, width: 30, height: 30)
        let placement = StatusTrayPopoverPlacement.resolve(
            anchor: anchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: Self.standardDisplay
        )

        #expect(placement.panelFrame.midX == 1763)
        #expect(placement.resolvedAlign == .center)
        #expect(placement.showsArrow)
        #expect(placement.arrowHeight == StatusTrayMetrics.arrowSize.height)
        #expect(placement.arrowCenterX == placement.panelFrame.width / 2)
        #expect(placement.panelFrame.maxY == 1410 - StatusTrayMetrics.sideOffset)
    }

    @Test("Right-edge collision clamps panel and tracks arrow within arrow padding bounds")
    func placementClampsRightEdgeWithArrowTracking() {
        let trackingAnchor = NSRect(x: 2470, y: 1410, width: 28, height: 30)
        let tracking = StatusTrayPopoverPlacement.resolve(
            anchor: trackingAnchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: Self.standardDisplay
        )
        #expect(tracking.panelFrame.maxX == 2560 - StatusTrayMetrics.collisionPadding)
        #expect(tracking.resolvedAlign == .end)
        #expect(tracking.showsArrow)
        #expect(tracking.panelFrame.minX + tracking.arrowCenterX == 2484)

        let extremeAnchor = NSRect(x: 2510, y: 1410, width: 28, height: 30)
        let extreme = StatusTrayPopoverPlacement.resolve(
            anchor: extremeAnchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: Self.standardDisplay
        )
        let maxArrowCenterX = extreme.panelFrame.width
            - (StatusTrayMetrics.cornerRadius + StatusTrayMetrics.arrowSize.width / 2 + StatusTrayMetrics.arrowPadding)
        #expect(extreme.panelFrame.maxX == 2560 - StatusTrayMetrics.collisionPadding)
        #expect(extreme.resolvedAlign == .end)
        #expect(extreme.showsArrow)
        #expect(extreme.arrowCenterX == maxArrowCenterX)
        #expect(extreme.panelFrame.minX + extreme.arrowCenterX <= 2524)
    }

    @Test("Left-edge collision clamps panel and keeps arrow inside padding bounds")
    func placementClampsLeftEdgeWithArrowTracking() {
        let minArrowCenterX = StatusTrayMetrics.cornerRadius
            + StatusTrayMetrics.arrowSize.width / 2
            + StatusTrayMetrics.arrowPadding

        let extremeAnchor = NSRect(x: 10, y: 1410, width: 28, height: 30)
        let extreme = StatusTrayPopoverPlacement.resolve(
            anchor: extremeAnchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: Self.standardDisplay
        )
        #expect(extreme.panelFrame.minX == StatusTrayMetrics.collisionPadding)
        #expect(extreme.resolvedAlign == .start)
        #expect(extreme.showsArrow)
        #expect(extreme.arrowCenterX == minArrowCenterX)

        let trackingAnchor = NSRect(x: 80, y: 1410, width: 28, height: 30)
        let tracking = StatusTrayPopoverPlacement.resolve(
            anchor: trackingAnchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: Self.standardDisplay
        )
        #expect(tracking.panelFrame.minX == StatusTrayMetrics.collisionPadding)
        #expect(tracking.resolvedAlign == .start)
        #expect(tracking.panelFrame.minX + tracking.arrowCenterX == 94)
    }

    @Test("Notch obstruction hides arrow while keeping panel inside visible frame")
    func placementHidesArrowBehindNotch() {
        let notchedDisplay = StatusTrayDisplayGeometry(
            frame: NSRect(x: 0, y: 0, width: 1512, height: 1117),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 1080),
            auxiliaryTopRightArea: NSRect(x: 900, y: 1080, width: 612, height: 37),
            fallbackMenuBarHeight: 37
        )

        let obstructedAnchor = NSRect(x: 760, y: 1080, width: 28, height: 37)
        let obstructed = StatusTrayPopoverPlacement.resolve(
            anchor: obstructedAnchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: notchedDisplay
        )
        #expect(!obstructed.showsArrow)
        #expect(obstructed.arrowHeight == 0)
        #expect(obstructed.panelFrame.height == 220)
        #expect(notchedDisplay.visibleFrame.contains(obstructed.panelFrame))

        let clearAnchor = NSRect(x: 1100, y: 1080, width: 28, height: 37)
        let clear = StatusTrayPopoverPlacement.resolve(
            anchor: clearAnchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: notchedDisplay
        )
        #expect(clear.showsArrow)
        #expect(clear.arrowHeight == StatusTrayMetrics.arrowSize.height)
    }

    @Test("Dynamic height resizing keeps top edge pinned")
    func dynamicHeightResizeKeepsTopEdgePinned() {
        let anchor = NSRect(x: 1748, y: 1410, width: 30, height: 30)
        let tall = StatusTrayPopoverPlacement.resolve(
            anchor: anchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 220),
            display: Self.standardDisplay
        )
        let short = StatusTrayPopoverPlacement.resolve(
            anchor: anchor,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: 160),
            display: Self.standardDisplay
        )

        #expect(short.panelFrame.maxY == tall.panelFrame.maxY)
        #expect(tall.panelFrame.height - short.panelFrame.height == 60)
        #expect(short.panelFrame.minY - tall.panelFrame.minY == 60)
    }

    @Test("Multi-display anchor resolution tracks pointer display and preserves button anchor for non-pointer triggers")
    func multiDisplayAnchorResolution() throws {
        let primary = Self.standardDisplay
        let secondaryTop = StatusTrayDisplayGeometry(
            frame: NSRect(x: 118, y: 1440, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 118, y: 1440, width: 1920, height: 1080),
            fallbackMenuBarHeight: 30
        )
        let displays = [primary, secondaryTop]
        let buttonRect = NSRect(x: 1748, y: 1410, width: 30, height: 30)

        let primaryClick = try #require(StatusTrayAnchorResolver.resolve(
            buttonScreenRect: buttonRect,
            buttonDisplayIndex: 0,
            displays: displays,
            mouseLocation: NSPoint(x: 1763, y: 1425),
            triggeredByPointer: true
        ))
        #expect(primaryClick.display == primary)
        #expect(primaryClick.anchorRect == buttonRect)

        let secondaryClick = try #require(StatusTrayAnchorResolver.resolve(
            buttonScreenRect: buttonRect,
            buttonDisplayIndex: 0,
            displays: displays,
            mouseLocation: NSPoint(x: 1420, y: 2512),
            triggeredByPointer: true
        ))
        #expect(secondaryClick.display == secondaryTop)
        #expect(secondaryClick.anchorRect.midX == 1420)
        #expect(secondaryClick.anchorRect.minY == 2490)
        #expect(secondaryClick.anchorRect.minY != 2512)
        #expect(secondaryClick.anchorRect.maxY == 2520)

        let nonPointer = try #require(StatusTrayAnchorResolver.resolve(
            buttonScreenRect: buttonRect,
            buttonDisplayIndex: 0,
            displays: displays,
            mouseLocation: NSPoint(x: 1420, y: 2512),
            triggeredByPointer: false
        ))
        #expect(nonPointer.display == primary)
        #expect(nonPointer.anchorRect == buttonRect)
    }

    @Test("Outside pointer tracker dismisses stationary outside clicks and preserves drags and inside clicks")
    func outsidePointerTrackerDistinguishesClicksFromDrags() {
        var tracker = StatusTrayOutsidePointerTracker()

        tracker.handleMouseDown(at: NSPoint(x: 500, y: 500), insidePanel: false, insideAnchor: false)
        let stationaryOutside = tracker.handleMouseUp(at: NSPoint(x: 502, y: 502), insidePanel: false, insideAnchor: false)
        #expect(stationaryOutside)

        tracker.handleMouseDown(at: NSPoint(x: 500, y: 500), insidePanel: false, insideAnchor: false)
        let externalDrag = tracker.handleMouseUp(at: NSPoint(x: 504, y: 500), insidePanel: false, insideAnchor: false)
        #expect(!externalDrag)

        tracker.handleMouseDown(at: NSPoint(x: 500, y: 500), insidePanel: false, insideAnchor: false)
        let dragIntoPanel = tracker.handleMouseUp(at: NSPoint(x: 501, y: 501), insidePanel: true, insideAnchor: false)
        #expect(!dragIntoPanel)

        tracker.handleMouseDown(at: NSPoint(x: 1600, y: 1250), insidePanel: true, insideAnchor: false)
        let insidePanel = tracker.handleMouseUp(at: NSPoint(x: 1600, y: 1250), insidePanel: true, insideAnchor: false)
        #expect(!insidePanel)

        tracker.handleMouseDown(at: NSPoint(x: 1763, y: 1425), insidePanel: false, insideAnchor: true)
        let insideAnchor = tracker.handleMouseUp(at: NSPoint(x: 1763, y: 1425), insidePanel: false, insideAnchor: true)
        #expect(!insideAnchor)
    }

    @Test("Dismissal policy blocks only Escape and outside press while capture is non-dismissible")
    func dismissalPolicyEvaluatesDismissibleAndLockedStates() {
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .escapeKey, isDismissible: true) == .close(.escapeKey))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .outsidePress, isDismissible: true) == .close(.outsidePress))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .triggerPress, isDismissible: true) == .close(.triggerPress))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .actionCompleted, isDismissible: true) == .close(.actionCompleted))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .spaceChanged, isDismissible: true) == .close(.spaceChanged))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .programmatic, isDismissible: true) == .close(.programmatic))

        #expect(
            StatusTrayDismissalPolicy.evaluate(reason: .escapeKey, isDismissible: false)
                == .keepOpen(blockedReason: .escapeKey)
        )
        #expect(
            StatusTrayDismissalPolicy.evaluate(reason: .outsidePress, isDismissible: false)
                == .keepOpen(blockedReason: .outsidePress)
        )
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .triggerPress, isDismissible: false) == .close(.triggerPress))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .actionCompleted, isDismissible: false) == .close(.actionCompleted))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .spaceChanged, isDismissible: false) == .close(.spaceChanged))
        #expect(StatusTrayDismissalPolicy.evaluate(reason: .programmatic, isDismissible: false) == .close(.programmatic))
    }

    @Test("Dragging an unchanged tray preview uses the latest verbatim text")
    func trayDragReflectsBodyOnlyEdits() throws {
        try withTrayFixture { coordinator, appearance in
            let tray = StatusTextTray(coordinator: coordinator, appearance: appearance,
                                      onCommand: { _ in }, onMore: {}, onSaved: {})
            defer { tray.close() }
            let anchor = StatusTrayAnchorContext(anchorRect: NSRect(x: 500, y: 1410, width: 30, height: 30),
                                                 display: Self.standardDisplay)
            @MainActor func snapshot() -> MenuStatusSnapshot {
                coordinator.menuStatusSnapshot(isHUDVisible: false, isAccessibilityTrusted: true)
            }
            let card = try #require(coordinator.cards.first)
            let before = snapshot()
            tray.show(anchorContext: anchor, snapshot: before)
            let button = try #require(tray.panelWindow.contentView?.control(
                StatusTrayCardButton.self, identifiedBy: AXID.StatusTray.card(card.id)
            ))
            #expect(button.original == card.verbatimText)

            let edited = try #require(MemosWireFormat.parseMemo(
                id: card.id,
                rawContent: "#rewind/ready #source/antigravity\n\nMenu bar tray regression sample clip\n\tupdated body",
                createdAt: card.createdAt
            ))
            coordinator.updateLocalCards { $0 = [edited] }
            let after = snapshot()
            #expect(before.recentCards == after.recentCards)
            tray.update(after)
            #expect(button.original == edited.verbatimText)
        }
    }

    private func withTrayFixture(_ run: (AppCoordinator, AppAppearancePreferences) throws -> Void) throws {
        Self.cleanSuite(Self.appearanceSuite)
        let defaults = try #require(UserDefaults(suiteName: Self.appearanceSuite))
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/status-tray-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer {
            Self.cleanSuite(Self.appearanceSuite)
            try? FileManager.default.removeItem(at: dir)
        }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let card = try #require(MemosWireFormat.parseMemo(
            id: "rw-tray-1",
            rawContent: "#rewind/ready #source/antigravity\n\nMenu bar tray regression sample clip\noriginal body",
            createdAt: Date()
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])

        let env: [String: String] = [
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let coordinator = try AppCoordinator(
            paths: paths,
            environment: env,
            capturer: StatusTrayUnusedCapturer(),
            dshReadinessCheck: { true }
        )
        let appearance = AppAppearancePreferences(defaults: defaults, applyPolicy: { _ in true })
        appearance.setShowsRecentTrayClips(true)

        try run(coordinator, appearance)
    }

    @Test("Live tray shows centered, shrinks with pinned top edge on toggle, and closes on Escape")
    func liveTrayLifecycleAndDynamicResize() throws {
        try withTrayFixture(verifyLiveTray)
    }

    private func verifyLiveTray(coordinator: AppCoordinator, appearance: AppAppearancePreferences) throws {
        let card = try #require(coordinator.cards.first)
        var openChanges: [Bool] = []
        let tray = StatusTextTray(
            coordinator: coordinator,
            appearance: appearance,
            onCommand: { _ in },
            onMore: {},
            onSaved: {},
            onOpenChange: { openChanges.append($0) }
        )
        defer { tray.close() }

        let display: StatusTrayDisplayGeometry
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            display = StatusTrayDisplayGeometry(screen: screen)
        } else {
            display = StatusTrayDisplayGeometry(
                frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: NSRect(x: 0, y: 40, width: 1440, height: 830),
                fallbackMenuBarHeight: 30
            )
        }
        let anchorMidX = round(display.visibleFrame.midX)
        let anchor = NSRect(
            x: anchorMidX - 15,
            y: display.menuBarBottomY,
            width: 30,
            height: max(display.frame.maxY - display.menuBarBottomY, 24)
        )
        let anchorContext = StatusTrayAnchorContext(anchorRect: anchor, display: display)
        let snapshot = MenuStatusSnapshot(
            isHUDVisible: false,
            hotCardCount: 1,
            checkedCardCount: 0,
            pendingOutboxCount: 0,
            connection: .unconfigured,
            isPluginReady: true,
            isDSHPluginReady: true,
            pluginSummary: L10n.pluginInstalledSummary(in: .zhHans),
            isAccessibilityTrusted: true,
            recentCards: [
                MenuStatusSnapshot.RecentCardItem(
                    id: card.id,
                    titlePreview: "Menu bar tray regression sample clip",
                    sourcePlatform: "antigravity",
                    isChecked: false
                )
            ],
            language: .zhHans
        )

        tray.show(anchorContext: anchorContext, snapshot: snapshot)

        #expect(tray.isVisible)
        #expect(openChanges == [true])
        #expect(tray.panelFrame.midX == anchor.midX)
        #expect(tray.currentPlacement.resolvedAlign == .center)

        let expandedFrame = tray.panelFrame

        let emptySnapshot = MenuStatusSnapshot(
            isHUDVisible: false,
            hotCardCount: 0,
            checkedCardCount: 0,
            pendingOutboxCount: 0,
            connection: .unconfigured,
            isPluginReady: true,
            isDSHPluginReady: true,
            pluginSummary: L10n.pluginInstalledSummary(in: .zhHans),
            isAccessibilityTrusted: true,
            recentCards: [],
            language: .zhHans
        )
        tray.update(emptySnapshot)

        let emptyRecentFrame = tray.panelFrame
        #expect(emptyRecentFrame.height < expandedFrame.height)
        #expect(emptyRecentFrame.maxY == expandedFrame.maxY)
        #expect(emptyRecentFrame.midX == anchor.midX)

        tray.update(snapshot)
        #expect(tray.panelFrame.height == expandedFrame.height)
        #expect(tray.panelFrame.maxY == expandedFrame.maxY)

        appearance.setShowsRecentTrayClips(false)
        tray.relayoutIfNeeded()

        let compactFrame = tray.panelFrame
        #expect(compactFrame.height < emptyRecentFrame.height)
        #expect(compactFrame.maxY == expandedFrame.maxY)
        #expect(compactFrame.midX == anchor.midX)

        let cmdEscape = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        #expect(!tray.handleEscapeKey(cmdEscape))
        #expect(tray.isVisible)

        let decision = tray.requestDismiss(reason: .escapeKey)
        #expect(decision == .close(.escapeKey))
        #expect(!tray.isVisible)
        #expect(openChanges == [true, false])
    }
    }
}
