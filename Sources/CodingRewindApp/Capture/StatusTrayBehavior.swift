// SPDX-License-Identifier: MIT

import AppKit
import Foundation

enum StatusTrayMetrics: Sendable {
    static let panelWidth: CGFloat = 472
    static let horizontalPadding: CGFloat = 16
    static let verticalPadding: CGFloat = 16
    static let sectionSpacing: CGFloat = 12
    static let itemSpacing: CGFloat = 8
    static let cardSpacing: CGFloat = 10
    static let cardHeight: CGFloat = 76
    static let cornerRadius: CGFloat = 12
    static let arrowSize = NSSize(width: 18, height: 8)
    static let sideOffset: CGFloat = 2
    static let collisionPadding: CGFloat = 12
    static let arrowPadding: CGFloat = 14
    static let outsideClickMovementThreshold: CGFloat = 4
    static let placementOptions = StatusTrayPlacementOptions()
}

struct StatusTrayDisplayGeometry: Equatable, Sendable {
    let frame: NSRect
    let visibleFrame: NSRect
    let auxiliaryTopRightArea: NSRect?
    let fallbackMenuBarHeight: CGFloat

    init(
        frame: NSRect,
        visibleFrame: NSRect,
        auxiliaryTopRightArea: NSRect? = nil,
        fallbackMenuBarHeight: CGFloat = 24
    ) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.auxiliaryTopRightArea = auxiliaryTopRightArea.flatMap { $0.isEmpty ? nil : $0 }
        self.fallbackMenuBarHeight = max(fallbackMenuBarHeight, 0)
    }

    @MainActor
    static func defaultMenuBarHeight(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        if let primary = screens.first {
            let primaryHeight = primary.frame.maxY - primary.visibleFrame.maxY
            if primaryHeight > 0 {
                return primaryHeight
            }
        }
        return max(NSStatusBar.system.thickness, 24)
    }

    @MainActor
    init(
        screen: NSScreen,
        fallbackMenuBarHeight: CGFloat = StatusTrayDisplayGeometry.defaultMenuBarHeight()
    ) {
        self.init(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            auxiliaryTopRightArea: screen.auxiliaryTopRightArea,
            fallbackMenuBarHeight: fallbackMenuBarHeight
        )
    }

    var menuBarBottomY: CGFloat {
        visibleFrame.maxY < frame.maxY
            ? visibleFrame.maxY
            : frame.maxY - fallbackMenuBarHeight
    }
}

struct StatusTrayAnchorContext: Equatable, Sendable {
    let anchorRect: NSRect
    let display: StatusTrayDisplayGeometry
}

enum StatusTrayAnchorResolver: Sendable {
    private static let syntheticAnchorWidth: CGFloat = 28

    static func resolve(
        buttonScreenRect: NSRect?,
        buttonDisplayIndex: Int?,
        displays: [StatusTrayDisplayGeometry],
        mouseLocation: NSPoint,
        triggeredByPointer: Bool
    ) -> StatusTrayAnchorContext? {
        guard !displays.isEmpty else { return nil }

        let validButtonRect = buttonScreenRect.flatMap { rect in
            rect.width > 0 && rect.height > 0 ? rect : nil
        }
        let resolvedButtonDisplayIndex = resolveButtonDisplayIndex(
            buttonDisplayIndex: buttonDisplayIndex,
            buttonRect: validButtonRect,
            displays: displays
        )

        if triggeredByPointer {
            let targetIndex = displayIndex(containing: mouseLocation, in: displays) ?? resolvedButtonDisplayIndex
            let display = displays[targetIndex]
            if let rect = validButtonRect,
               pointLiesInDisplay(NSPoint(x: rect.midX, y: rect.midY), display: display) {
                return StatusTrayAnchorContext(anchorRect: rect, display: display)
            }
            let menuBarBottomY = display.menuBarBottomY
            let menuBarHeight = max(display.frame.maxY - menuBarBottomY, 24)
            let syntheticAnchor = NSRect(
                x: mouseLocation.x - syntheticAnchorWidth / 2,
                y: menuBarBottomY,
                width: syntheticAnchorWidth,
                height: menuBarHeight
            )
            return StatusTrayAnchorContext(anchorRect: syntheticAnchor, display: display)
        }

        let display = displays[resolvedButtonDisplayIndex]
        if let rect = validButtonRect,
           pointLiesInDisplay(NSPoint(x: rect.midX, y: rect.midY), display: display) {
            return StatusTrayAnchorContext(anchorRect: rect, display: display)
        }
        let menuBarBottomY = display.menuBarBottomY
        let menuBarHeight = max(display.frame.maxY - menuBarBottomY, 24)
        let fallbackX = max(
            display.visibleFrame.minX + StatusTrayMetrics.collisionPadding,
            display.visibleFrame.maxX - StatusTrayMetrics.collisionPadding - syntheticAnchorWidth
        )
        let fallbackAnchor = NSRect(
            x: fallbackX,
            y: menuBarBottomY,
            width: syntheticAnchorWidth,
            height: menuBarHeight
        )
        return StatusTrayAnchorContext(anchorRect: fallbackAnchor, display: display)
    }

    private static func resolveButtonDisplayIndex(
        buttonDisplayIndex: Int?,
        buttonRect: NSRect?,
        displays: [StatusTrayDisplayGeometry]
    ) -> Int {
        if let buttonDisplayIndex, displays.indices.contains(buttonDisplayIndex) {
            return buttonDisplayIndex
        }
        if let buttonRect,
           let matched = displayIndex(containing: NSPoint(x: buttonRect.midX, y: buttonRect.midY), in: displays) {
            return matched
        }
        return 0
    }

    private static func displayIndex(
        containing point: NSPoint,
        in displays: [StatusTrayDisplayGeometry]
    ) -> Int? {
        if let strict = displays.firstIndex(where: { $0.frame.contains(point) }) {
            return strict
        }
        return displays.firstIndex(where: { pointLiesInDisplay(point, display: $0) })
    }

    private static func pointLiesInDisplay(_ point: NSPoint, display: StatusTrayDisplayGeometry) -> Bool {
        point.x >= display.frame.minX
            && point.x <= display.frame.maxX
            && point.y >= display.frame.minY
            && point.y <= display.frame.maxY
    }
}

enum StatusTrayResolvedAlign: Equatable, Sendable {
    case start
    case center
    case end
}

struct StatusTrayPlacementOptions: Equatable, Sendable {
    let sideOffset: CGFloat
    let collisionPadding: CGFloat
    let cornerRadius: CGFloat
    let arrowSize: NSSize
    let arrowPadding: CGFloat

    init(
        sideOffset: CGFloat = StatusTrayMetrics.sideOffset,
        collisionPadding: CGFloat = StatusTrayMetrics.collisionPadding,
        cornerRadius: CGFloat = StatusTrayMetrics.cornerRadius,
        arrowSize: NSSize = StatusTrayMetrics.arrowSize,
        arrowPadding: CGFloat = StatusTrayMetrics.arrowPadding
    ) {
        self.sideOffset = sideOffset
        self.collisionPadding = collisionPadding
        self.cornerRadius = cornerRadius
        self.arrowSize = arrowSize
        self.arrowPadding = arrowPadding
    }
}

struct StatusTrayResolvedPlacement: Equatable, Sendable {
    let panelFrame: NSRect
    let resolvedAlign: StatusTrayResolvedAlign
    let arrowCenterX: CGFloat
    let showsArrow: Bool
    let arrowHeight: CGFloat
}

enum StatusTrayPopoverPlacement: Sendable {
    static func resolve(
        anchor: NSRect,
        bodySize: NSSize,
        display: StatusTrayDisplayGeometry,
        options: StatusTrayPlacementOptions = StatusTrayMetrics.placementOptions
    ) -> StatusTrayResolvedPlacement {
        let hasAnchorReference = anchor.width > 0
            || display.frame.intersects(anchor)
            || display.frame.contains(anchor.origin)
        let obstructedByNotch: Bool
        if let auxRight = display.auxiliaryTopRightArea, !auxRight.isEmpty {
            obstructedByNotch = anchor.maxX < auxRight.minX - 4
        } else {
            obstructedByNotch = false
        }
        let showsArrow = hasAnchorReference
            && !obstructedByNotch
            && options.arrowSize.width > 0
            && options.arrowSize.height > 0
        let arrowHeight: CGFloat = showsArrow ? options.arrowSize.height : 0

        let maxAvailableWidth = max(1, floor(display.visibleFrame.width - options.collisionPadding * 2))
        let panelWidth = min(ceil(max(bodySize.width, 1)), maxAvailableWidth)
        let maxAvailableHeight = max(1, floor(display.visibleFrame.height - options.collisionPadding * 2))
        let totalHeight = min(ceil(max(bodySize.height, 1)) + arrowHeight, maxAvailableHeight)

        let minX = display.visibleFrame.minX + options.collisionPadding
        let maxX = max(minX, display.visibleFrame.maxX - panelWidth - options.collisionPadding)
        let idealX = anchor.midX - panelWidth / 2
        let x = round(min(max(idealX, minX), maxX))

        let resolvedAlign: StatusTrayResolvedAlign
        if abs(x - idealX) < 1 {
            resolvedAlign = .center
        } else if x > idealX {
            resolvedAlign = .start
        } else {
            resolvedAlign = .end
        }

        let minArrow = options.cornerRadius + options.arrowSize.width / 2 + options.arrowPadding
        let maxArrow = max(minArrow, panelWidth - minArrow)
        let arrowCenterX = round(min(max(anchor.midX - x, minArrow), maxArrow))

        let menuBarBottomY = display.menuBarBottomY
        let anchorBottomY: CGFloat
        if anchor.height > 0, anchor.minY >= display.visibleFrame.minY, anchor.minY <= display.frame.maxY {
            anchorBottomY = min(anchor.minY, menuBarBottomY)
        } else {
            anchorBottomY = menuBarBottomY
        }
        let topY = anchorBottomY - options.sideOffset
        let minPanelY = display.visibleFrame.minY + options.collisionPadding
        let panelY = round(max(minPanelY, topY - totalHeight))

        return StatusTrayResolvedPlacement(
            panelFrame: NSRect(x: x, y: panelY, width: panelWidth, height: totalHeight),
            resolvedAlign: resolvedAlign,
            arrowCenterX: arrowCenterX,
            showsArrow: showsArrow,
            arrowHeight: arrowHeight
        )
    }
}

enum StatusTrayDismissReason: Equatable, Sendable {
    case triggerPress
    case escapeKey
    case outsidePress
    case spaceChanged
    case actionCompleted
    case programmatic
}

enum StatusTrayDismissDecision: Equatable, Sendable {
    case close(StatusTrayDismissReason)
    case keepOpen(blockedReason: StatusTrayDismissReason)
}

enum StatusTrayDismissalPolicy: Sendable {
    static func evaluate(
        reason: StatusTrayDismissReason,
        isDismissible: Bool
    ) -> StatusTrayDismissDecision {
        switch reason {
        case .triggerPress, .actionCompleted, .programmatic, .spaceChanged:
            return .close(reason)
        case .escapeKey, .outsidePress:
            return isDismissible ? .close(reason) : .keepOpen(blockedReason: reason)
        }
    }
}

struct StatusTrayOutsidePointerTracker: Equatable, Sendable {
    private(set) var pressedPoint: NSPoint?

    init(pressedPoint: NSPoint? = nil) {
        self.pressedPoint = pressedPoint
    }

    mutating func reset() {
        pressedPoint = nil
    }

    mutating func handleMouseDown(at screenPoint: NSPoint, insidePanel: Bool, insideAnchor: Bool) {
        pressedPoint = (!insidePanel && !insideAnchor) ? screenPoint : nil
    }

    mutating func handleMouseUp(
        at screenPoint: NSPoint,
        insidePanel: Bool,
        insideAnchor: Bool,
        threshold: CGFloat = StatusTrayMetrics.outsideClickMovementThreshold
    ) -> Bool {
        defer { pressedPoint = nil }
        guard let pressed = pressedPoint, !insidePanel, !insideAnchor else {
            return false
        }
        return hypot(screenPoint.x - pressed.x, screenPoint.y - pressed.y) < threshold
    }
}
