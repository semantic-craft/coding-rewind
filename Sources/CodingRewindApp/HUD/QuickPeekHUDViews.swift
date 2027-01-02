// SPDX-License-Identifier: MIT
// Non-activating frosted-glass floating NSPanel pattern adapted from p0deje/Maccy (MIT).

import AppKit
import CodingRewindCore
import KeyboardShortcuts
import Observation

@MainActor
@Observable
final class QuickPeekHUDFocusModel {
    var isEditingInspectorMetadata: Bool = false
    var isShowingCreatePlace: Bool = false
}

@MainActor
public final class QuickPeekHUDPanel: NSPanel {
    public static let defaultSize = NSSize(width: 780, height: 520)
    public static let minimumSize = NSSize(width: 640, height: 460)

    private let coordinator: AppCoordinator
    private let shortcuts: AppShortcuts
    private let updater: AppUpdater?
    private let onCommand: @MainActor (AppCommand) -> Void
    private let focusModel = QuickPeekHUDFocusModel()
    private let frosted: NSVisualEffectView
    private var rootView: QuickPeekHUDRootView?

    public init(
        coordinator: AppCoordinator,
        shortcuts: AppShortcuts,
        updater: AppUpdater? = nil,
        onCommand: @escaping @MainActor (AppCommand) -> Void
    ) {
        self.coordinator = coordinator
        self.shortcuts = shortcuts
        self.updater = updater
        self.onCommand = onCommand
        let rect = NSRect(origin: .zero, size: Self.defaultSize)
        self.frosted = NSVisualEffectView(frame: rect)
        super.init(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isFloatingPanel = true
        level = .floating
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentMinSize = Self.minimumSize

        frosted.material = .hudWindow
        frosted.blendingMode = .withinWindow
        frosted.state = .active
        frosted.wantsLayer = true
        frosted.layer?.cornerRadius = 14
        frosted.layer?.masksToBounds = true

        contentView = frosted
        position(relativeTo: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidHide(_:)),
            name: NSApplication.didHideNotification,
            object: nil
        )
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func cancelOperation(_ sender: Any?) {
        switch WorkspaceKeyDecision.decideEscape(surface: .hud, state: keyState) {
        case .closeHUDPanel:
            orderOut(sender)
        case let action:
            _ = executeEscapeAction(action)
        }
    }

    public override func orderFrontRegardless() {
        prepareContent()
        super.orderFrontRegardless()
    }

    public override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place == .out {
            resignContentFirstResponderIfNeeded()
            super.order(place, relativeTo: otherWin)
            releaseContent()
            focusModel.isShowingCreatePlace = false
            focusModel.isEditingInspectorMetadata = false
            coordinator.dismissTransientHUDState()
        } else {
            prepareContent()
            super.order(place, relativeTo: otherWin)
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isVisible, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let keyEvent = WorkspaceKeyEvent(event: event)
        let state = keyState
        if state.hasMarkedText {
            switch WorkspaceKeyDecision.decideMarkedTextPerformKeyEquivalent(surface: .hud, event: keyEvent) {
            case .ignoreWithoutSuper: return false
            case .deferToSuper: return super.performKeyEquivalent(with: event)
            }
        }
        if keyEvent.isEscape, keyEvent.modifiers.isEmpty {
            let escape = WorkspaceKeyDecision.decideEscape(surface: .hud, state: state)
            if escape == .closeHUDPanel {
                orderOut(nil)
                return true
            }
            if escape.consumesTransientOverlay {
                return executeEscapeAction(escape)
            }
        }
        if let shared = WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(
            surface: .hud,
            event: keyEvent,
            state: state
        ) {
            return executeSharedShortcut(shared)
        }
        if !state.isEditingTextInput, !state.hasConversationDraft,
           keyEvent.normalizedCharacter == "i", keyEvent.modifiers == [.command] {
            coordinator.toggleFocusedCardPreview()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func sendEvent(_ event: NSEvent) {
        if isVisible, event.type == .keyDown {
            let keyEvent = WorkspaceKeyEvent(event: event)
            let state = keyState
            if !state.hasMarkedText, keyEvent.modifiers.isEmpty {
                if keyEvent.isEscape {
                    let escape = WorkspaceKeyDecision.decideEscape(surface: .hud, state: state)
                    if escape.consumesTransientOverlay, executeEscapeAction(escape) {
                        return
                    }
                }
                if let delta = WorkspaceKeyDecision.decideHUDNavigation(event: keyEvent, state: state) {
                    coordinator.stepHUDFocus(delta: delta)
                    return
                }
                if let returnAction = WorkspaceKeyDecision.decideHUDReturn(event: keyEvent, state: state) {
                    switch returnAction {
                    case .confirmPendingDelete:
                        Task { @MainActor [weak self] in
                            await self?.coordinator.confirmPendingDelete()
                        }
                        return
                    case .copyFocusedClipWithContext:
                        if let focused = coordinator.hudFocusedCard ?? coordinator.inspectedCard {
                            coordinator.copyClipWithContext(for: focused)
                            return
                        }
                    }
                }
                if !state.isEditingTextInput,
                   !state.hasConversationDraft,
                   !state.hasPlacePicker,
                   keyEvent.isSpace,
                   !keyEvent.isARepeat {
                    coordinator.toggleFocusedCardCheck()
                    return
                }
            }
        }
        super.sendEvent(event)
    }

    private var isEditingTextInput: Bool {
        WorkspaceKeyInput.isEditingTextInput(responder: firstResponder)
    }

    private var keyState: WorkspaceKeyState {
        WorkspaceKeyState(
            hasMarkedText: WorkspaceKeyInput.hasMarkedTextInput(responder: firstResponder),
            isEditingTextInput: isEditingTextInput,
            hasPlacePicker: coordinator.placePicker != nil || focusModel.isShowingCreatePlace,
            hasPendingDeleteConfirmation: coordinator.pendingDeleteConfirmation != nil,
            hasConversationDraft: coordinator.conversationDraft != nil,
            isLaunchingConversation: coordinator.isLaunchingConversation,
            prefersDirectDraftAction: coordinator.effectiveConversationHost.prefersDirectDraftAction,
            hasInspectedCard: coordinator.inspectedCardID != nil,
            canLaunchFromHUD: !coordinator.checkedCardIDs.isEmpty || coordinator.hasActiveHandoffConversation,
            hasSearchText: coordinator.isHUDSearching,
            isEditingInspectorMetadata: focusModel.isEditingInspectorMetadata,
            hasFocusedCard: (coordinator.hudFocusedCard ?? coordinator.inspectedCard) != nil
        )
    }

    @discardableResult
    private func executeEscapeAction(_ action: WorkspaceEscapeAction) -> Bool {
        switch action {
        case .closePlacePicker:
            resignTextInputIfNeeded()
            if focusModel.isShowingCreatePlace {
                focusModel.isShowingCreatePlace = false
            }
            if coordinator.placePicker != nil {
                coordinator.closePlacePicker()
            }
            return true
        case .cancelDeleteConfirmation:
            coordinator.cancelDeleteConfirmation()
            return true
        case .dismissConversationDraft:
            resignTextInputIfNeeded()
            coordinator.dismissConversationDraft()
            return true
        case .blockWhileLaunchingDraft:
            return true
        case .clearSearchText:
            coordinator.applyFilter(.searchHUD(""))
            return true
        case .closeCardPreview:
            resignTextInputIfNeeded()
            coordinator.closeCardPreview()
            return true
        case .passThroughForMarkedText, .closeHUDPanel, .closeCompareBench, .resignTextInput, .unhandled:
            return false
        }
    }

    private func executeSharedShortcut(_ shortcut: WorkspaceSharedShortcut) -> Bool {
        switch shortcut {
        case .consumeNoOp:
            return true
        case .openRewindPalette:
            focusSearchField(selectAll: true)
            return true
        case .openSource:
            if let card = coordinator.hudFocusedCard ?? coordinator.inspectedCard {
                coordinator.performSourceAction(for: card)
            }
            return true
        case .openPlacePicker:
            resignTextInputIfNeeded()
            focusModel.isShowingCreatePlace = false
            coordinator.openPlacePicker()
            return true
        case .submitConversationDraft(let command):
            commitDraftEditorIfPresent()
            resignTextInputIfNeeded()
            onCommand(command)
            return true
        case .launchConversation:
            onCommand(.launchConversation)
            return true
        case .requestDelete(let immediate):
            Task { @MainActor [weak self] in
                await self?.coordinator.requestDeleteTargetCards(bypassConfirmation: immediate)
            }
            return true
        case .archive:
            Task { @MainActor [weak self] in
                await self?.coordinator.archiveTargetCards()
            }
            return true
        case .confirmPendingDelete:
            Task { @MainActor [weak self] in
                await self?.coordinator.confirmPendingDelete()
            }
            return true
        }
    }

    @objc private func handleApplicationDidHide(_ notification: Notification) {
        releaseContent()
        focusModel.isShowingCreatePlace = false
        focusModel.isEditingInspectorMetadata = false
        coordinator.dismissTransientHUDState()
    }

    private func prepareContent() {
        coordinator.hydrateLibraryCacheIfNeeded()
        guard rootView == nil else { return }
        let root = QuickPeekHUDRootView(
            coordinator: coordinator,
            shortcuts: shortcuts,
            updater: updater,
            focusModel: focusModel,
            onClose: { [weak self] in self?.orderOut(nil) },
            onCommand: onCommand,
            onResignTextInput: { [weak self] in self?.resignTextInputIfNeeded() },
            onRequestKeyFocus: { [weak self] in self?.makeKey() }
        )
        frosted.pin(root)
        rootView = root
        frosted.layoutSubtreeIfNeeded()
        recalculateKeyViewLoop()
    }

    public func focusSearchField(selectAll: Bool = false) {
        guard coordinator.conversationDraft == nil,
              coordinator.placePicker == nil,
              !focusModel.isShowingCreatePlace else {
            return
        }
        prepareContent()
        guard let search = rootView?.search, search.window === self else { return }
        if makeFirstResponder(search), selectAll {
            search.currentEditor()?.selectAll(nil)
        }
    }

    private func resignTextInputIfNeeded() {
        WorkspaceKeyInput.resignTextInputIfNeeded(in: self)
    }

    private func resignContentFirstResponderIfNeeded() {
        WorkspaceKeyInput.resignContentFirstResponderIfNeeded(in: self, contentRoot: rootView)
    }

    private func releaseContent() {
        guard let root = rootView else { return }
        root.stopObserving()
        resignContentFirstResponderIfNeeded()
        rootView = nil
        root.removeFromSuperview()
    }

    public func position(relativeTo anchorFrame: NSRect?) {
        let targetWidth = Self.defaultSize.width
        let targetHeight = Self.defaultSize.height
        let mouseLocation = NSEvent.mouseLocation
        let screen: NSScreen? = {
            if let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
                return mouseScreen
            }
            if let anchor = anchorFrame {
                let mid = NSPoint(x: anchor.midX, y: anchor.midY)
                if let anchorScreen = NSScreen.screens.first(where: { $0.frame.contains(mid) || $0.frame.intersects(anchor) }) {
                    return anchorScreen
                }
            }
            return NSScreen.main ?? NSScreen.screens.first
        }()
        guard let screen else { return }
        let visible = screen.visibleFrame
        let bounds = visible.insetBy(dx: 12, dy: 12)
        let width = min(targetWidth, max(Self.minimumSize.width, bounds.width))
        let height = min(targetHeight, max(Self.minimumSize.height, bounds.height))

        let x = min(max(visible.midX - width / 2, bounds.minX), max(bounds.minX, bounds.maxX - width))
        let topMargin = max(36, (visible.height - height) * 0.28)
        let preferredY = visible.maxY - height - topMargin
        let y = min(max(preferredY, bounds.minY), max(bounds.minY, bounds.maxY - height))

        setFrame(
            NSRect(x: round(x), y: round(y), width: round(width), height: round(height)),
            display: isVisible
        )
    }

    public func presentNonActivating(anchorFrame: NSRect? = nil) {
        coordinator.hydrateLibraryCacheIfNeeded()
        if !isVisible {
            position(relativeTo: anchorFrame)
        }
        orderFrontRegardless()
    }

    public func presentAndFocus(anchorFrame: NSRect? = nil) {
        coordinator.hydrateLibraryCacheIfNeeded()
        if !isVisible {
            position(relativeTo: anchorFrame)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        focusSearchField(selectAll: false)
    }

    public func focusDraftEditorIfPresent() {
        prepareContent()
        frosted.layoutSubtreeIfNeeded()
        WorkspaceKeyInput.focusDraftTextView(in: self, container: frosted)
    }

    public func commitDraftEditorIfPresent() {
        WorkspaceKeyInput.commitDraftTextViewIfMarked(in: frosted, coordinator: coordinator)
    }

    public func toggle(anchorFrame: NSRect? = nil) {
        if isVisible {
            orderOut(nil)
        } else {
            presentAndFocus(anchorFrame: anchorFrame)
        }
    }
}

@MainActor
public final class QuickPeekHUDRootView: NSView {
    public var coordinator: AppCoordinator
    public var shortcuts: AppShortcuts
    public var updater: AppUpdater?
    var focusModel: QuickPeekHUDFocusModel
    public let onClose: @MainActor () -> Void
    public let onCommand: @MainActor (AppCommand) -> Void
    private let onResignTextInput: @MainActor () -> Void
    private let onRequestKeyFocus: @MainActor () -> Void


    public convenience init(
        coordinator: AppCoordinator,
        shortcuts: AppShortcuts,
        updater: AppUpdater? = nil,
        onClose: @escaping @MainActor () -> Void,
        onCommand: @escaping @MainActor (AppCommand) -> Void,
        onResignTextInput: @escaping @MainActor () -> Void = {},
        onRequestKeyFocus: @escaping @MainActor () -> Void = {}
    ) {
        self.init(
            coordinator: coordinator,
            shortcuts: shortcuts,
            updater: updater,
            focusModel: QuickPeekHUDFocusModel(),
            onClose: onClose,
            onCommand: onCommand,
            onResignTextInput: onResignTextInput,
            onRequestKeyFocus: onRequestKeyFocus
        )
    }

    init(
        coordinator: AppCoordinator,
        shortcuts: AppShortcuts,
        updater: AppUpdater? = nil,
        focusModel: QuickPeekHUDFocusModel,
        onClose: @escaping @MainActor () -> Void,
        onCommand: @escaping @MainActor (AppCommand) -> Void,
        onResignTextInput: @escaping @MainActor () -> Void = {},
        onRequestKeyFocus: @escaping @MainActor () -> Void = {}
    ) {
        self.coordinator = coordinator
        self.shortcuts = shortcuts
        self.updater = updater
        self.focusModel = focusModel
        self.onClose = onClose
        self.onCommand = onCommand
        self.onResignTextInput = onResignTextInput
        self.onRequestKeyFocus = onRequestKeyFocus
        super.init(frame: NSRect(origin: .zero, size: QuickPeekHUDPanel.defaultSize))
        identified(AXID.HUD.root, role: .group)
        column.edgeInsets = .init(top: 10, left: 0, bottom: 0, right: 0)
        pin(column, inset: 12)
        search.change = { coordinator.applyFilter(.searchHUD($0)) }
        observation.start()
    }

    func stopObserving() { observation.stop() }

    private var lang: AppLanguage {
        coordinator.language
    }

    private var activeInspectorCard: RewindCard? {
        coordinator.inspectedCard ?? coordinator.hudFocusedCard
    }

    private func requestDeleteCards(ids: [String], bypassConfirmation: Bool) {
        if !bypassConfirmation {
            onResignTextInput()
        }
        Task { @MainActor in
            await coordinator.requestDeleteCards(ids: ids, bypassConfirmation: bypassConfirmation)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private typealias ID = AXID.HUD
    private let column = NSStackView.column(spacing: 6)
    fileprivate let search = RewindField()
    private struct ControlsInput: Equatable {
        let language: AppLanguage
        let section: HUDSection
        let places: [PlaceRecord]
        let recordsRevision: UInt64
        let creating, searching: Bool
        let resultCount: Int
    }
    private var toolbarView: (language: AppLanguage, hint: String, help: String, view: NSView)?
    private var lastControls: ControlsInput?
    private var statusButtons: (language: AppLanguage, filter: StatusFilter, view: NSView)?
    private let searchRow = NSStackView.row()
    private let sections = HUDSectionBar()
    private let left = NSStackView.column(spacing: 5)
    private let right = RewindView()
    private let cardViewport = LibraryVirtualizedScrollView<String, RewindCard>(estimate: 112, spacing: 6, inset: 2)
    private let recordViewport = LibraryVirtualizedScrollView<String, SnippetRecord>(estimate: 98, spacing: 6, inset: 2)
    private var previousCards: [RewindCard]?
    private var previousRecords: [SnippetRecord]?
    private struct FooterInput: Equatable {
        let language: AppLanguage
        let host: ConversationHost
        let action: String
        let checked: Int
        let actionable, locked, launching, mutating, active, archive, unarchived, unconfirmed: Bool
        let pending: PendingDeleteConfirmation?
    }
    private var lastFooter: FooterInput?
    private var footerViews: [NSView] = []
    private var listLanguage: AppLanguage?
    private var listPlaces: [PlaceRecord] = []
    private let list = NSStackView.column(spacing: 6)
    private lazy var scroll = NSScrollView.scrolling(list.padded(2))
    private lazy var panes = NSStackView.panes([left.sized(width: 300), right])
    private var inspector: HUDCardInspectorView?
    private var picker: HUDPlacePickerView?
    private var create: HUDQuickCreatePlaceView?
    private var editor: HUDConversationDraftView?
    private var focusedID: String?
    private var detailID: String?
    private lazy var observation = ViewObservation { [weak self] in self?.render() }

    private func render() {
        let c = coordinator
        let count: Int
        if c.isHUDSearching || c.hudSection == .hot || c.hudSection == .allHistory {
            count = c.filteredCards.count
        } else if c.hudSection == .map {
            count = c.activePlaces.count
        } else {
            count = c.browseRecords.count
        }
        setAccessibilityValue(AXID.SemanticValue.hudRoot(section: c.hudSection, filter: c.statusFilter,
            selectedCount: c.checkedCardIDs.count, host: c.effectiveConversationHost, cardCount: count))
        var rows: [NSView] = [toolbar()]
        if let updater, case .readyToInstall(let staged) = updater.state {
            rows.append(NSStackView.row([
                RewindUI.symbol("arrow.down.circle.fill"),
                RewindUI.label(AppStrings.updateReadyHUDTitle(version: staged.candidate.version, in: lang)),
                NSView.spring(), RewindButton(AppStrings.restartToUpdateShortButton(in: lang),
                    id: ID.restartToUpdate, role: .secondary) { Task { await updater.installReadyUpdateAndRelaunch() } }
            ]).surface(.controlAccentColor, opacity: 0.14, inset: 5))
        }
        if let message = c.bannerMessage {
            let color: NSColor = c.isErrorBanner ? .systemOrange : .systemGreen
            rows.append(NSStackView.row([
                RewindUI.symbol(c.isErrorBanner ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", color: color),
                RewindUI.label(message, lines: 2), NSView.spring(),
                RewindUI.icon("xmark", AppStrings.dismissBannerLabel(in: lang), ID.bannerDismiss) { c.dismissBanner() }
            ]).surface(color, opacity: 0.13, inset: 5))
        }
        if let draft = c.conversationDraft {
            let view = editor ?? HUDConversationDraftView()
            editor = view
            view.update(coordinator: c, draft: draft, language: lang, onCommand: onCommand)
            rows.append(view)
        } else {
            editor = nil
            rows += controls()
            if !c.isHUDSearching && c.hudSection == .map {
                let map = HUDPlaceMapView()
                map.update(coordinator: c, language: lang)
                rows.append(map)
            } else {
                updateList()
                updateInspector()
                rows.append(panes)
            }
            rows += footer()
        }
        column.display(rows)
        if let id = activeInspectorCard?.id {
            if detailID != id {
                detailID = id
                DispatchQueue.main.async { [weak self] in
                    guard let self, detailID == id else { return }
                    coordinator.ensureHUDCardDetailLoaded(id: id)
                }
            }
        } else { detailID = nil }
    }

    private func toolbar() -> NSView {
        let command = onCommand
        let hint = shortcuts.hint(for: .captureSelection)
        let help = shortcuts.instruction(for: .captureSelection)
        if LibraryRendering.windowed, let cached = toolbarView,
           cached.language == lang, cached.hint == hint, cached.help == help { return cached.view }
        let title = ShortcutAction.captureSelection.title(in: lang)
        let capture = RewindButton(title + "  " + hint, id: ID.capture,
                                   role: .secondary, symbol: "plus.viewfinder", help: help) {
            command(.captureSelection)
        }
        capture.setAccessibilityLabel(title)
        let row = NSStackView.row([
            RewindUI.symbol("clock.arrow.circlepath"), RewindUI.label("Coding Rewind", size: 13.5, weight: .semibold),
            NSView.spring(), capture,
            RewindUI.icon("arrow.clockwise", AppStrings.syncNow(in: lang), ID.refresh,
                          help: AppStrings.syncNowHelp(in: lang)) { command(.refreshHotStream) },
            RewindUI.icon("gearshape", AppStrings.settingsLabel(in: lang), ID.settings,
                          help: AppStrings.settingsShortcutHelp(in: lang)) { command(.openSettings) },
            RewindUI.icon("xmark", AppStrings.closeHUDLabel(in: lang), ID.close,
                          help: AppStrings.closeHUDHelp(in: lang), action: onClose)
        ], spacing: 9)
        toolbarView = (lang, hint, help, row)
        return row
    }

    private func controls() -> [NSView] {
        let c = coordinator
        let model = focusModel
        let input = ControlsInput(language: lang, section: c.hudSection, places: c.places,
            recordsRevision: c.libraryRecordsProjectionRevision, creating: model.isShowingCreatePlace, searching: c.isHUDSearching,
            resultCount: c.isHUDSearching ? c.filteredCards.count : 0)
        search.reflect(c.searchText)
        if !LibraryRendering.windowed || input != lastControls {
            lastControls = input
            search.configure(AppStrings.paletteSearchPlaceholder(in: lang), id: ID.search,
                             label: AppStrings.searchAccessibilityLabel(in: lang))
            search.font = .systemFont(ofSize: 13)
            var tools: [NSView] = [RewindUI.symbol("magnifyingglass"), search]
            if c.isHUDSearching {
                tools.append(RewindUI.caption(AppStrings.paletteSearchAllHistoryBadge(count: c.filteredCards.count, in: lang)))
                tools.append(RewindUI.icon("xmark.circle.fill", AppStrings.paletteSearchClearLabel(in: lang),
                                           ID.searchClear) { c.applyFilter(.searchHUD("")) })
            } else { tools.append(RewindUI.caption("⌘K")) }
            searchRow.display(tools)
            sections.update(coordinator: c, language: lang, isCreatingPlace: model.isShowingCreatePlace) { [onRequestKeyFocus] in
                c.closePlacePicker()
                model.isShowingCreatePlace.toggle()
                if model.isShowingCreatePlace { onRequestKeyFocus() }
            }
        }
        var rows: [NSView] = [searchRow, sections]
        if model.isShowingCreatePlace {
            let form = create ?? HUDQuickCreatePlaceView()
            create = form
            form.update(coordinator: c, language: lang) { model.isShowingCreatePlace = false }
            rows.append(form)
        } else { create = nil }
        if c.placePicker != nil {
            let form = picker ?? HUDPlacePickerView()
            picker = form
            form.update(coordinator: c, language: lang)
            rows.append(form)
        } else { picker = nil }
        return rows
    }

    private func updateList() {
        let c = coordinator
        var headers: [NSView] = []
        let target: String?
        var focused: NSView?
        let windowed = LibraryRendering.windowed
        let reset = listLanguage != lang || listPlaces != c.places
        listLanguage = lang
        listPlaces = c.places
        _ = c.lockedConversationCardIDs.count
        _ = c.isMutatingCards
        _ = c.pendingDeleteConfirmation
        _ = c.inspectedCardID
        if !windowed {
            previousCards = nil
            previousRecords = nil
        }
        list.clearRows()
        if c.isHUDSearching || c.hudSection == .hot || c.hudSection == .allHistory {
            if windowed, let cached = statusButtons, cached.language == lang, cached.filter == c.statusFilter {
                headers.append(cached.view)
            } else {
                let filters = NSStackView.row()
                for filter in StatusFilter.allCases {
                    let button = RewindButton(filter.label(in: lang), id: ID.filter(filter)) { c.applyFilter(.status(filter)) }
                    button.select(c.statusFilter == filter)
                    button.contentTintColor = c.statusFilter == filter ? .controlAccentColor : .secondaryLabelColor
                    filters.addArrangedSubview(button)
                }
                filters.addArrangedSubview(NSView.spring())
                headers.append(filters)
                statusButtons = (lang, c.statusFilter, filters)
            }
            target = activeInspectorCard?.id
            let cards = c.filteredCards
            if windowed && !cards.isEmpty {
                let changed = reset || cardViewport.superview == nil
                    || !LibraryRendering.sameItems(previousCards, cards, by: LibraryRendering.sameValue)
                if changed {
                    cardViewport.setItems(cards, key: \.id, reset: reset || previousCards == nil,
                                          sameValue: LibraryRendering.sameValue) { [weak self] card in
                        guard let self else { return NSView() }
                        return self.cardRow(card, isFocused: card.id == self.activeInspectorCard?.id)
                    }
                    previousCards = cards
                    previousRecords = nil
                }
                cardViewport.updateInteractionState { view, _ in
                    (view as? ClipSurface)?.updateInteractionState?(target)
                }
                left.display(headers + [cardViewport])
                if let target, changed || focusedID != target { cardViewport.scrollToSlot(target) }
                focusedID = target
                return
            }
            if c.filteredCards.isEmpty { list.appendRow(emptyState()) }
            for card in c.filteredCards {
                let row = cardRow(card, isFocused: card.id == target)
                list.appendRow(row)
                if card.id == target { focused = row }
            }
        } else {
            if case .place(let ref) = c.hudSection {
                headers.append(NSStackView.row([
                    RewindButton(AppStrings.backToMapButton(in: lang), id: ID.placeBack) { c.chooseHUDSection(.map) },
                    RewindUI.label(c.placeTitle(for: ref), weight: .semibold), RewindUI.caption("#" + ref.tag)
                ]))
            }
            target = c.placeTargetID
            let records = c.browseRecords
            if windowed && !records.isEmpty {
                let changed = reset || recordViewport.superview == nil
                    || !LibraryRendering.sameItems(previousRecords, records, by: LibraryRendering.sameValue)
                if changed {
                    recordViewport.setItems(records, key: \.id, reset: reset || previousRecords == nil,
                                            sameValue: LibraryRendering.sameValue) { record in
                        let row = HUDRecordRowView()
                        row.update(record: record, isFocused: record.id == c.placeTargetID, placeTitle: c.placeTitle(for:),
                                   language: c.language, onFocus: { c.focusHUDCard(id: record.id) },
                                   onRemovePlace: { ref in Task { await c.removePlace(ref, from: record.id) } })
                        return row
                    }
                    previousRecords = records
                    previousCards = nil
                }
                recordViewport.updateInteractionState { view, record in
                    let selected = record.id == target
                    guard view.isAccessibilitySelected() != selected else { return }
                    view.setAccessibilitySelected(selected)
                    let box = view.subviews.first as? NSBox
                    box?.fillColor = selected ? .controlAccentColor.withAlphaComponent(0.1) : .controlBackgroundColor
                    box?.borderColor = selected ? .controlAccentColor : .controlBackgroundColor.withAlphaComponent(0.1)
                }
                left.display(headers + [recordViewport])
                if let target, changed || focusedID != target { recordViewport.scrollToSlot(target) }
                focusedID = target
                return
            }
            if c.browseRecords.isEmpty { list.appendRow(RewindUI.label(AppStrings.browseEmpty(c.hudSection, in: lang), lines: 0)) }
            for record in c.browseRecords {
                let row = HUDRecordRowView()
                row.update(record: record, isFocused: record.id == target, placeTitle: c.placeTitle(for:), language: lang,
                           onFocus: { c.focusHUDCard(id: record.id) },
                           onRemovePlace: { ref in Task { await c.removePlace(ref, from: record.id) } })
                list.appendRow(row)
                if record.id == target { focused = row }
            }
        }
        previousCards = nil
        previousRecords = nil
        left.display(headers + [scroll])
        if focusedID != target, let focused {
            DispatchQueue.main.async { [weak focused] in
                guard let focused else { return }
                focused.window?.layoutIfNeeded()
                focused.scrollToVisible(focused.bounds)
            }
        }
        focusedID = target
    }

    private func emptyState() -> NSView {
        let c = coordinator
        let empty = c.cards.isEmpty && (c.libraryRecords ?? []).isEmpty
        let buttons = NSStackView.row([
            RewindButton(AppStrings.settingsShortcutHelp(in: lang), id: ID.emptySettings, role: .secondary) {
                [onCommand] in onCommand(.openSettings)
            }
        ])
        if !empty {
            buttons.addArrangedSubview(RewindButton(AppStrings.clearFiltersButton(in: lang), id: ID.emptyClearFilters) {
                c.applyFilter(.clearHUD)
            })
        }
        buttons.addArrangedSubview(NSView.spring())
        return NSStackView.column([
            NSStackView.row([RewindUI.symbol("sparkles.rectangle.stack"),
                RewindUI.label(AppStrings.emptyStateHeading(isAllCardsEmpty: empty, in: lang), weight: .semibold, lines: 0)]),
            RewindUI.label("• " + shortcuts.instruction(for: .captureSelection), lines: 0),
            RewindUI.label(AppStrings.emptyBulletToggleAndLaunch(toggleInstruction: shortcuts.instruction(for: .toggleHUD), in: lang), lines: 0),
            RewindUI.label(AppStrings.emptyBulletMemosAndOffline(in: lang), lines: 0), buttons
        ]).surface(inset: 12)
    }

    private func updateInspector() {
        guard let card = activeInspectorCard else {
            inspector = nil
            right.install(NSStackView.column([NSView.spring(), RewindUI.symbol("text.magnifyingglass", size: 24),
                RewindUI.label(AppStrings.paletteEmptyInspectorText(in: lang), color: .secondaryLabelColor, lines: 0),
                NSView.spring()]).surface())
            return
        }
        let c = coordinator
        let view = inspector ?? HUDCardInspectorView()
        if inspector == nil { right.install(view); inspector = view }
        view.update(card: card, detailState: c.cardDetailState(for: card.id), language: lang,
                    isLocked: c.isCardLocked(card.id), showsCloseButton: c.inspectedCardID != nil,
                    placeTitle: c.placeTitle(for:), actions: HUDCardInspectorActions(
            host: .live(coordinator: c),
            copyText: { c.copyClipText(card.verbatimText) },
            sourceAction: { c.performSourceAction(for: card) },
            exportOriginal: { Task { await c.exportOriginal(clipID: card.id) } },
            retry: { c.reloadCardDetail(id: card.id) },
            close: { c.closeCardPreview() },
            updateMetadata: { patch in Task { _ = await c.updateSnippetMetadata(id: card.id, patch: patch) } },
            editingMetadataChanged: { [focusModel, onRequestKeyFocus, onResignTextInput] editing in
                guard focusModel.isEditingInspectorMetadata != editing else { return }
                focusModel.isEditingInspectorMetadata = editing
                if editing { onRequestKeyFocus() } else { onResignTextInput() }
            }))
    }

    private func footer() -> [NSView] {
        let c = coordinator
        let host = c.effectiveConversationHost
        let ids = c.checkedActionableCardIDs
        let input = FooterInput(language: lang, host: host, action: c.conversationActionTitle,
            checked: c.checkedCardIDs.count, actionable: !ids.isEmpty, locked: ids.contains(where: c.isCardLocked),
            launching: c.isLaunchingConversation, mutating: c.isMutatingCards, active: c.activeConversationHost != nil,
            archive: c.markSynthesizedOnLaunch, unarchived: c.canEndUnarchivedConversation,
            unconfirmed: c.canEndUnconfirmedConversation, pending: c.pendingDeleteConfirmation)
        if LibraryRendering.windowed && lastFooter == input { return footerViews }
        lastFooter = input
        var rows: [NSView] = []
        if c.canEndUnarchivedConversation {
            rows.append(RewindButton(AppStrings.keepClipsSkipArchiveButton(in: lang), id: ID.handoffSkipArchive,
                                     role: .secondary) { c.endUnarchivedConversation() })
        }
        if c.canEndUnconfirmedConversation {
            rows.append(RewindButton(AppStrings.clearUnconfirmedButton(hostName: host.displayName, in: lang),
                                     id: ID.handoffClearUnconfirmed, role: .secondary) { c.endUnconfirmedConversation() })
        }
        if let pending = c.pendingDeleteConfirmation {
            let message = AppStrings.deleteConfirmationMessage(count: pending.cardIDs.count,
                                                                allOfflinePending: pending.allOfflinePending, in: lang)
            rows.append(RewindUI.deleteBar(message, coordinator: c, bar: ID.confirmDeleteBar,
                                           cancel: ID.confirmDeleteCancel, confirm: ID.confirmDeleteConfirm))
        }
        let count = c.checkedCardIDs.count
        let toggle = RewindToggle(AppStrings.archiveOnLaunchTitle(for: host, in: lang), c.markSynthesizedOnLaunch,
                                  id: ID.archiveOnLaunch) { c.setArchiveOnLaunch($0) }
            .enabled(!c.isLaunchingConversation)
        toggle.setAccessibilityHelp(AppStrings.archiveOnLaunchHelp(for: host, in: lang))
        let row = NSStackView.row([RewindUI.caption(AppStrings.selectedCountText(count: count, in: lang)), toggle])
        if !ids.isEmpty {
            let enabled = !c.isMutatingCards && !ids.contains(where: c.isCardLocked)
            row.addArrangedSubview(RewindButton(AppStrings.archiveSelectedShortButton(in: lang), id: ID.archiveSelected,
                role: .secondary, help: AppStrings.archiveSelectedHelp(in: lang)) {
                    Task { await c.archiveCards(ids: c.checkedActionableCardIDs) }
                }.enabled(enabled))
            row.addArrangedSubview(RewindButton(AppStrings.deleteSelectedShortButton(in: lang), id: ID.deleteSelected,
                role: .secondary, help: AppStrings.deleteSelectedHelp(in: lang)) { [weak self] in
                    self?.requestDeleteCards(ids: c.checkedActionableCardIDs, bypassConfirmation: isOptionKeyHeld())
                }.enabled(enabled))
        }
        row.addArrangedSubview(NSView.spring())
        row.addArrangedSubview(RewindPicker(ConversationHost.allCases, selected: host, id: ID.conversationHost,
            label: AppStrings.conversationHostLabel(in: lang), title: { $0.displayName }) {
                c.selectConversationDraftHost($0)
            }.enabled(!c.isLaunchingConversation && c.activeConversationHost == nil))
        let enabled = count > 0 && !c.isLaunchingConversation
        let launch = RewindButton(c.conversationActionTitle + "  ⌘↵", id: ID.launch, role: .primary) {
            [onCommand] in onCommand(.launchConversation)
        }
        launch.setAccessibilityLabel(c.conversationActionTitle)
        launch.setAccessibilityValue(AXID.SemanticValue.hudLaunch(enabled: enabled, selectedCount: count, host: host))
        row.addArrangedSubview(launch.enabled(enabled))
        rows += [RewindUI.divider(), row, RewindUI.caption(AppStrings.paletteShortcutBarHint(in: lang)).identified(ID.shortcutBar)]
        footerViews = rows
        return rows
    }

    private func cardRow(_ card: RewindCard, isFocused: Bool) -> NSView {
        let coordinator = self.coordinator
        return HUDCardRowView(
            card: card,
            coordinator: coordinator,
            isFocused: isFocused,
            language: lang,
            actions: HUDCardRowActions(
                host: .live(coordinator: coordinator),
                placeTitle: coordinator.placeTitle(for:),
                removePlace: { ref in
                    Task { @MainActor in await coordinator.removePlace(ref, from: card.id) }
                },
                focusCard: {
                    coordinator.focusHUDCard(id: card.id)
                },
                toggleSelect: {
                    coordinator.toggleHUDSelection(for: card.id)
                },
                togglePreview: { [weak self] in
                    coordinator.toggleCardPreview(id: card.id)
                    self?.observation.refresh()
                },
                copyText: { coordinator.copyClipText(card.verbatimText) },
                sourceAction: { coordinator.performSourceAction(for: card) },
                archive: {
                    Task { @MainActor in
                        await coordinator.archiveCards(ids: [card.id])
                    }
                },
                delete: { [weak self] bypass in
                    self?.requestDeleteCards(ids: [card.id], bypassConfirmation: bypass)
                }
            )
        ).makeView()
    }
}

@MainActor
private struct HUDCardRowActions {
    let host: ClipHostActions
    let placeTitle: (PlaceRef) -> String
    let removePlace: @MainActor (PlaceRef) -> Void
    let focusCard: @MainActor () -> Void
    let toggleSelect: @MainActor () -> Void
    let togglePreview: @MainActor () -> Void
    let copyText: @MainActor () -> Void
    let sourceAction: @MainActor () -> Void
    let archive: @MainActor () -> Void
    let delete: @MainActor (Bool) -> Void
}

@MainActor
private struct HUDCardRowView {
    let card: RewindCard
    let coordinator: AppCoordinator
    let isFocused: Bool
    let language: AppLanguage
    let actions: HUDCardRowActions

    func makeView() -> NSView {
        typealias ID = AXID.HUD
        let toggle = RewindButton("", action: actions.toggleSelect)
        toggle.imagePosition = .imageOnly
        let windowed = LibraryRendering.windowed
        var header: [NSView] = [toggle, RewindUI.symbol("circle.fill", size: 5, color: card.status == .ready ? .systemGreen : .systemOrange),
                                      RewindUI.caption("#" + card.sourcePlatform)]
        if card.isOfflinePending { header.append(RewindUI.label(AppStrings.pendingSyncBadge(in: language), size: 9, color: .systemOrange)) }
        header.append(NSView.spring())
        let preview = RewindButton(AppStrings.contextPreviewButton(in: language), id: ID.cardPreview(card.id),
                                   action: actions.togglePreview)
        header.append(preview)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let previewItem = RewindMenuItem("", action: actions.togglePreview)
        menu.addItem(previewItem)
        menu.addItem(RewindMenuItem(AppStrings.copyClipTextMenu(in: language), action: actions.copyText))
        if let locator = card.sourceLocator {
            let title = AppStrings.sourceActionButton(for: locator, in: language)
            header.append(RewindButton(title, id: ID.cardSource(card.id), action: actions.sourceAction))
            menu.addItem(RewindMenuItem(title, action: actions.sourceAction))
            if case .antigravitySession = locator {
                menu.addItem(RewindMenuItem(AppStrings.wakeAntigravityButton(in: language), action: actions.host.wakeAntigravity))
            } else if case .dshSession(let sessionID) = locator {
                menu.addItem(RewindMenuItem(AppStrings.copySessionIDButton(in: language)) { actions.host.copySessionID(sessionID) })
                menu.addItem(RewindMenuItem(AppStrings.wakeDSHButton(in: language), action: actions.host.wakeDSH))
            }
        }
        let archiveTitle = AppStrings.archiveClipLabel(in: language)
        let archive = RewindUI.icon("archivebox", archiveTitle, ID.cardArchive(card.id),
                                    help: AppStrings.archiveClipHelp(in: language), action: actions.archive)
        let delete = RewindUI.icon("trash", AppStrings.deleteClipLabel(in: language), ID.cardDelete(card.id),
                                   help: AppStrings.deleteClipHelp(in: language)) { actions.delete(isOptionKeyHeld()) }
        header.append(archive)
        header.append(delete)
        let archiveItem = RewindMenuItem(archiveTitle, action: actions.archive)
        let deleteItem = RewindMenuItem(AppStrings.deleteClipMenuEllipsis(in: language)) { actions.delete(false) }
        menu.addItem(archiveItem)
        menu.addItem(.separator())
        menu.addItem(deleteItem)
        var lines = [SlotLines.row(header, spacing: 4, windowed: windowed)]
        if let title = card.title, !title.isEmpty { lines.append(RewindUI.label(title, size: 12.5, weight: .semibold)) }
        if !card.places.isEmpty && windowed {
            lines.append(SlotLines.chips(card.id, refs: card.places, namespace: .hud,
                                         title: actions.placeTitle, language: language, remove: actions.removePlace))
        } else if !card.places.isEmpty {
            let chips = HUDPlaceChipStrip()
            chips.update(snippetID: card.id, refs: card.places, namespace: .hud, title: actions.placeTitle,
                         language: language, onRemove: actions.removePlace)
            lines.append(chips)
        }
        let body = RewindUI.label(card.verbatimText, color: .secondaryLabelColor, lines: 2)
        if card.verbatimText.contains("```") { body.font = .monospacedSystemFont(ofSize: 11, weight: .regular) }
        lines.append(body)
        let view = ClipSurface(onPress: actions.focusCard).identified(ID.card(card.id), role: .group)
        view.menu = menu
        let box = view.installCard(SlotLines.column(lines, spacing: 4, windowed: windowed))
        if let tint = card.color?.tint { view.addStripe(tint) }

        var previous: (Bool, Bool, Bool, Bool, Bool)?
        view.updateInteractionState = { [weak view] target in
            guard let view else { return }
            let selection = coordinator.selection(for: card.id)
            let focused = target == card.id
            let checked = selection.checked
            let inspected = coordinator.inspectedCardID == card.id || focused
            let pending = selection.pendingDeletion
            let enabled = !selection.locked && !coordinator.isMutatingCards
            let next = (focused, checked, inspected, pending, enabled)
            if let previous, previous == next { return }
            if previous?.1 != checked {
                view.setAccessibilitySelected(checked)
                toggle.setAccessibilitySelected(checked)
                toggle.image = NSImage(systemSymbolName: checked ? "checkmark.square.fill" : "square", accessibilityDescription: nil)
            }
            if previous?.2 != inspected {
                preview.select(inspected)
                preview.contentTintColor = inspected ? .controlAccentColor : .secondaryLabelColor
                preview.setAccessibilityHelp(AppStrings.contextPreviewHelp(isInspected: inspected, in: language))
                previewItem.title = AppStrings.toggleContextMenu(isInspected: inspected, in: language)
            }
            archive.isEnabled = enabled
            delete.isEnabled = enabled
            archiveItem.isEnabled = enabled
            deleteItem.isEnabled = enabled
            let color: NSColor = pending ? .systemRed : checked || focused ? .controlAccentColor : .controlBackgroundColor
            box.fillColor = color.withAlphaComponent(pending || checked || focused ? 0.11 : 1)
            box.borderColor = color.withAlphaComponent(focused || pending ? 0.6 : 0.1)
            view.hover = { hovering in
                archive.alphaValue = hovering || focused || pending || checked ? 1 : 0.55
                delete.alphaValue = archive.alphaValue
                delete.contentTintColor = hovering || pending ? .systemRed : .secondaryLabelColor
            }
            view.hover?(view.hovering)
            previous = next
        }
        view.updateInteractionState?(isFocused ? card.id : nil)
        return view
    }
}

extension RewindUI {
    static func deleteBar(_ message: String, coordinator c: AppCoordinator,
                          bar: String, cancel: String, confirm: String) -> NSView {
        let button = RewindButton(AppStrings.confirmDeleteButton(in: c.language), id: confirm, role: .primary) {
            Task { await c.confirmPendingDelete() }
        }
        button.accent = .systemRed
        return NSStackView.row([
            symbol("exclamationmark.triangle.fill", color: .systemRed), label(message, lines: 0), NSView.spring(),
            RewindButton(AppStrings.cancelButton(in: c.language), id: cancel, role: .secondary) { c.cancelDeleteConfirmation() },
            button.enabled(!c.isMutatingCards)
        ]).surface(.systemRed, opacity: 0.10).identified(bar, role: .group)
    }
}

@MainActor
private func isOptionKeyHeld() -> Bool {
    if NSEvent.modifierFlags.contains(.option) {
        return true
    }
    guard let event = NSApp.currentEvent else { return false }
    switch event.type {
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
        return event.modifierFlags.contains(.option)
    default:
        return false
    }
}
