// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

// MARK: - Segmented Floating Capsule Panel & View

@MainActor
public final class SelectionPopupPanel: NSPanel {
    private let panelView: SelectionPopupView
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

    init(onOutsideShadowClick: (@MainActor () -> Void)? = nil) {
        self.panelView = SelectionPopupView()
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
        contentView = panelView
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
        placeBadgeTitle: String? = nil,
        isPlacePopoverOpen: Bool = false,
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        verticalPlacement: SelectionPopupLayout.VerticalPlacement = .above,
        onStash: @escaping @MainActor () -> Void,
        onTogglePlacePopover: @escaping @MainActor () -> Void = {}
    ) {
        guard phase != .hidden else {
            acceptsMouseMovedEvents = false
            ignoresMouseEvents = true
            orderOut(nil)
            return
        }
        panelView.update(
            phase: phase,
            language: language,
            placeBadgeTitle: placeBadgeTitle,
            isPlacePopoverOpen: isPlacePopoverOpen,
            onStash: onStash,
            onTogglePlacePopover: onTogglePlacePopover
        )
        panelView.layoutSubtreeIfNeeded()
        let outset = SelectionPopupStyleMetrics.shadowOutset
        let fitting = panelView.fittingSize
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
