// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Observation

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
    @ObservationIgnored private var body: StatusTextTrayBody?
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
        let trayBody = StatusTextTrayBody(tray: self)
        trayBody.frame = surface.bounds
        trayBody.autoresizingMask = [.width, .height]
        surface.addSubview(trayBody)
        configureDrop(on: surface)
        panel.contentView = surface
        self.body = trayBody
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
        body?.stopObserving()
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
        body?.measure() ?? 220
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
        body?.needsDisplay = true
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
        coordinator.hotClipText(for: id)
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

final class StatusTrayCardButton: NSButton, NSDraggingSource {
    private weak var tray: StatusTextTray?
    private let cardID: String

    // A body edit can leave the menu preview unchanged. Resolve it at drag time.
    var original: String? { tray?.original(for: cardID) }

    var onInteractionChange: (Bool, Bool, Bool) -> Void = { _, _, _ in }

    private var pressed: NSPoint?
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressedState = false
    private var isFocusedState = false

    init(tray: StatusTextTray, cardID: String) {
        self.tray = tray
        self.cardID = cardID
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(openCard)
        focusRingType = .exterior
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func openCard() { tray?.run(.selectRecentCard(cardID)) }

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
        guard let original else { return }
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

private final class StatusTextTrayBody: RewindView {
    private typealias ID = AXID.StatusTray
    private typealias Metrics = StatusTrayMetrics
    private weak var tray: StatusTextTray?
    private let column = NSStackView.column(spacing: Metrics.sectionSpacing)
    private let recent = NSStackView.column()
    private lazy var observation = ViewObservation { [weak self] in self?.render() }
    private var previousCards: [MenuStatusSnapshot.RecentCardItem]?
    private var previousLanguage: AppLanguage?
    private var language: AppLanguage { tray?.snapshot?.language ?? .zhHans }

    init(tray: StatusTextTray) {
        self.tray = tray
        super.init(frame: .zero)
        addSubview(column)
        column.translatesAutoresizingMaskIntoConstraints = false
        column.widthAnchor.constraint(equalToConstant: Metrics.panelWidth - Metrics.horizontalPadding * 2).isActive = true
        column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.horizontalPadding).isActive = true
        column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.verticalPadding).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func stopObserving() { observation.stop() }

    func measure() -> CGFloat {
        observation.start(refreshIfActive: true)
        return ceil(column.fittingSize.height) + Metrics.verticalPadding * 2
    }

    private func label(_ zh: String, _ en: String) -> String { language == .zhHans ? zh : en }

    private func render() {
        guard let tray else { return }
        let description = tray.showsRecentClips
            ? label("拖入文本暂存 · 拖出卡片使用原文", "Drop text to save · Drag a card for its original text")
            : label("拖入文本暂存", "Drop text to save")
        let library = RewindButton(AppStrings.openLibraryMenu(in: language), id: ID.openLibrary, role: .secondary) {
            [weak tray] in tray?.run(.openLibraryWindow)
        }
        library.setContentHuggingPriority(.required, for: .horizontal)
        let header = NSStackView.row([
            NSStackView.column([RewindUI.label("Coding Rewind", size: 15, weight: .semibold),
                                RewindUI.label(description, size: 10.5, color: .secondaryLabelColor, lines: 2)], spacing: 2),
            library,
            RewindUI.icon("ellipsis", label("更多操作", "More actions"), ID.more) { [weak tray] in
                tray?.more()
            }.sized(width: 24, height: 22)
        ])
        header.distribution = .fill
        let actions = NSStackView.row([
            RewindButton(label("保存所选文本", "Save Selection"), id: ID.captureSelection, role: .primary) {
                [weak tray] in tray?.run(.captureSelection)
            }.enabled(!tray.isCaptureBusy),
            RewindButton(label("写一条", "Write a Clip"), id: ID.quickCapture, role: .secondary,
                         symbol: "square.and.pencil") { [weak tray] in tray?.run(.quickCapture) }
        ])
        actions.distribution = .fillEqually
        let cards = (tray.snapshot?.recentCards ?? []).prefix(3).filter { tray.original(for: $0.id) != nil }
        if previousCards != Array(cards) || previousLanguage != language || recent.arrangedSubviews.count != (tray.showsRecentClips ? 2 : 1) {
            previousLanguage = language
            previousCards = Array(cards)
            recent.clearRows()
            if tray.showsRecentClips {
                recent.appendRow(NSStackView.row([RewindUI.caption(AppStrings.recentClips(in: language)), NSView.spring(),
                                                  RewindUI.caption(label("近 72 小时", "Last 72 hours"))]))
            }
            if cards.isEmpty || !tray.showsRecentClips {
                let message = label("把选中的文字拖到这里", "Drag selected text here")
                let well = RewindUI.label(message, color: .secondaryLabelColor)
                well.alignment = .center
                recent.appendRow(well.padded(12).surface(inset: 2).identified(ID.dropWell, label: message, role: .group))
            } else {
                let row = NSStackView.row(spacing: Metrics.cardSpacing)
                row.distribution = .fillEqually
                for card in cards {
                    let button = StatusTrayCardButton(tray: tray, cardID: card.id)
                    button.identified(ID.card(card.id), label: card.titlePreview + " · " + card.sourcePlatform)
                    button.setAccessibilityHelp(label("点按打开片段，拖动以复制原文", "Click to open, or drag to copy original text"))
                    let content = NSStackView.column([RewindUI.label(card.titlePreview, weight: .medium, lines: 3),
                        NSView.spring(), NSStackView.row([RewindUI.caption(card.sourcePlatform), NSView.spring(),
                        RewindUI.symbol("line.3.horizontal", size: 10, color: .secondaryLabelColor)])], spacing: 2)
                    let box = content.surface(.white, opacity: 1)
                    box.borderColor = .separatorColor
                    box.pin(button)
                    button.onInteractionChange = { [weak box] hover, pressed, focus in
                        box?.borderColor = hover || focus ? .systemBlue : .separatorColor
                        box?.fillColor = NSColor.white.blended(withFraction: pressed ? 0.13 : hover ? 0.07 : 0, of: .systemBlue) ?? .white
                    }
                    row.addArrangedSubview(box.sized(height: Metrics.cardHeight))
                }
                recent.appendRow(row)
            }
        }
        column.display([header, actions, recent, RewindUI.divider(), footer(tray)])
        column.alphaValue = tray.highlighted ? 0.14 : 1
        needsDisplay = true
        tray.refreshPanelAccessibilityValue()
        tray.updateMeasuredBodyHeight(column.fittingSize.height + Metrics.verticalPadding * 2)
    }

    private func footer(_ tray: StatusTextTray) -> NSView {
        switch tray.captureState {
        case .idle:
            let toggle = tray.snapshot?.toggleHUDTitle ?? label("显示片段浮窗", "Show Snippet HUD")
            let row = NSStackView.row([RewindButton(toggle, id: ID.toggleHUD, symbol: "rectangle.on.rectangle") {
                [weak tray] in tray?.run(.toggleHUD)
            }, NSView.spring()])
            if let attention = tray.snapshot?.attentionTitle {
                let button = RewindButton(attention, id: ID.attention, symbol: "exclamationmark.triangle.fill") {
                    [weak tray] in tray?.run(.openSettingsPage(.integrations))
                }
                button.setAccessibilityLabel(attention)
                row.addArrangedSubview(button)
            } else if let count = tray.snapshot?.pendingOutboxCount, count > 0 {
                row.addArrangedSubview(RewindUI.caption(label("待同步 \(count) 条", "\(count) pending sync")).identified(ID.pendingSync))
            } else {
                row.addArrangedSubview(RewindUI.caption(label("Esc 关闭", "Esc to close")))
            }
            return row
        case .saving:
            let text = label("正在暂存…", "Saving…")
            return NSStackView.row([RewindUI.spinner(), RewindUI.label(text), NSView.spring()])
                .surface(.systemBlue, opacity: tray.isDismissAttemptHighlighted ? 0.15 : 0)
                .identified(ID.savingStatus, label: text, role: .group)
        case .retry(let text, let message):
            return NSStackView.row([
                RewindUI.symbol("exclamationmark.circle.fill", color: .systemRed),
                RewindUI.label(message, lines: 2),
                RewindButton(label("重试", "Retry"), id: ID.retrySave, role: .secondary) { [weak tray] in tray?.save(text) },
                RewindButton(label("放弃", "Discard"), id: ID.discardDrop) { [weak tray] in tray?.discardFailedDrop() }
            ]).surface(.systemRed, opacity: tray.isDismissAttemptHighlighted ? 0.2 : 0.08)
                .identified(ID.retryStatus, role: .group)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let tray else { return }
        let placement = tray.resolvedPlacement
        let top = placement.arrowHeight + 0.5
        let rect = NSRect(x: 0.5, y: top, width: bounds.width - 1, height: bounds.height - top - 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: Metrics.cornerRadius, yRadius: Metrics.cornerRadius)
        let fill = tray.highlighted ? NSColor.systemGreen.blended(withFraction: 0.9, of: .white) ?? .white : .windowBackgroundColor
        let stroke = tray.highlighted ? NSColor.systemGreen : .separatorColor
        fill.setFill()
        stroke.setStroke()
        path.fill()
        path.stroke()
        if placement.showsArrow {
            let arrow = NSBezierPath()
            let x = placement.arrowCenterX
            arrow.move(to: .init(x: x - Metrics.arrowSize.width / 2, y: top + 1))
            arrow.line(to: .init(x: x, y: 0.7))
            arrow.line(to: .init(x: x + Metrics.arrowSize.width / 2, y: top + 1))
            arrow.fill()
            arrow.stroke()
        }
        if tray.highlighted {
            let text = NSAttributedString(string: label("松开以暂存文本", "Release to save text"),
                                          attributes: [.font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.systemGreen])
            text.draw(at: NSPoint(x: bounds.midX - text.size().width / 2, y: bounds.midY - 8))
        }
    }
}
