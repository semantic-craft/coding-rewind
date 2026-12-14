// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import SwiftUI

@MainActor
final class StatusTextDropView: NSView {
    var acceptsText: () -> Bool = { false }
    var onHover: (Bool) -> Void = { _ in }
    var onDrop: (String) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func text(from pasteboard: NSPasteboard) -> String? {
        let types = pasteboard.types ?? []
        guard !types.contains(.fileURL),
              !types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType")),
              !types.contains(Self.cardMarker),
              let text = pasteboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static let cardMarker = NSPasteboard.PasteboardType("com.codingrewind.tray-card")

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let allowed = acceptsText() && sender.draggingSourceOperationMask.contains(.copy)
            && Self.text(from: sender.draggingPasteboard) != nil
        onHover(allowed)
        return allowed ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onHover(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onHover(false)
        guard acceptsText(), sender.draggingSourceOperationMask.contains(.copy),
              let text = Self.text(from: sender.draggingPasteboard) else { return false }
        onDrop(text)
        return true
    }
}

@MainActor
private final class StatusTrayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var dismiss: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { dismiss?() }
}

@MainActor
@Observable
final class StatusTextTray {
    enum CaptureState: Equatable {
        case idle
        case saving
        case retry(String, message: String)

        var isDismissible: Bool {
            if case .idle = self { return true }
            return false
        }
    }

    @ObservationIgnored private let coordinator: AppCoordinator
    private let appearance: AppAppearancePreferences
    @ObservationIgnored private let onCommand: (AppCommand) -> Void
    @ObservationIgnored private let onMore: () -> Void
    @ObservationIgnored private let onSaved: () -> Void
    @ObservationIgnored private let onOpenChange: (Bool) -> Void
    @ObservationIgnored private let currentAnchorRect: () -> NSRect?
    @ObservationIgnored private let panel = StatusTrayPanel(
        contentRect: NSRect(x: 0, y: 0, width: StatusTrayMetrics.panelWidth, height: 228),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: true
    )
    @ObservationIgnored private var hosting: NSView?
    @ObservationIgnored private var globalMouseMonitor: Any?
    @ObservationIgnored private var globalKeyMonitor: Any?
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var spaceObserver: NSObjectProtocol?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private var outsidePointerTracker = StatusTrayOutsidePointerTracker()
    @ObservationIgnored private var activeAnchorContext: StatusTrayAnchorContext?
    @ObservationIgnored private var measuredBodyHeight: CGFloat = 0
    @ObservationIgnored private var dismissHighlightTask: Task<Void, Never>?

    fileprivate var snapshot: MenuStatusSnapshot?
    fileprivate var highlighted = false
    var captureState = CaptureState.idle
    fileprivate var isDismissAttemptHighlighted = false
    fileprivate var resolvedPlacement = StatusTrayResolvedPlacement(
        panelFrame: NSRect(x: 0, y: 0, width: StatusTrayMetrics.panelWidth, height: 228),
        resolvedAlign: .center,
        arrowCenterX: StatusTrayMetrics.panelWidth / 2,
        showsArrow: true,
        arrowHeight: StatusTrayMetrics.arrowSize.height
    )

    init(
        coordinator: AppCoordinator,
        appearance: AppAppearancePreferences,
        onCommand: @escaping (AppCommand) -> Void,
        onMore: @escaping () -> Void,
        onSaved: @escaping () -> Void,
        onOpenChange: @escaping (Bool) -> Void = { _ in },
        currentAnchorRect: @escaping () -> NSRect? = { nil }
    ) {
        self.coordinator = coordinator
        self.appearance = appearance
        self.onCommand = onCommand
        self.onMore = onMore
        self.onSaved = onSaved
        self.onOpenChange = onOpenChange
        self.currentAnchorRect = currentAnchorRect

        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .aqua)
        panel.dismiss = { [weak self] in self?.requestDismiss(reason: .escapeKey) }
        panel.setAccessibilityTitle("Coding Rewind")
        panel.setAccessibilityIdentifier(AXID.StatusTray.panel)
        refreshPanelAccessibilityValue()

        let surface = StatusTextDropView(frame: panel.contentLayoutRect)
        let hostingView = NSHostingView(rootView: StatusTextTrayBody(tray: self).preferredColorScheme(.light))
        hostingView.sizingOptions = []
        hostingView.frame = surface.bounds
        hostingView.autoresizingMask = [.width, .height]
        surface.addSubview(hostingView)
        configureDrop(on: surface)
        panel.contentView = surface
        self.hosting = hostingView
    }

    isolated deinit {
        dismissHighlightTask?.cancel()
        removeMonitors()
    }

    var isVisible: Bool { panel.isVisible }
    var panelWindow: NSPanel { panel }
    var panelFrame: NSRect { panel.frame }
    var showsRecentClips: Bool { appearance.showsRecentTrayClips }
    var currentPlacement: StatusTrayResolvedPlacement { resolvedPlacement }
    private var visibleCardCount: Int {
        guard showsRecentClips, let cards = snapshot?.recentCards else { return 0 }
        return cards.prefix(3).filter { original(for: $0.id) != nil }.count
    }

    fileprivate func refreshPanelAccessibilityValue() {
        let value = AXID.SemanticValue.statusTray(
            pendingCount: snapshot?.pendingOutboxCount ?? 0,
            cardCount: visibleCardCount
        )
        if panel.accessibilityValue() as? String != value {
            panel.setAccessibilityValue(value)
        }
    }
    fileprivate var isCaptureBusy: Bool {
        if case .saving = captureState { return true }
        return coordinator.isCapturingSelection
    }

    private func configureDrop(on view: StatusTextDropView) {
        view.acceptsText = { [weak self] in
            guard let self, case .idle = self.captureState else { return false }
            return !self.coordinator.isCapturingSelection
        }
        view.onHover = { [weak self] over in
            if let self, self.highlighted != over { self.highlighted = over }
        }
        view.onDrop = { [weak self] text in self?.save(text) }
    }

    func show(anchorContext: StatusTrayAnchorContext, snapshot: MenuStatusSnapshot) {
        self.snapshot = snapshot
        refreshPanelAccessibilityValue()
        let alreadyVisible = panel.isVisible
        activeAnchorContext = anchorContext

        let seedBodyHeight = measuredBodyHeight > 1 ? measuredBodyHeight : 220
        let preliminary = StatusTrayPopoverPlacement.resolve(
            anchor: anchorContext.anchorRect,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: seedBodyHeight),
            display: anchorContext.display
        )
        if resolvedPlacement != preliminary {
            resolvedPlacement = preliminary
        }
        measuredBodyHeight = measureBodyHeight()
        applyPlacement()

        guard !alreadyVisible else { return }
        panel.orderFrontRegardless()
        installMonitors()
        onOpenChange(true)
    }

    @discardableResult
    func requestDismiss(reason: StatusTrayDismissReason) -> StatusTrayDismissDecision {
        let decision = StatusTrayDismissalPolicy.evaluate(
            reason: reason,
            isDismissible: captureState.isDismissible
        )
        switch decision {
        case .close:
            close()
        case .keepOpen:
            triggerDismissBlockedFeedback()
        }
        return decision
    }

    func close() {
        let wasVisible = panel.isVisible
        panel.orderOut(nil)
        outsidePointerTracker.reset()
        highlighted = false
        activeAnchorContext = nil
        dismissHighlightTask?.cancel()
        dismissHighlightTask = nil
        isDismissAttemptHighlighted = false
        removeMonitors()
        if wasVisible {
            onOpenChange(false)
        }
    }

    func update(_ snapshot: MenuStatusSnapshot) {
        guard isVisible else { return }
        if self.snapshot != snapshot {
            self.snapshot = snapshot
            refreshPanelAccessibilityValue()
            relayoutIfNeeded()
        }
    }

    func relayoutIfNeeded() {
        guard isVisible else { return }
        refreshPanelAccessibilityValue()
        let fitted = measureBodyHeight()
        if fitted > 1, abs(fitted - measuredBodyHeight) >= 0.5 {
            measuredBodyHeight = fitted
        }
        applyPlacement()
    }

    static func isPlainEscapeKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53 else { return false }
        return event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }

    @discardableResult
    func handleEscapeKey(_ event: NSEvent) -> Bool {
        guard isVisible, Self.isPlainEscapeKey(event) else { return false }
        requestDismiss(reason: .escapeKey)
        return true
    }

    fileprivate func updateMeasuredBodyHeight(_ height: CGFloat) {
        let rounded = ceil(height)
        guard rounded > 1, abs(rounded - measuredBodyHeight) >= 0.5 else { return }
        measuredBodyHeight = rounded
        guard isVisible else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            self.applyPlacement()
        }
    }

    private func measureBodyHeight() -> CGFloat {
        guard let hosting else { return measuredBodyHeight > 1 ? measuredBodyHeight : 220 }
        hosting.invalidateIntrinsicContentSize()
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize.height - resolvedPlacement.arrowHeight
        if fitted > 1 {
            return ceil(fitted)
        }
        return measuredBodyHeight > 1 ? measuredBodyHeight : 220
    }

    private func applyPlacement() {
        guard let anchorContext = activeAnchorContext else { return }
        let bodyHeight = measuredBodyHeight > 1 ? measuredBodyHeight : 220
        let placement = StatusTrayPopoverPlacement.resolve(
            anchor: anchorContext.anchorRect,
            bodySize: NSSize(width: StatusTrayMetrics.panelWidth, height: bodyHeight),
            display: anchorContext.display
        )
        if resolvedPlacement != placement {
            resolvedPlacement = placement
        }
        if panel.frame != placement.panelFrame {
            panel.setFrame(placement.panelFrame, display: true)
        }
        panel.invalidateShadow()
    }

    private func liveAnchorRect() -> NSRect {
        if let active = activeAnchorContext {
            if let live = currentAnchorRect(),
               live.width > 0, live.height > 0,
               active.display.frame.contains(NSPoint(x: live.midX, y: live.midY)) {
                return live
            }
            return active.anchorRect
        }
        return currentAnchorRect() ?? .zero
    }

    private func installMonitors() {
        removeMonitors()
        let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp]

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handlePointerEvent(event)
            }
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                _ = self?.handleEscapeKey(event)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseEvents.union(.keyDown)) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if event.type == .keyDown {
                return self.handleEscapeKey(event) ? nil : event
            }
            self.handlePointerEvent(event)
            return event
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                self.requestDismiss(reason: .spaceChanged)
            }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        globalMouseMonitor = nil
        globalKeyMonitor = nil
        localMonitor = nil
        spaceObserver = nil
        screenObserver = nil
    }

    private func handlePointerEvent(_ event: NSEvent) {
        guard isVisible else { return }
        let point = NSEvent.mouseLocation
        let insidePanel = panel.frame.contains(point)
        let anchor = liveAnchorRect()
        let insideAnchor = !anchor.isEmpty && anchor.insetBy(dx: -4, dy: -4).contains(point)

        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            outsidePointerTracker.handleMouseDown(
                at: point,
                insidePanel: insidePanel,
                insideAnchor: insideAnchor
            )
        } else if outsidePointerTracker.handleMouseUp(
            at: point,
            insidePanel: insidePanel,
            insideAnchor: insideAnchor
        ) {
            requestDismiss(reason: .outsidePress)
        }
    }

    private func handleScreenParametersChanged() {
        guard isVisible, let active = activeAnchorContext else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            requestDismiss(reason: .programmatic)
            return
        }
        let fallbackMenuBarHeight = StatusTrayDisplayGeometry.defaultMenuBarHeight(screens: screens)
        let displays = screens.map {
            StatusTrayDisplayGeometry(screen: $0, fallbackMenuBarHeight: fallbackMenuBarHeight)
        }
        if let liveAnchor = currentAnchorRect(),
           liveAnchor.width > 0, liveAnchor.height > 0,
           let matchingDisplay = displays.first(where: {
               $0.frame.contains(NSPoint(x: liveAnchor.midX, y: liveAnchor.midY))
           }),
           matchingDisplay.frame.intersects(active.display.frame) {
            activeAnchorContext = StatusTrayAnchorContext(anchorRect: liveAnchor, display: matchingDisplay)
            applyPlacement()
            return
        }
        let activeMid = NSPoint(x: active.anchorRect.midX, y: active.anchorRect.midY)
        if let matchingDisplay = displays.first(where: { $0.frame.contains(activeMid) }) {
            let menuBarBottomY = matchingDisplay.menuBarBottomY
            let refreshedAnchor = NSRect(
                x: active.anchorRect.minX,
                y: menuBarBottomY,
                width: active.anchorRect.width,
                height: max(matchingDisplay.frame.maxY - menuBarBottomY, 24)
            )
            activeAnchorContext = StatusTrayAnchorContext(anchorRect: refreshedAnchor, display: matchingDisplay)
            applyPlacement()
            return
        }
        requestDismiss(reason: .programmatic)
    }

    private func triggerDismissBlockedFeedback() {
        isDismissAttemptHighlighted = true
        dismissHighlightTask?.cancel()
        dismissHighlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let self else { return }
            self.isDismissAttemptHighlighted = false
        }
    }

    fileprivate func run(_ command: AppCommand) {
        requestDismiss(reason: .actionCompleted)
        onCommand(command)
    }

    fileprivate func more() {
        requestDismiss(reason: .actionCompleted)
        onMore()
    }

    fileprivate func original(for id: String) -> String? {
        coordinator.cards.first { $0.id == id }?.verbatimText
    }

    fileprivate func save(_ text: String) {
        captureState = .saving
        Task { [weak self] in
            guard let self else { return }
            let result = await coordinator.captureQuickClip(text)
            switch result {
            case .saved, .queuedOffline:
                captureState = .idle
                onSaved()
            case .ignoredBusy:
                let message = coordinator.language == .zhHans ? "正在保存另一条片段" : "Another clip is being saved"
                captureState = .retry(text, message: message)
            case .failed(let error):
                captureState = .retry(text, message: error.localizedDescription(in: coordinator.language))
            }
        }
    }

    fileprivate func discardFailedDrop() {
        captureState = .idle
        isDismissAttemptHighlighted = false
    }
}

private struct TrayBodyHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private struct StatusTrayPopoverShape: InsettableShape {
    let cornerRadius: CGFloat
    let arrowWidth: CGFloat
    let arrowHeight: CGFloat
    let arrowCenterX: CGFloat
    let showsArrow: Bool
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> StatusTrayPopoverShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let inset = max(0, insetAmount)
        let effectiveArrowHeight: CGFloat = showsArrow ? arrowHeight : 0
        let bodyMinX = rect.minX + inset
        let bodyMaxX = rect.maxX - inset
        let bodyMinY = rect.minY + effectiveArrowHeight + inset
        let bodyMaxY = rect.maxY - inset
        let bodyWidth = bodyMaxX - bodyMinX
        let bodyHeight = bodyMaxY - bodyMinY
        guard bodyWidth > 0, bodyHeight > 0 else { return Path() }

        let radius = max(0, min(cornerRadius - inset, min(bodyWidth, bodyHeight) / 2))
        let halfArrow = max(2, arrowWidth / 2 - inset * 0.5)
        let tipY = rect.minY + inset
        let minCenter = bodyMinX + radius + halfArrow + 2
        let maxCenter = bodyMaxX - radius - halfArrow - 2
        let canDrawArrow = showsArrow && effectiveArrowHeight > 0 && minCenter <= maxCenter
        let cx = min(max(rect.minX + arrowCenterX, minCenter), maxCenter)

        var path = Path()
        path.move(to: CGPoint(x: bodyMinX + radius, y: bodyMinY))

        if canDrawArrow {
            path.addLine(to: CGPoint(x: cx - halfArrow, y: bodyMinY))
            path.addCurve(
                to: CGPoint(x: cx, y: tipY),
                control1: CGPoint(x: cx - halfArrow * 0.45, y: bodyMinY),
                control2: CGPoint(x: cx - halfArrow * 0.18, y: tipY)
            )
            path.addCurve(
                to: CGPoint(x: cx + halfArrow, y: bodyMinY),
                control1: CGPoint(x: cx + halfArrow * 0.18, y: tipY),
                control2: CGPoint(x: cx + halfArrow * 0.45, y: bodyMinY)
            )
        }

        path.addLine(to: CGPoint(x: bodyMaxX - radius, y: bodyMinY))
        path.addArc(
            tangent1End: CGPoint(x: bodyMaxX, y: bodyMinY),
            tangent2End: CGPoint(x: bodyMaxX, y: bodyMinY + radius),
            radius: radius
        )
        path.addLine(to: CGPoint(x: bodyMaxX, y: bodyMaxY - radius))
        path.addArc(
            tangent1End: CGPoint(x: bodyMaxX, y: bodyMaxY),
            tangent2End: CGPoint(x: bodyMaxX - radius, y: bodyMaxY),
            radius: radius
        )
        path.addLine(to: CGPoint(x: bodyMinX + radius, y: bodyMaxY))
        path.addArc(
            tangent1End: CGPoint(x: bodyMinX, y: bodyMaxY),
            tangent2End: CGPoint(x: bodyMinX, y: bodyMaxY - radius),
            radius: radius
        )
        path.addLine(to: CGPoint(x: bodyMinX, y: bodyMinY + radius))
        path.addArc(
            tangent1End: CGPoint(x: bodyMinX, y: bodyMinY),
            tangent2End: CGPoint(x: bodyMinX + radius, y: bodyMinY),
            radius: radius
        )
        path.closeSubpath()
        return path
    }
}

private struct StatusTrayPrimaryButtonStyle: ButtonStyle {
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        StatusTrayPrimaryButtonSurface(configuration: configuration, height: height)
    }
}

private struct StatusTrayPrimaryButtonSurface: View {
    let configuration: ButtonStyle.Configuration
    let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    private var fillColor: Color {
        guard isEnabled else { return Color.black.opacity(0.08) }
        if configuration.isPressed {
            return Color(red: 0, green: 79 / 255, blue: 170 / 255)
        }
        if isHovered {
            return Color(red: 0, green: 92 / 255, blue: 196 / 255)
        }
        return Color(red: 0, green: 104 / 255, blue: 217 / 255)
    }

    var body: some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isEnabled ? Color.white : Color(white: 0.45))
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onHover { isHovered = $0 }
    }
}

private struct StatusTraySecondaryButtonStyle: ButtonStyle {
    let height: CGFloat
    var horizontalPadding: CGFloat = 10
    var fontSize: CGFloat = 12
    var cornerRadius: CGFloat = 7

    func makeBody(configuration: Configuration) -> some View {
        StatusTraySecondaryButtonSurface(
            configuration: configuration,
            height: height,
            horizontalPadding: horizontalPadding,
            fontSize: fontSize,
            cornerRadius: cornerRadius
        )
    }
}

private struct StatusTraySecondaryButtonSurface: View {
    let configuration: ButtonStyle.Configuration
    let height: CGFloat
    let horizontalPadding: CGFloat
    let fontSize: CGFloat
    let cornerRadius: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    private var fillColor: Color {
        guard isEnabled else { return Color.black.opacity(0.04) }
        if configuration.isPressed {
            return Color(red: 0.894, green: 0.914, blue: 0.941)
        }
        if isHovered {
            return Color(red: 0.945, green: 0.957, blue: 0.973)
        }
        return Color.white
    }

    var body: some View {
        configuration.label
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(isEnabled ? Color.primary : Color(white: 0.48))
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background(fillColor, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Color.black.opacity(isHovered ? 0.24 : 0.16), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
            .onHover { isHovered = $0 }
    }
}

private struct StatusTrayFooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StatusTrayFooterButtonSurface(configuration: configuration)
    }
}

private struct StatusTrayFooterButtonSurface: View {
    let configuration: ButtonStyle.Configuration
    @State private var isHovered = false

    private var fillColor: Color {
        if configuration.isPressed {
            return Color.black.opacity(0.11)
        }
        if isHovered {
            return Color.black.opacity(0.06)
        }
        return Color.clear
    }

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color(white: 0.22))
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .onHover { isHovered = $0 }
    }
}

private struct StatusTrayAttentionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StatusTrayAttentionButtonSurface(configuration: configuration)
    }
}

private struct StatusTrayAttentionButtonSurface: View {
    let configuration: ButtonStyle.Configuration
    @State private var isHovered = false

    private var fillOpacity: Double {
        if configuration.isPressed { return 0.24 }
        if isHovered { return 0.18 }
        return 0.12
    }

    var body: some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color(red: 0.56, green: 0.28, blue: 0))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                Color(red: 0.96, green: 0.62, blue: 0.04).opacity(fillOpacity),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(red: 0.72, green: 0.40, blue: 0).opacity(0.32), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .onHover { isHovered = $0 }
    }
}

private struct StatusTextTrayBody: View {
    unowned let tray: StatusTextTray
    private var language: AppLanguage { tray.snapshot?.language ?? .zhHans }

    private func label(_ chinese: String, _ english: String) -> String {
        language == .zhHans ? chinese : english
    }

    private var popoverShape: StatusTrayPopoverShape {
        StatusTrayPopoverShape(
            cornerRadius: StatusTrayMetrics.cornerRadius,
            arrowWidth: StatusTrayMetrics.arrowSize.width,
            arrowHeight: StatusTrayMetrics.arrowSize.height,
            arrowCenterX: tray.resolvedPlacement.arrowCenterX,
            showsArrow: tray.resolvedPlacement.showsArrow
        )
    }

    private var visibleCards: [(card: MenuStatusSnapshot.RecentCardItem, original: String)] {
        guard tray.showsRecentClips, let cards = tray.snapshot?.recentCards else { return [] }
        return cards.prefix(3).compactMap { card in
            guard let original = tray.original(for: card.id) else { return nil }
            return (card, original)
        }
    }

    var body: some View {
        contentBody
            .padding(.top, tray.resolvedPlacement.arrowHeight)
            .frame(width: StatusTrayMetrics.panelWidth, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                popoverShape
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .overlay {
                        popoverShape.strokeBorder(Color.black.opacity(0.14), lineWidth: 1)
                    }
            }
            .overlay {
                if tray.highlighted {
                    dropHighlightOverlay
                }
            }
            .onPreferenceChange(TrayBodyHeightPreferenceKey.self) { height in
                tray.updateMeasuredBodyHeight(height)
            }
            .onChange(of: visibleCards.count) { _, _ in
                tray.refreshPanelAccessibilityValue()
            }
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: StatusTrayMetrics.sectionSpacing) {
            headerRow
            actionRow
            recentSection
            footerSection
        }
        .padding(.horizontal, StatusTrayMetrics.horizontalPadding)
        .padding(.vertical, StatusTrayMetrics.verticalPadding)
        .frame(width: StatusTrayMetrics.panelWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: TrayBodyHeightPreferenceKey.self, value: proxy.size.height)
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: StatusTrayMetrics.itemSpacing) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Coding Rewind")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                Text(tray.showsRecentClips
                    ? label("拖入文本暂存 · 拖出卡片使用原文", "Drop text to save · Drag a card for its original text")
                    : label("拖入文本暂存", "Drop text to save"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(white: 0.35))
                    .lineLimit(1)
            }
            Spacer(minLength: StatusTrayMetrics.itemSpacing)
            HStack(spacing: 6) {
                Button(AppStrings.openLibraryMenu(in: language)) {
                    tray.run(.openLibraryWindow)
                }
                .buttonStyle(StatusTraySecondaryButtonStyle(height: 26, horizontalPadding: 10, fontSize: 12))
                .accessibilityIdentifier(AXID.StatusTray.openLibrary)

                Button { tray.more() } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(StatusTraySecondaryButtonStyle(height: 26, horizontalPadding: 0, fontSize: 12))
                .accessibilityLabel(label("更多操作", "More actions"))
                .accessibilityIdentifier(AXID.StatusTray.more)
            }
        }
    }

    private var actionRow: some View {
        HStack(spacing: StatusTrayMetrics.itemSpacing) {
            Button { tray.run(.captureSelection) } label: {
                Label(label("保存所选文本", "Save Selection"), systemImage: "selection.pin.in.out")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(StatusTrayPrimaryButtonStyle(height: 34))
            .disabled(tray.isCaptureBusy)
            .accessibilityIdentifier(AXID.StatusTray.captureSelection)

            Button { tray.run(.quickCapture) } label: {
                Label(label("写一条", "Write a Clip"), systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(StatusTraySecondaryButtonStyle(height: 34, horizontalPadding: 12, fontSize: 13, cornerRadius: 8))
            .accessibilityIdentifier(AXID.StatusTray.quickCapture)
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: StatusTrayMetrics.itemSpacing) {
            if tray.showsRecentClips {
                HStack(alignment: .firstTextBaseline) {
                    Text(AppStrings.recentClips(in: language))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(label("近 72 小时", "Last 72 hours"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color(white: 0.38))
                }
            }
            let cards = visibleCards
            if !cards.isEmpty {
                HStack(spacing: StatusTrayMetrics.cardSpacing) {
                    ForEach(cards, id: \.card.id) { entry in
                        StatusTrayCardView(
                            card: entry.card,
                            original: entry.original,
                            hint: label("点按打开片段，拖动以复制原文", "Click to open, or drag to copy original text"),
                            onOpen: { tray.run(.selectRecentCard(entry.card.id)) }
                        )
                    }
                }
            } else {
                dropWell
            }
        }
    }

    private var dropWell: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 13, weight: .medium))
            Text(label("把选中的文字拖到这里", "Drag selected text here"))
                .font(.system(size: 12.5, weight: .medium))
        }
        .foregroundStyle(Color(white: 0.36))
        .frame(maxWidth: .infinity, minHeight: 56)
        .background(Color.black.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    Color.black.opacity(0.22),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AXID.StatusTray.dropWell)
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle()
                .fill(Color.black.opacity(0.08))
                .frame(height: 1)
            footerContent
        }
    }

    @ViewBuilder
    private var footerContent: some View {
        switch tray.captureState {
        case .idle:
            HStack(alignment: .center, spacing: StatusTrayMetrics.itemSpacing) {
                Button { tray.run(.toggleHUD) } label: {
                    Label(
                        tray.snapshot?.toggleHUDTitle ?? label("显示片段浮窗", "Show Snippet HUD"),
                        systemImage: "rectangle.on.rectangle"
                    )
                }
                .buttonStyle(StatusTrayFooterButtonStyle())
                .padding(.leading, -6)
                .accessibilityIdentifier(AXID.StatusTray.toggleHUD)

                Spacer(minLength: StatusTrayMetrics.itemSpacing)

                if let attention = tray.snapshot?.attentionTitle {
                    Button { tray.run(.openSettingsPage(.integrations)) } label: {
                        Label(attention, systemImage: "exclamationmark.triangle.fill")
                            .lineLimit(1)
                    }
                    .buttonStyle(StatusTrayAttentionButtonStyle())
                    .accessibilityIdentifier(AXID.StatusTray.attention)
                } else if let pending = tray.snapshot?.pendingOutboxCount, pending > 0 {
                    Label(
                        label("待同步 \(pending) 条", "\(pending) pending sync"),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(red: 0.60, green: 0.31, blue: 0))
                    .lineLimit(1)
                    .accessibilityIdentifier(AXID.StatusTray.pendingSync)
                } else {
                    Text(label("Esc 关闭", "Esc to close"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color(white: 0.44))
                        .accessibilityHidden(true)
                }
            }
        case .saving:
            HStack(spacing: StatusTrayMetrics.itemSpacing) {
                ProgressView()
                    .controlSize(.small)
                Text(label("正在暂存…", "Saving…"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(tray.isDismissAttemptHighlighted
                        ? Color(red: 0, green: 104 / 255, blue: 217 / 255).opacity(0.12)
                        : Color.clear)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        tray.isDismissAttemptHighlighted
                            ? Color(red: 0, green: 104 / 255, blue: 217 / 255).opacity(0.45)
                            : Color.clear,
                        lineWidth: 1
                    )
            }
            .animation(.easeOut(duration: 0.18), value: tray.isDismissAttemptHighlighted)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(AXID.StatusTray.savingStatus)
        case .retry(let text, let message):
            HStack(spacing: StatusTrayMetrics.itemSpacing) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.78, green: 0.14, blue: 0.16))
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(red: 0.78, green: 0.14, blue: 0.16))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button(label("重试", "Retry")) { tray.save(text) }
                    .buttonStyle(StatusTraySecondaryButtonStyle(height: 24, horizontalPadding: 8, fontSize: 11.5, cornerRadius: 6))
                    .accessibilityIdentifier(AXID.StatusTray.retrySave)
                Button(label("放弃", "Discard")) { tray.discardFailedDrop() }
                    .buttonStyle(StatusTraySecondaryButtonStyle(height: 24, horizontalPadding: 8, fontSize: 11.5, cornerRadius: 6))
                    .accessibilityIdentifier(AXID.StatusTray.discardDrop)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(red: 0.78, green: 0.14, blue: 0.16).opacity(tray.isDismissAttemptHighlighted ? 0.18 : 0.08))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        Color(red: 0.78, green: 0.14, blue: 0.16).opacity(tray.isDismissAttemptHighlighted ? 0.60 : 0.22),
                        lineWidth: 1
                    )
            }
            .animation(.easeOut(duration: 0.18), value: tray.isDismissAttemptHighlighted)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AXID.StatusTray.retryStatus)
        }
    }

    private var dropHighlightOverlay: some View {
        popoverShape
            .fill(Color(red: 0.92, green: 0.97, blue: 0.91).opacity(0.96))
            .overlay {
                popoverShape.strokeBorder(Color(red: 0.13, green: 0.56, blue: 0.24), lineWidth: 2)
            }
            .overlay {
                Label(label("松开以暂存文本", "Release to save text"), systemImage: "arrow.down.to.line")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(red: 0.09, green: 0.36, blue: 0.16))
                    .padding(.top, tray.resolvedPlacement.arrowHeight)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct StatusTrayCardView: View {
    let card: MenuStatusSnapshot.RecentCardItem
    let original: String
    let hint: String
    let onOpen: () -> Void

    @State private var isHovered = false
    @State private var isPressed = false
    @State private var isFocused = false

    private var fillColor: Color {
        if isPressed {
            return Color(red: 0.902, green: 0.933, blue: 0.976)
        }
        if isHovered {
            return Color(red: 0.941, green: 0.957, blue: 0.980)
        }
        return Color.white
    }

    private var borderColor: Color {
        if isFocused || isHovered {
            return Color(red: 0, green: 104 / 255, blue: 217 / 255)
        }
        return Color.black.opacity(0.14)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(card.titlePreview)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                Text(card.sourcePlatform)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.38))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color(white: 0.50))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(
            maxWidth: .infinity,
            minHeight: StatusTrayMetrics.cardHeight,
            maxHeight: StatusTrayMetrics.cardHeight,
            alignment: .topLeading
        )
        .background(fillColor, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(borderColor, lineWidth: isFocused ? 1.5 : 1)
        }
        .accessibilityHidden(true)
        .overlay {
            StatusTrayCardControl(
                identifier: AXID.StatusTray.card(card.id),
                label: "\(card.titlePreview) · \(card.sourcePlatform)",
                hint: hint,
                original: original,
                open: onOpen,
                onInteractionChange: { hovered, pressed, focused in
                    if isHovered != hovered { isHovered = hovered }
                    if isPressed != pressed { isPressed = pressed }
                    if isFocused != focused { isFocused = focused }
                }
            )
        }
    }
}

private struct StatusTrayCardControl: NSViewRepresentable {
    let identifier: String
    let label: String
    let hint: String
    let original: String
    let open: () -> Void
    let onInteractionChange: (Bool, Bool, Bool) -> Void

    func makeNSView(context: Context) -> StatusTrayCardButton {
        StatusTrayCardButton()
    }

    func updateNSView(_ button: StatusTrayCardButton, context: Context) {
        button.setAccessibilityIdentifier(identifier)
        button.setAccessibilityLabel(label)
        button.setAccessibilityHelp(hint)
        if let cell = button.cell {
            cell.setAccessibilityIdentifier(identifier)
            cell.setAccessibilityLabel(label)
            cell.setAccessibilityHelp(hint)
        }
        button.original = original
        button.open = open
        button.onInteractionChange = onInteractionChange
    }
}

private final class StatusTrayCardButton: NSButton, NSDraggingSource {
    var original = ""
    var open: () -> Void = {}
    var onInteractionChange: (Bool, Bool, Bool) -> Void = { _, _, _ in }

    private var pressed: NSPoint?
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressedState = false
    private var isFocusedState = false

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(openCard)
        focusRingType = .exterior
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func openCard() { open() }

    override var acceptsFirstResponder: Bool { true }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    override func updateTrackingAreas() {
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        super.updateTrackingAreas()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            isFocusedState = true
            notifyInteraction()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            isFocusedState = false
            notifyInteraction()
        }
        return resigned
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        notifyInteraction()
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressedState = false
        notifyInteraction()
        super.mouseExited(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressed = event.locationInWindow
        isPressedState = true
        notifyInteraction()
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            pressed = nil
            isPressedState = false
            notifyInteraction()
        }
        if pressed != nil, bounds.contains(convert(event.locationInWindow, from: nil)) {
            performClick(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed,
              hypot(event.locationInWindow.x - pressed.x, event.locationInWindow.y - pressed.y) >= 4 else { return }
        self.pressed = nil
        isPressedState = false
        notifyInteraction()
        let payload = NSPasteboardItem()
        payload.setString(original, forType: .string)
        payload.setData(Data(), forType: StatusTextDropView.cardMarker)
        let item = NSDraggingItem(pasteboardWriter: payload)
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            NSRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22),
            contents: NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        )
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49, 36, 76:
            performClick(nil)
        case 123:
            moveCardFocus(step: -1)
        case 124:
            moveCardFocus(step: 1)
        default:
            super.keyDown(with: event)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    private func notifyInteraction() {
        onInteractionChange(isHovered, isPressedState, isFocusedState)
    }

    private func moveCardFocus(step: Int) {
        guard let root = window?.contentView else { return }
        var cards: [StatusTrayCardButton] = []
        Self.collectCardButtons(in: root, into: &cards)
        let ordered = cards.sorted {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
        guard let currentIndex = ordered.firstIndex(where: { $0 === self }) else { return }
        let nextIndex = currentIndex + step
        guard ordered.indices.contains(nextIndex) else { return }
        window?.makeFirstResponder(ordered[nextIndex])
    }

    private static func collectCardButtons(in view: NSView, into result: inout [StatusTrayCardButton]) {
        if let card = view as? StatusTrayCardButton, !card.isHidden {
            result.append(card)
        }
        for child in view.subviews {
            collectCardButtons(in: child, into: &result)
        }
    }
}
