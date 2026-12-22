// SPDX-License-Identifier: MIT
// Two-phase non-intrusive selection probe and floating capsule adapted from GaimsDevSoftware/linuxpop (MIT) and p0deje/Maccy (MIT).

import AppKit
import ApplicationServices
import CodingRewindCore
import KeyboardShortcuts
import Observation
import SwiftUI

package enum SelectionPopupHost: Equatable, Sendable {
    case antigravity
    case chatGPTApp
    case geminiApp

    package init?(bundleIdentifier: String?) {
        if bundleIdentifier == AppBundleID.antigravity {
            self = .antigravity
        } else if AppBundleID.isChatGPTDesktop(bundleIdentifier) {
            self = .chatGPTApp
        } else if bundleIdentifier == AppBundleID.gemini {
            self = .geminiApp
        } else {
            return nil
        }
    }

    package var preferredVerticalPlacement: SelectionPopupLayout.VerticalPlacement {
        switch self {
        case .antigravity, .geminiApp: .above
        case .chatGPTApp: .below
        }
    }
}

package enum SelectionPopupStyleMetrics {
    package static let pillHeight: CGFloat = 26
    package static let shadowOutset: CGFloat = 8
    package static let minPillWidth: CGFloat = 64
    package static let horizontalPadding: CGFloat = 10
    package static let itemSpacing: CGFloat = 5
}

package struct SelectionGestureEvaluator: Equatable, Sendable {
    package static let minimumDragDistance: CGFloat = 6.0
    private static let keyboardNavigationKeyCodes: Set<UInt16> = [115, 119, 123, 124, 125, 126]

    package static func isKeyboardSelectionNavigationKey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifierFlags.contains(.shift)
            && !modifierFlags.contains(.control)
            && keyboardNavigationKeyCodes.contains(keyCode)
    }

    package struct Sample: Equatable, Sendable {
        package let mouseDownPoint: CGPoint
        package let mouseUpPoint: CGPoint
        package let clickCount: Int
        package let modifierFlags: NSEvent.ModifierFlags

        package init(
            mouseDownPoint: CGPoint,
            mouseUpPoint: CGPoint,
            clickCount: Int,
            modifierFlags: NSEvent.ModifierFlags = []
        ) {
            self.mouseDownPoint = mouseDownPoint
            self.mouseUpPoint = mouseUpPoint
            self.clickCount = clickCount
            self.modifierFlags = modifierFlags
        }

        package var dragDistance: CGFloat {
            hypot(mouseUpPoint.x - mouseDownPoint.x, mouseUpPoint.y - mouseDownPoint.y)
        }

        package var qualifies: Bool {
            dragDistance >= SelectionGestureEvaluator.minimumDragDistance
                || clickCount >= 2
                || modifierFlags.contains(.shift)
        }
    }

    package private(set) var mouseDownPoint: CGPoint?
    package private(set) var mouseDownClickCount: Int = 0
    package private(set) var mouseDownModifierFlags: NSEvent.ModifierFlags = []

    package init() {}

    package mutating func recordMouseDown(
        at point: CGPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        mouseDownPoint = point
        mouseDownClickCount = clickCount
        mouseDownModifierFlags = modifierFlags
    }

    package mutating func seedMouseDownIfNeeded(
        at point: CGPoint,
        clickCount: Int = 1,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        guard mouseDownPoint == nil else { return }
        recordMouseDown(at: point, clickCount: max(1, clickCount), modifierFlags: modifierFlags)
    }

    package mutating func reset() {
        mouseDownPoint = nil
        mouseDownClickCount = 0
        mouseDownModifierFlags = []
    }

    package mutating func evaluateMouseUp(
        at point: CGPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags = []
    ) -> Sample {
        let start = mouseDownPoint ?? point
        let effectiveClicks = max(mouseDownClickCount, clickCount)
        let effectiveModifiers = mouseDownModifierFlags.union(modifierFlags)
        reset()
        return Sample(
            mouseDownPoint: start,
            mouseUpPoint: point,
            clickCount: effectiveClicks,
            modifierFlags: effectiveModifiers
        )
    }
}

package enum SelectionPopupLayout {
    package enum VerticalPlacement: Equatable, Sendable {
        case above
        case below
    }

    package static func primaryScreenHeight(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 900
    }

    package static func quartzPoint(fromAppKit point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    package static func appKitRect(fromQuartz quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: quartzRect.origin.x,
            y: primaryScreenHeight - quartzRect.maxY,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }

    package static func panelOrigin(
        panelSize: CGSize,
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        visibleFrame: CGRect,
        verticalPlacement: VerticalPlacement = .above
    ) -> CGPoint {
        let anchorMidX = selectionRect?.midX ?? releasePoint.x
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - 8)
        let x = min(max(anchorMidX - panelSize.width / 2, minX), maxX)

        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - 8)
        let rawY: CGFloat
        switch verticalPlacement {
        case .above:
            let preferredY = selectionRect.map { $0.maxY + 8 } ?? (releasePoint.y + 12)
            if preferredY + panelSize.height > visibleFrame.maxY - 8 {
                rawY = (selectionRect?.minY ?? releasePoint.y) - panelSize.height - 10
            } else {
                rawY = preferredY
            }
        case .below:
            let preferredY = selectionRect.map { $0.minY - panelSize.height - 8 } ?? (releasePoint.y - panelSize.height - 12)
            if preferredY < visibleFrame.minY + 8 {
                rawY = (selectionRect?.maxY ?? releasePoint.y) + 10
            } else {
                rawY = preferredY
            }
        }
        let y = min(max(rawY, minY), maxY)
        return CGPoint(x: round(x), y: round(y))
    }

    package static func preferredVisibleFrame(
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        screens: [(frame: CGRect, visibleFrame: CGRect)],
        mainVisibleFrame: CGRect?
    ) -> CGRect {
        let matched = (selectionRect.flatMap { rect in screens.first(where: { $0.frame.intersects(rect) })?.visibleFrame })
            ?? (releasePoint != .zero ? screens.first(where: { $0.frame.contains(releasePoint) })?.visibleFrame : nil)
            ?? mainVisibleFrame
            ?? screens.first?.visibleFrame
        return matched ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

package enum SelectionPopupPhase: Equatable, Sendable {
    case hidden
    case ready(shortcutHint: String?)
    case saving
    case saved(offline: Bool)

    package var isInteractive: Bool {
        if case .ready = self { return true }
        return false
    }

    package func labelText(in language: AppLanguage) -> String {
        AppStrings.selectionPopupLabel(self, in: language)
    }

    package var labelText: String {
        labelText(in: .zhHans)
    }

    package struct CaptureResolution: Equatable, Sendable {
        package let nextPhase: SelectionPopupPhase
        package let shouldPresentErrorHUD: Bool
    }

    package static func resolveCaptureOutcome(_ outcome: SelectionCaptureOutcome) -> CaptureResolution {
        switch outcome {
        case .saved:
            CaptureResolution(nextPhase: .saved(offline: false), shouldPresentErrorHUD: false)
        case .queuedOffline:
            CaptureResolution(nextPhase: .saved(offline: true), shouldPresentErrorHUD: false)
        case .ignoredBusy:
            CaptureResolution(nextPhase: .saving, shouldPresentErrorHUD: false)
        case .failed(.emptySelection):
            CaptureResolution(nextPhase: .hidden, shouldPresentErrorHUD: false)
        case .failed:
            CaptureResolution(nextPhase: .hidden, shouldPresentErrorHUD: true)
        }
    }
}

@MainActor
enum SelectionPopupAXProbe {
    struct Result: Equatable {
        let selectionRect: CGRect?
    }

    enum Outcome: Equatable {
        case matched(Result)
        case warmingUp
        case none
    }

    static func warmUpAccessibilityIfNeeded(pid: pid_t, host: SelectionPopupHost) {
        guard host == .chatGPTApp, AXSupport.isTrusted(prompt: false) else {
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXSupport.value(appElement, "AXEnhancedUserInterface")
        _ = AXSupport.focusedWindow(appElement)
    }

    static func probe(
        pid: pid_t,
        host: SelectionPopupHost,
        sample: SelectionGestureEvaluator.Sample,
        primaryScreenHeight: CGFloat
    ) -> Outcome {
        guard AXSupport.isTrusted(prompt: false) else {
            return .none
        }
        let appElement = AXUIElementCreateApplication(pid)
        let isPointerSample = sample.mouseUpPoint != .zero || sample.mouseDownPoint != .zero
        let quartzUp = SelectionPopupLayout.quartzPoint(fromAppKit: sample.mouseUpPoint, primaryScreenHeight: primaryScreenHeight)
        let quartzDown = SelectionPopupLayout.quartzPoint(fromAppKit: sample.mouseDownPoint, primaryScreenHeight: primaryScreenHeight)

        let hitUp: AXUIElement?
        if isPointerSample {
            let hitUpOutcome = hitTestElement(at: quartzUp, expectedPID: pid, appElement: appElement)
            if case .foreignApplication = hitUpOutcome {
                return .none
            }
            hitUp = if case .element(let el) = hitUpOutcome { el } else { nil }
        } else {
            hitUp = nil
        }

        switch host {
        case .antigravity:
            if let result = probeAntigravity(
                appElement: appElement,
                hitUp: hitUp,
                primaryScreenHeight: primaryScreenHeight
            ) {
                return .matched(result)
            }
            return .none
        case .chatGPTApp:
            return probeChatGPTApp(
                pid: pid,
                appElement: appElement,
                hitUp: hitUp,
                quartzDown: quartzDown,
                isPointerSample: isPointerSample,
                primaryScreenHeight: primaryScreenHeight
            )
        case .geminiApp:
            if let result = probeGeminiApp(
                pid: pid,
                appElement: appElement,
                hitUp: hitUp,
                quartzDown: quartzDown,
                sample: sample,
                primaryScreenHeight: primaryScreenHeight
            ) {
                return .matched(result)
            }
            return .none
        }
    }

    private enum HitTestOutcome {
        case element(AXUIElement)
        case foreignApplication
        case none
    }

    private static func hitTestElement(
        at quartzPoint: CGPoint,
        expectedPID: pid_t,
        appElement: AXUIElement
    ) -> HitTestOutcome {
        let systemWide = AXUIElementCreateSystemWide()
        var systemHit: AXUIElement?
        if AXUIElementCopyElementAtPosition(systemWide, Float(quartzPoint.x), Float(quartzPoint.y), &systemHit) == .success,
           let systemHit {
            var hitPID: pid_t = 0
            if AXUIElementGetPid(systemHit, &hitPID) == .success {
                return hitPID == expectedPID ? .element(systemHit) : .foreignApplication
            }
        }
        var appHit: AXUIElement?
        if AXUIElementCopyElementAtPosition(appElement, Float(quartzPoint.x), Float(quartzPoint.y), &appHit) == .success,
           let appHit {
            return .element(appHit)
        }
        return .none
    }

    private static func probeAntigravity(
        appElement: AXUIElement,
        hitUp: AXUIElement?,
        primaryScreenHeight: CGFloat
    ) -> Result? {
        _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let reader = LiveAXNodeReader.shared
        let focused = AXSupport.focusedElement(appElement)
        let window = AXSupport.focusedWindow(appElement)

        let hitResolution = AntigravityAX.resolveWebArea(for: hitUp, in: window, using: reader)
        let focusedResolution = AntigravityAX.resolveWebArea(for: focused, in: window, using: reader)
        guard !hitResolution.isDisallowed, !focusedResolution.isDisallowed else {
            return nil
        }

        let primaryResolution = hitResolution.isPopupEligible ? hitResolution : focusedResolution
        let directWebArea = primaryResolution.popupEligibleWebArea
        let parentConversationArea = primaryResolution.confirmedConversation?.webArea
        var resolvedWebArea = directWebArea
        var hasSelection = reader.hasNonEmptySelectedText(of: hitUp)
            || reader.hasNonEmptySelectedText(of: focused)
            || reader.hasNonEmptySelectedText(of: directWebArea)
            || reader.hasNonEmptySelectedText(of: parentConversationArea)

        if !hasSelection,
           directWebArea == nil,
           let window,
           let uniqueArea = AntigravityAX.uniqueSelectedPopupWebArea(in: window, using: reader) {
            resolvedWebArea = uniqueArea
            hasSelection = true
        }
        guard hasSelection else { return nil }

        let rect = resolvedWebArea.flatMap { markerSelectionBounds(on: $0, primaryScreenHeight: primaryScreenHeight) }
            ?? parentConversationArea.flatMap { markerSelectionBounds(on: $0, primaryScreenHeight: primaryScreenHeight) }
        return Result(selectionRect: rect)
    }

    private static func probeGeminiApp(
        pid: pid_t,
        appElement: AXUIElement,
        hitUp: AXUIElement?,
        quartzDown: CGPoint,
        sample: SelectionGestureEvaluator.Sample,
        primaryScreenHeight: CGFloat
    ) -> Result? {
        let reader = LiveAXNodeReader.shared
        let focused = AXSupport.focusedElement(appElement)
        guard !GeminiAX.hasDisallowedAncestor(of: focused, using: reader),
              !GeminiAX.hasDisallowedAncestor(of: hitUp, using: reader) else {
            return nil
        }

        let editState = editMenuCommandStates(in: appElement)
        if editState.cutEnabled {
            return nil
        }

        let directSelection = hasNonEmptySelectedTextOrRange(focused) || hasNonEmptySelectedTextOrRange(hitUp)
        let menuCopyConfirmed = editState.copyEnabled
        let gestureConfirmed: Bool = {
            guard sample.dragDistance >= 8.0 || sample.clickCount >= 2 else { return false }
            guard GeminiAX.isMessageContentElement(hitUp, using: reader) else { return false }
            if sample.dragDistance >= 8.0 {
                guard case .element(let hitDown) = hitTestElement(at: quartzDown, expectedPID: pid, appElement: appElement),
                      GeminiAX.isMessageContentElement(hitDown, using: reader) else {
                    return false
                }
            }
            return true
        }()

        guard directSelection || menuCopyConfirmed || gestureConfirmed else {
            return nil
        }

        let rect = rangeSelectionBounds(on: hitUp, primaryScreenHeight: primaryScreenHeight)
            ?? rangeSelectionBounds(on: focused, primaryScreenHeight: primaryScreenHeight)
        return Result(selectionRect: rect)
    }

    private static func probeChatGPTApp(
        pid: pid_t,
        appElement: AXUIElement,
        hitUp: AXUIElement?,
        quartzDown: CGPoint,
        isPointerSample: Bool,
        primaryScreenHeight: CGFloat
    ) -> Outcome {
        _ = AXSupport.value(appElement, "AXEnhancedUserInterface")
        let reader = LiveAXNodeReader.shared
        let window = AXSupport.focusedWindow(appElement)
        let focused = AXSupport.focusedElement(appElement)

        guard !ChatGPTAX.hasDisallowedWebArea(for: hitUp, using: reader),
              !ChatGPTAX.hasDisallowedWebArea(for: focused, using: reader) else {
            return .none
        }

        let shellWebArea = ChatGPTAX.owningShellWebArea(for: hitUp, using: reader)
            ?? ChatGPTAX.owningShellWebArea(for: focused, using: reader)
            ?? window.flatMap { ChatGPTWebAreaClassification.findShellWebArea(in: $0, using: reader) }
        guard let shellWebArea else {
            if let window, !ChatGPTWebAreaClassification.containsAnyWebArea(in: window, using: reader) {
                return .warmingUp
            }
            return .none
        }

        let focusedInspection = ChatGPTAX.inspectAncestry(of: focused, shellWebArea: shellWebArea, using: reader)
        let hitUpInspection = ChatGPTAX.inspectAncestry(of: hitUp, shellWebArea: shellWebArea, using: reader)
        guard !focusedInspection.hasDisallowedAncestor,
              !hitUpInspection.hasDisallowedAncestor else {
            return .none
        }

        var hitDownInspection: ChatGPTAX.AncestryInspection<AXUIElement> = .empty
        if !hitUpInspection.hasSelectableContainer, isPointerSample {
            if case .element(let downEl) = hitTestElement(at: quartzDown, expectedPID: pid, appElement: appElement) {
                if ChatGPTAX.hasDisallowedWebArea(for: downEl, using: reader) {
                    return .none
                }
                hitDownInspection = ChatGPTAX.inspectAncestry(of: downEl, shellWebArea: shellWebArea, using: reader)
            }
        }

        let markerRect = markerSelectionBounds(on: shellWebArea, primaryScreenHeight: primaryScreenHeight)

        var keyboardHitInspection: ChatGPTAX.AncestryInspection<AXUIElement> = .empty
        if !isPointerSample,
           !focusedInspection.hasSelectableContainer,
           let markerRect {
            let midQuartz = SelectionPopupLayout.quartzPoint(
                fromAppKit: CGPoint(x: markerRect.midX, y: markerRect.midY),
                primaryScreenHeight: primaryScreenHeight
            )
            if case .element(let midEl) = hitTestElement(at: midQuartz, expectedPID: pid, appElement: appElement) {
                if ChatGPTAX.hasDisallowedWebArea(for: midEl, using: reader) {
                    return .none
                }
                keyboardHitInspection = ChatGPTAX.inspectAncestry(of: midEl, shellWebArea: shellWebArea, using: reader)
                if keyboardHitInspection.hasDisallowedAncestor {
                    return .none
                }
            }
        }

        let selectableMatched = hitUpInspection.hasSelectableContainer
            || focusedInspection.hasSelectableContainer
            || (!hitDownInspection.hasDisallowedAncestor && hitDownInspection.hasSelectableContainer)
            || (!keyboardHitInspection.hasDisallowedAncestor && keyboardHitInspection.hasSelectableContainer)
        guard selectableMatched else {
            return .none
        }

        let codeEditor = hitUpInspection.allowedCodeEditor
            ?? focusedInspection.allowedCodeEditor
            ?? (hitDownInspection.hasDisallowedAncestor ? nil : hitDownInspection.allowedCodeEditor)
            ?? keyboardHitInspection.allowedCodeEditor

        let hasSelection = reader.hasNonEmptySelectedText(of: hitUp)
            || reader.hasNonEmptySelectedText(of: focused)
            || reader.hasNonEmptySelectedText(of: shellWebArea)
            || hasNonEmptySelectedTextOrRange(codeEditor)
        guard hasSelection else {
            return .none
        }

        let rect = markerRect
            ?? rangeSelectionBounds(on: hitUp, primaryScreenHeight: primaryScreenHeight)
            ?? rangeSelectionBounds(on: focused, primaryScreenHeight: primaryScreenHeight)
            ?? rangeSelectionBounds(on: codeEditor, primaryScreenHeight: primaryScreenHeight)
        return .matched(Result(selectionRect: rect))
    }

    private static func hasNonEmptySelectedTextOrRange(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        if LiveAXNodeReader.shared.hasNonEmptySelectedText(of: element) {
            return true
        }
        if let cfRange = AXSupport.cfRange(AXSupport.value(element, kAXSelectedTextRangeAttribute)),
           cfRange.location != kCFNotFound,
           cfRange.length > 0 {
            return true
        }
        return false
    }

    private static func editMenuCommandStates(in appElement: AXUIElement) -> (cutEnabled: Bool, copyEnabled: Bool) {
        guard let menuBar = AXSupport.element(appElement, kAXMenuBarAttribute) else {
            return (false, false)
        }
        let barItems = AXSupport.children(menuBar)
        let editItems = barItems.filter { item in
            let title = AXSupport.title(item) ?? ""
            return title == "Edit" || title == "编辑"
        }
        let candidateBarItems = editItems.isEmpty ? barItems : editItems

        var cutEnabled = false
        var copyEnabled = false
        for barItem in candidateBarItems {
            for menu in AXSupport.children(barItem) {
                for menuItem in AXSupport.children(menu) {
                    guard let cmd = AXSupport.string(menuItem, kAXMenuItemCmdCharAttribute)?.uppercased() else { continue }
                    let mods = AXSupport.int(menuItem, kAXMenuItemCmdModifiersAttribute) ?? 0
                    guard mods == 0 else { continue }
                    let enabled = AXSupport.bool(menuItem, kAXEnabledAttribute) ?? false
                    if cmd == "X" && enabled { cutEnabled = true }
                    if cmd == "C" && enabled { copyEnabled = true }
                }
            }
        }
        return (cutEnabled, copyEnabled)
    }

    private static func markerSelectionBounds(
        on webArea: AXUIElement,
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard let markerRange = AXSupport.value(webArea, "AXSelectedTextMarkerRange"),
              let boundsRef = AXSupport.parameterizedValue(webArea, "AXBoundsForTextMarkerRange", markerRange) else {
            return nil
        }
        return unpackAppKitRect(from: boundsRef, primaryScreenHeight: primaryScreenHeight)
    }

    private static func rangeSelectionBounds(
        on element: AXUIElement?,
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard let element,
              let rangeValue = AXSupport.value(element, kAXSelectedTextRangeAttribute),
              let cfRange = AXSupport.cfRange(rangeValue),
              cfRange.location != kCFNotFound,
              cfRange.length > 0,
              let boundsRef = AXSupport.parameterizedValue(element, kAXBoundsForRangeParameterizedAttribute, rangeValue) else {
            return nil
        }
        return unpackAppKitRect(from: boundsRef, primaryScreenHeight: primaryScreenHeight)
    }

    private static func unpackAppKitRect(from ref: CFTypeRef, primaryScreenHeight: CGFloat) -> CGRect? {
        guard let quartzRect = AXSupport.cgRect(ref),
              quartzRect.width > 0,
              quartzRect.height > 0,
              quartzRect.origin.x.isFinite,
              quartzRect.origin.y.isFinite else {
            return nil
        }
        return SelectionPopupLayout.appKitRect(fromQuartz: quartzRect, primaryScreenHeight: primaryScreenHeight)
    }
}

@MainActor
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let interactiveBounds = bounds.insetBy(
            dx: SelectionPopupStyleMetrics.shadowOutset,
            dy: SelectionPopupStyleMetrics.shadowOutset
        )
        guard interactiveBounds.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
public final class SelectionPopupPanel: NSPanel {
    private let hostingView: FirstMouseHostingView<SelectionPopupView>
    private let onOutsideShadowClick: (@MainActor () -> Void)?

    package var interactiveFrame: CGRect {
        frame.insetBy(
            dx: SelectionPopupStyleMetrics.shadowOutset,
            dy: SelectionPopupStyleMetrics.shadowOutset
        )
    }

    package func updateMousePassthrough(mouseLocation: CGPoint = NSEvent.mouseLocation, isInteractivePhase: Bool) {
        ignoresMouseEvents = !isInteractivePhase || !interactiveFrame.contains(mouseLocation)
    }

    init(
        onStash: @escaping @MainActor () -> Void,
        onOutsideShadowClick: (@MainActor () -> Void)? = nil
    ) {
        let initialView = SelectionPopupView(phase: .hidden, language: .zhHans, onStash: onStash)
        let hosting = FirstMouseHostingView(rootView: initialView)
        hosting.sizingOptions = [.intrinsicContentSize]
        self.hostingView = hosting
        self.onOutsideShadowClick = onOutsideShadowClick

        let outset = SelectionPopupStyleMetrics.shadowOutset
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SelectionPopupStyleMetrics.minPillWidth + outset * 2,
                height: SelectionPopupStyleMetrics.pillHeight + outset * 2
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        acceptsMouseMovedEvents = false
        ignoresMouseEvents = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        contentView = hosting
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let interactiveRect = NSRect(origin: .zero, size: frame.size).insetBy(
                dx: SelectionPopupStyleMetrics.shadowOutset,
                dy: SelectionPopupStyleMetrics.shadowOutset
            )
            if !interactiveRect.contains(event.locationInWindow) {
                onOutsideShadowClick?()
                return
            }
        default:
            break
        }
        super.sendEvent(event)
    }

    func render(
        phase: SelectionPopupPhase,
        language: AppLanguage = .zhHans,
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        verticalPlacement: SelectionPopupLayout.VerticalPlacement = .above,
        onStash: @escaping @MainActor () -> Void
    ) {
        guard phase != .hidden else {
            acceptsMouseMovedEvents = false
            ignoresMouseEvents = true
            orderOut(nil)
            return
        }
        hostingView.rootView = SelectionPopupView(phase: phase, language: language, onStash: onStash)
        hostingView.layoutSubtreeIfNeeded()
        let outset = SelectionPopupStyleMetrics.shadowOutset
        let fitting = hostingView.fittingSize
        let pillWidth = max(SelectionPopupStyleMetrics.minPillWidth, ceil(fitting.width - outset * 2))
        let pillSize = CGSize(width: pillWidth, height: SelectionPopupStyleMetrics.pillHeight)
        let visible = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: selectionRect,
            releasePoint: releasePoint,
            screens: NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) },
            mainVisibleFrame: NSScreen.main?.visibleFrame
        )
        let pillOrigin = SelectionPopupLayout.panelOrigin(
            panelSize: pillSize,
            selectionRect: selectionRect,
            releasePoint: releasePoint,
            visibleFrame: visible,
            verticalPlacement: verticalPlacement
        )
        let panelFrame = NSRect(
            x: pillOrigin.x - outset,
            y: pillOrigin.y - outset,
            width: pillSize.width + outset * 2,
            height: pillSize.height + outset * 2
        )
        setFrame(panelFrame, display: true)
        let isInteractive = phase.isInteractive
        acceptsMouseMovedEvents = isInteractive
        updateMousePassthrough(isInteractivePhase: isInteractive)
        orderFrontRegardless()
    }
}

@MainActor
struct SelectionPopupView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    let phase: SelectionPopupPhase
    let language: AppLanguage
    let onStash: @MainActor () -> Void

    private var isInteractive: Bool {
        if case .ready = phase { return true }
        return false
    }

    private var surfaceFillColor: Color {
        let hoveredReady = isInteractive && isHovered
        if colorScheme == .dark {
            return hoveredReady
                ? Color(red: 0.185, green: 0.185, blue: 0.205)
                : Color(red: 0.145, green: 0.145, blue: 0.16)
        }
        return hoveredReady ? Color(white: 0.965) : Color.white
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.075)
    }

    private var primaryTextColor: Color {
        colorScheme == .dark ? Color(white: 0.95) : Color(red: 0.145, green: 0.145, blue: 0.16)
    }

    private var shortcutTextColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.46) : Color.black.opacity(0.42)
    }

    var body: some View {
        let label = phase.labelText(in: language)
        Button(action: onStash) {
            HStack(spacing: SelectionPopupStyleMetrics.itemSpacing) {
                leadingAccessory
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(primaryTextColor)
                if case .ready(let hint) = phase, let hint, !hint.isEmpty {
                    Text(hint)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(shortcutTextColor)
                }
            }
            .padding(.horizontal, SelectionPopupStyleMetrics.horizontalPadding)
            .frame(minWidth: SelectionPopupStyleMetrics.minPillWidth, minHeight: SelectionPopupStyleMetrics.pillHeight)
            .fixedSize(horizontal: true, vertical: false)
            .background(
                Capsule(style: .continuous)
                    .fill(surfaceFillColor)
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.34 : 0.08),
                        radius: 5,
                        x: 0,
                        y: 2
                    )
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.18 : 0.04),
                        radius: 1,
                        x: 0,
                        y: 0.5
                    )
            )
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .disabled(!isInteractive)
        .environment(\.controlActiveState, .key)
        .accessibilityIdentifier(AXID.SelectionPopup.stash)
        .accessibilityLabel(label)
        .padding(SelectionPopupStyleMetrics.shadowOutset)
    }

    @ViewBuilder
    private var leadingAccessory: some View {
        switch phase {
        case .hidden, .ready:
            EmptyView()
        case .saving:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 11, height: 11)
        case .saved(let offline):
            Image(systemName: offline ? "clock.badge.checkmark" : "checkmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(offline ? Color.orange : Color.green)
        }
    }
}

@MainActor
package protocol SelectionEventMonitoring: AnyObject {
    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any?
    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any?
    func removeMonitor(_ monitor: Any)
}

@MainActor
private final class LiveSelectionEventMonitor: SelectionEventMonitoring {
    static let shared = LiveSelectionEventMonitor()

    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                handler(event)
            }
        }
    }

    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                handler(event)
            }
            return event
        }
    }

    func removeMonitor(_ monitor: Any) {
        NSEvent.removeMonitor(monitor)
    }
}

@MainActor
public final class SelectionPopupController {
    private static let hostGestureEventMask: NSEvent.EventTypeMask = [
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .leftMouseDragged,
        .leftMouseUp,
        .scrollWheel,
        .keyDown,
        .keyUp
    ]

    private let appearance: AppAppearancePreferences
    private let shortcuts: AppShortcuts
    private let onTriggerCapture: @MainActor () async -> SelectionCaptureOutcome
    private let onPresentErrorHUD: @MainActor () -> Void
    private let eventMonitor: any SelectionEventMonitoring
    private let frontmostApplicationProvider: @MainActor () -> (pid: pid_t, bundleIdentifier: String?)?
    private let mouseLocationProvider: @MainActor () -> CGPoint
    private let pressedMouseButtonsProvider: @MainActor () -> Int
    private let modifierFlagsProvider: @MainActor () -> NSEvent.ModifierFlags
    private let onProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, SelectionPopupHost) -> Bool)?

    private lazy var panel = SelectionPopupPanel(
        onStash: { [weak self] in
            self?.handleCapsuleClick()
        },
        onOutsideShadowClick: { [weak self] in
            guard let self, self.phase != .saving else { return }
            self.hideImmediately()
        }
    )
    private var gestureEvaluator = SelectionGestureEvaluator()
    private var hostGestureMonitor: Any?
    private var visibleGlobalMouseMoveMonitor: Any?
    private var visibleLocalMouseMoveMonitor: Any?
    private var visibleLocalKeyDownMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var activeWhitelistedHost: SelectionPopupHost?
    private var probeTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var anchorSelectionRect: CGRect?
    private var anchorReleasePoint: CGPoint = .zero
    private var anchorVerticalPlacement: SelectionPopupLayout.VerticalPlacement = .above
    private var anchorPID: pid_t?
    private var isRunning = false
    private var observationGeneration: UInt64 = 0
    package private(set) var phase: SelectionPopupPhase = .hidden
    package var hasHostGestureMonitor: Bool { hostGestureMonitor != nil }
    package var hasVisibleMouseMoveMonitors: Bool {
        visibleGlobalMouseMoveMonitor != nil || visibleLocalMouseMoveMonitor != nil
    }
    package var hasVisibleKeyMonitor: Bool { visibleLocalKeyDownMonitor != nil }
    package var currentMouseDownPointForTesting: CGPoint? { gestureEvaluator.mouseDownPoint }
    public var language: AppLanguage {
        didSet {
            guard oldValue != language, phase != .hidden else { return }
            panel.render(
                phase: phase,
                language: language,
                selectionRect: anchorSelectionRect,
                releasePoint: anchorReleasePoint,
                verticalPlacement: anchorVerticalPlacement
            ) { [weak self] in
                self?.handleCapsuleClick()
            }
            syncVisiblePanelMonitors()
        }
    }

    public var isVisible: Bool {
        phase != .hidden && panel.isVisible
    }

    public convenience init(
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onTriggerCapture: @escaping @MainActor () async -> SelectionCaptureOutcome,
        onPresentErrorHUD: @escaping @MainActor () -> Void
    ) {
        self.init(
            appearance: appearance,
            shortcuts: shortcuts,
            language: language,
            onTriggerCapture: onTriggerCapture,
            onPresentErrorHUD: onPresentErrorHUD,
            eventMonitor: LiveSelectionEventMonitor.shared,
            frontmostApplicationProvider: {
                guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
                    return nil
                }
                return (app.processIdentifier, app.bundleIdentifier)
            },
            mouseLocationProvider: { NSEvent.mouseLocation },
            pressedMouseButtonsProvider: { NSEvent.pressedMouseButtons },
            modifierFlagsProvider: { NSEvent.modifierFlags },
            onProbeTriggeredForTesting: nil
        )
    }

    package init(
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onTriggerCapture: @escaping @MainActor () async -> SelectionCaptureOutcome,
        onPresentErrorHUD: @escaping @MainActor () -> Void,
        eventMonitor: any SelectionEventMonitoring = LiveSelectionEventMonitor.shared,
        frontmostApplicationProvider: @escaping @MainActor () -> (pid: pid_t, bundleIdentifier: String?)? = {
            guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
                return nil
            }
            return (app.processIdentifier, app.bundleIdentifier)
        },
        mouseLocationProvider: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation },
        pressedMouseButtonsProvider: @escaping @MainActor () -> Int = { NSEvent.pressedMouseButtons },
        modifierFlagsProvider: @escaping @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
        onProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, SelectionPopupHost) -> Bool)? = nil
    ) {
        self.appearance = appearance
        self.shortcuts = shortcuts
        self.language = language
        self.onTriggerCapture = onTriggerCapture
        self.onPresentErrorHUD = onPresentErrorHUD
        self.eventMonitor = eventMonitor
        self.frontmostApplicationProvider = frontmostApplicationProvider
        self.mouseLocationProvider = mouseLocationProvider
        self.pressedMouseButtonsProvider = pressedMouseButtonsProvider
        self.modifierFlagsProvider = modifierFlagsProvider
        self.onProbeTriggeredForTesting = onProbeTriggeredForTesting
    }

    isolated deinit {
        probeTask?.cancel()
        holdTask?.cancel()
        removeHostGestureMonitor()
        removeVisiblePanelMonitors()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    public func start() {
        stop()
        isRunning = true
        observationGeneration &+= 1
        observeAppearancePreference()

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPID = app?.processIdentifier
            let bundleIdentifier = app?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.handleApplicationActivation(activatedPID: activatedPID, bundleIdentifier: bundleIdentifier)
            }
        }

        syncFrontmostHostAndMonitors(warmUpAccessibility: true)
    }

    public func stop() {
        isRunning = false
        observationGeneration &+= 1
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        removeHostGestureMonitor()
        removeVisiblePanelMonitors()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        activeWhitelistedHost = nil
        gestureEvaluator.reset()
        phase = .hidden
        anchorSelectionRect = nil
        anchorReleasePoint = .zero
        anchorVerticalPlacement = .above
        anchorPID = nil
        panel.acceptsMouseMovedEvents = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    public func hideImmediately() {
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        phase = .hidden
        anchorSelectionRect = nil
        anchorReleasePoint = .zero
        anchorVerticalPlacement = .above
        anchorPID = nil
        panel.acceptsMouseMovedEvents = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        removeVisiblePanelMonitors()
    }

    public func beginSavingInPlace() {
        guard isVisible else { return }
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        setPhase(.saving)
    }

    public func applyInPlaceCaptureOutcome(_ outcome: SelectionCaptureOutcome) {
        if outcome == .ignoredBusy {
            return
        }
        let canShowSaved = isRunning && phase == .saving && appearance.showsSelectionPopup
        let resolution = SelectionPopupPhase.resolveCaptureOutcome(outcome)
        switch resolution.nextPhase {
        case .saved(let offline):
            guard canShowSaved else {
                hideImmediately()
                return
            }
            setPhase(.saved(offline: offline))
            scheduleHideAfterSavedHold()
        case .saving:
            return
        case .hidden, .ready:
            hideImmediately()
            if resolution.shouldPresentErrorHUD {
                onPresentErrorHUD()
            }
        }
    }

    package func handleApplicationActivation(activatedPID: pid_t?, bundleIdentifier: String? = nil) {
        let host = SelectionPopupHost(bundleIdentifier: bundleIdentifier)
        activeWhitelistedHost = host
        syncHostGestureMonitors()
        if appearance.showsSelectionPopup,
           let activatedPID,
           let host {
            SelectionPopupAXProbe.warmUpAccessibilityIfNeeded(pid: activatedPID, host: host)
        }
        guard phase != .saving else { return }
        if case .saved = phase, let anchorPID, activatedPID == anchorPID {
            return
        }
        gestureEvaluator.reset()
        hideImmediately()
        if host != nil,
           isRunning,
           appearance.showsSelectionPopup,
           (pressedMouseButtonsProvider() & 1) != 0 {
            gestureEvaluator.recordMouseDown(
                at: mouseLocationProvider(),
                clickCount: 1,
                modifierFlags: modifierFlagsProvider()
            )
        }
    }

    package func showForTesting(
        anchorPID: pid_t,
        selectionRect: CGRect? = CGRect(x: 200, y: 200, width: 120, height: 22),
        releasePoint: CGPoint = CGPoint(x: 260, y: 210),
        verticalPlacement: SelectionPopupLayout.VerticalPlacement = .above,
        shortcutHint: String? = nil
    ) {
        self.anchorPID = anchorPID
        self.anchorSelectionRect = selectionRect
        self.anchorReleasePoint = releasePoint
        self.anchorVerticalPlacement = verticalPlacement
        setPhase(.ready(shortcutHint: shortcutHint))
    }

    private func syncFrontmostHostAndMonitors(warmUpAccessibility: Bool) {
        let frontmost = frontmostApplicationProvider()
        let host = frontmost.flatMap { SelectionPopupHost(bundleIdentifier: $0.bundleIdentifier) }
        activeWhitelistedHost = host
        syncHostGestureMonitors()
        syncVisiblePanelMonitors()
        if warmUpAccessibility,
           appearance.showsSelectionPopup,
           let frontmost,
           let host {
            SelectionPopupAXProbe.warmUpAccessibilityIfNeeded(pid: frontmost.pid, host: host)
        }
    }

    private func syncHostGestureMonitors() {
        let shouldMonitorHost = isRunning && appearance.showsSelectionPopup && activeWhitelistedHost != nil
        if shouldMonitorHost {
            guard hostGestureMonitor == nil else { return }
            hostGestureMonitor = eventMonitor.addGlobalMonitor(matching: Self.hostGestureEventMask) { [weak self] event in
                self?.handleGlobalHostEvent(event)
            }
        } else {
            removeHostGestureMonitor()
        }
    }

    private func removeHostGestureMonitor() {
        if let monitor = hostGestureMonitor {
            eventMonitor.removeMonitor(monitor)
            hostGestureMonitor = nil
        }
    }

    private func syncVisiblePanelMonitors() {
        let shouldMonitorMouseMove = isRunning && panel.isVisible && phase.isInteractive
        if shouldMonitorMouseMove {
            if visibleGlobalMouseMoveMonitor == nil {
                visibleGlobalMouseMoveMonitor = eventMonitor.addGlobalMonitor(matching: .mouseMoved) { [weak self] _ in
                    guard let self, self.panel.isVisible else { return }
                    self.syncPanelMousePassthrough()
                }
            }
            if visibleLocalMouseMoveMonitor == nil {
                visibleLocalMouseMoveMonitor = eventMonitor.addLocalMonitor(matching: .mouseMoved) { [weak self] _ in
                    if let self, self.panel.isVisible {
                        self.syncPanelMousePassthrough()
                    }
                }
            }
        } else {
            removeVisibleMouseMoveMonitors()
        }

        let shouldMonitorLocalKey = isRunning && panel.isVisible && phase != .saving
        if shouldMonitorLocalKey {
            if visibleLocalKeyDownMonitor == nil {
                visibleLocalKeyDownMonitor = eventMonitor.addLocalMonitor(matching: .keyDown) { [weak self] event in
                    if let self, self.isVisible {
                        self.handleGlobalKeyDown(event)
                    }
                }
            }
        } else {
            removeVisibleKeyMonitor()
        }
    }

    private func removeVisibleMouseMoveMonitors() {
        if let monitor = visibleGlobalMouseMoveMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleGlobalMouseMoveMonitor = nil
        }
        if let monitor = visibleLocalMouseMoveMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleLocalMouseMoveMonitor = nil
        }
    }

    private func removeVisibleKeyMonitor() {
        if let monitor = visibleLocalKeyDownMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleLocalKeyDownMonitor = nil
        }
    }

    private func removeVisiblePanelMonitors() {
        removeVisibleMouseMoveMonitors()
        removeVisibleKeyMonitor()
    }

    private func handleGlobalHostEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            handleGlobalMouseDown(event)
        case .leftMouseDragged:
            handleGlobalLeftMouseDragged(event)
        case .leftMouseUp:
            handleGlobalLeftMouseUp(event)
        case .scrollWheel:
            guard phase != .saving else { return }
            if phase == .hidden && !panel.isVisible && probeTask == nil && holdTask == nil {
                return
            }
            hideImmediately()
        case .keyDown:
            handleGlobalKeyDown(event)
        case .keyUp:
            handleGlobalKeyUp(event)
        default:
            break
        }
    }

    private func handleCapsuleClick() {
        guard case .ready = phase else { return }
        beginSavingInPlace()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.onTriggerCapture()
            self.applyInPlaceCaptureOutcome(outcome)
        }
    }

    private func handleGlobalMouseDown(_ event: NSEvent) {
        let location = mouseLocationProvider()
        if panel.isVisible && panel.interactiveFrame.contains(location) {
            return
        }
        if phase != .saving {
            hideImmediately()
        } else {
            cancelPendingProbe()
        }
        guard event.type == .leftMouseDown else {
            gestureEvaluator.reset()
            return
        }
        guard appearance.showsSelectionPopup else {
            gestureEvaluator.reset()
            return
        }
        gestureEvaluator.recordMouseDown(
            at: location,
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
    }

    private func handleGlobalLeftMouseDragged(_ event: NSEvent) {
        cancelPendingProbe()
        guard appearance.showsSelectionPopup else { return }
        gestureEvaluator.seedMouseDownIfNeeded(
            at: mouseLocationProvider(),
            clickCount: max(1, event.clickCount),
            modifierFlags: event.modifierFlags
        )
    }

    private func handleGlobalLeftMouseUp(_ event: NSEvent) {
        let location = mouseLocationProvider()
        let sample = gestureEvaluator.evaluateMouseUp(
            at: location,
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
        guard appearance.showsSelectionPopup else {
            hideImmediately()
            return
        }
        if NSApplication.shared.windows.contains(where: { window in
            window.isVisible && (window === panel ? panel.interactiveFrame.contains(location) : window.frame.contains(location))
        }) {
            return
        }
        guard sample.qualifies else {
            if phase != .saving {
                hideImmediately()
            }
            return
        }
        guard let frontmost = frontmostApplicationProvider(),
              let host = SelectionPopupHost(bundleIdentifier: frontmost.bundleIdentifier) else {
            if phase != .saving {
                hideImmediately()
            }
            return
        }

        if onProbeTriggeredForTesting?(sample, frontmost.pid, host) == true {
            return
        }
        scheduleProbe(sample: sample, targetPID: frontmost.pid, host: host)
    }

    private func scheduleProbe(
        sample: SelectionGestureEvaluator.Sample,
        targetPID: pid_t,
        host: SelectionPopupHost
    ) {
        cancelPendingProbe()
        probeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(45))
            } catch {
                return
            }
            var outcome: SelectionPopupAXProbe.Outcome = .none
            for attempt in 0..<3 {
                guard let self, !Task.isCancelled, self.appearance.showsSelectionPopup else { return }
                guard let active = self.frontmostApplicationProvider(),
                      active.pid == targetPID,
                      SelectionPopupHost(bundleIdentifier: active.bundleIdentifier) == host else {
                    return
                }
                let primaryHeight = SelectionPopupLayout.primaryScreenHeight()
                outcome = SelectionPopupAXProbe.probe(
                    pid: targetPID,
                    host: host,
                    sample: sample,
                    primaryScreenHeight: primaryHeight
                )
                guard case .warmingUp = outcome, attempt < 2 else {
                    break
                }
                do {
                    try await Task.sleep(for: .milliseconds(120))
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.appearance.showsSelectionPopup else { return }
            guard case .matched(let result) = outcome else {
                if self.phase != .saving {
                    self.hideImmediately()
                }
                return
            }
            if sample.mouseUpPoint == .zero, result.selectionRect == nil {
                if self.phase != .saving {
                    self.hideImmediately()
                }
                return
            }
            self.anchorPID = targetPID
            self.anchorSelectionRect = result.selectionRect
            self.anchorVerticalPlacement = host.preferredVerticalPlacement
            if sample.mouseUpPoint == .zero, let rect = result.selectionRect {
                self.anchorReleasePoint = CGPoint(x: rect.midX, y: rect.midY)
            } else {
                self.anchorReleasePoint = sample.mouseUpPoint
            }
            let hint: String? = if self.shortcuts.state(for: .captureSelection) == .active {
                self.shortcuts.shortcut(for: .captureSelection)?.description
            } else {
                nil
            }
            self.setPhase(.ready(shortcutHint: hint))
        }
    }

    private func handleGlobalKeyDown(_ event: NSEvent) {
        guard phase != .saving else { return }
        if shortcuts.state(for: .captureSelection) == .active,
           let captureShortcut = shortcuts.shortcut(for: .captureSelection),
           KeyboardShortcuts.Shortcut(event: event) == captureShortcut {
            return
        }
        if SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) {
            cancelPendingProbe()
            return
        }
        hideImmediately()
    }

    private func syncPanelMousePassthrough() {
        if phase.isInteractive, panel.isVisible {
            panel.updateMousePassthrough(mouseLocation: mouseLocationProvider(), isInteractivePhase: true)
        } else {
            panel.ignoresMouseEvents = true
        }
    }

    private func handleGlobalKeyUp(_ event: NSEvent) {
        guard appearance.showsSelectionPopup else { return }
        guard SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) else {
            return
        }
        guard let frontmost = frontmostApplicationProvider(),
              let host = SelectionPopupHost(bundleIdentifier: frontmost.bundleIdentifier) else {
            return
        }
        let sample = SelectionGestureEvaluator.Sample(
            mouseDownPoint: .zero,
            mouseUpPoint: .zero,
            clickCount: 1,
            modifierFlags: event.modifierFlags
        )
        if onProbeTriggeredForTesting?(sample, frontmost.pid, host) == true {
            return
        }
        scheduleProbe(sample: sample, targetPID: frontmost.pid, host: host)
    }

    private func setPhase(_ nextPhase: SelectionPopupPhase) {
        holdTask?.cancel()
        holdTask = nil
        phase = nextPhase
        panel.render(
            phase: nextPhase,
            language: language,
            selectionRect: anchorSelectionRect,
            releasePoint: anchorReleasePoint,
            verticalPlacement: anchorVerticalPlacement
        ) { [weak self] in
            self?.handleCapsuleClick()
        }
        syncVisiblePanelMonitors()
    }

    private func scheduleHideAfterSavedHold() {
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(900))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.hideImmediately()
        }
    }

    private func cancelPendingProbe() {
        probeTask?.cancel()
        probeTask = nil
    }

    private func observeAppearancePreference(generation: UInt64? = nil) {
        guard isRunning else { return }
        let trackedGeneration = generation ?? observationGeneration
        guard trackedGeneration == observationGeneration else { return }
        withObservationTracking {
            _ = appearance.showsSelectionPopup
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, trackedGeneration == self.observationGeneration else { return }
                if self.appearance.showsSelectionPopup {
                    self.syncFrontmostHostAndMonitors(warmUpAccessibility: true)
                } else {
                    self.removeHostGestureMonitor()
                    self.gestureEvaluator.reset()
                    self.hideImmediately()
                }
                self.observeAppearancePreference(generation: trackedGeneration)
            }
        }
    }
}
