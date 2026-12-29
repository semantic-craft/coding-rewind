// SPDX-License-Identifier: MIT
// Non-activating frosted-glass floating NSPanel pattern adapted from p0deje/Maccy (MIT).

import AppKit
import CodingRewindCore
import KeyboardShortcuts
import Observation
import SwiftUI

@MainActor
@Observable
final class QuickPeekHUDFocusModel {
    var searchFocusToken: UInt64 = 0
    var isEditingInspectorMetadata: Bool = false
    var isShowingCreatePlace: Bool = false

    func requestSearchFocus() {
        searchFocusToken &+= 1
    }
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
    private var hostingView: NSHostingView<QuickPeekHUDRootView>?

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
        mountContentIfNeeded()
        super.orderFrontRegardless()
    }

    public override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place == .out {
            resignHostedFirstResponderIfNeeded()
            super.order(place, relativeTo: otherWin)
            unmountContentIfNeeded()
            focusModel.isShowingCreatePlace = false
            focusModel.isEditingInspectorMetadata = false
            coordinator.dismissTransientHUDState()
        } else {
            mountContentIfNeeded()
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
            coordinator.searchText = ""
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
        unmountContentIfNeeded()
        focusModel.isShowingCreatePlace = false
        focusModel.isEditingInspectorMetadata = false
        coordinator.dismissTransientHUDState()
    }

    private func mountContentIfNeeded() {
        coordinator.hydrateLibraryCacheIfNeeded()
        guard hostingView == nil else { return }
        let hosting = NSHostingView(
            rootView: QuickPeekHUDRootView(
                coordinator: coordinator,
                shortcuts: shortcuts,
                updater: updater,
                focusModel: focusModel,
                onClose: { [weak self] in self?.orderOut(nil) },
                onCommand: onCommand,
                onResignTextInput: { [weak self] in self?.resignTextInputIfNeeded() },
                onRequestKeyFocus: { [weak self] in self?.makeKey() }
            )
        )
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        frosted.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: frosted.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: frosted.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: frosted.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: frosted.bottomAnchor)
        ])
        hostingView = hosting
        frosted.layoutSubtreeIfNeeded()
        recalculateKeyViewLoop()
    }

    public func focusSearchField(selectAll: Bool = false) {
        guard coordinator.conversationDraft == nil,
              coordinator.placePicker == nil,
              !focusModel.isShowingCreatePlace else {
            return
        }
        mountContentIfNeeded()
        focusModel.requestSearchFocus()
        frosted.layoutSubtreeIfNeeded()
        _ = WorkspaceKeyInput.focusSearchTextField(in: self, container: frosted, selectAll: selectAll)
        let targetToken = focusModel.searchFocusToken
        DispatchQueue.main.async { [weak self, weak mountedHosting = hostingView] in
            guard let self,
                  let mountedHosting,
                  self.isVisible,
                  self.hostingView === mountedHosting,
                  self.focusModel.searchFocusToken == targetToken,
                  self.coordinator.conversationDraft == nil,
                  self.coordinator.placePicker == nil,
                  !self.focusModel.isShowingCreatePlace,
                  !self.focusModel.isEditingInspectorMetadata else {
                return
            }
            _ = WorkspaceKeyInput.focusSearchTextField(in: self, container: self.frosted, selectAll: selectAll)
        }
    }

    private func resignTextInputIfNeeded() {
        WorkspaceKeyInput.resignTextInputIfNeeded(in: self)
    }

    private func resignHostedFirstResponderIfNeeded() {
        WorkspaceKeyInput.resignHostedFirstResponderIfNeeded(in: self, hostingView: hostingView)
    }

    private func unmountContentIfNeeded() {
        guard let hosting = hostingView else { return }
        resignHostedFirstResponderIfNeeded()
        hostingView = nil
        hosting.removeFromSuperview()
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
        mountContentIfNeeded()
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
public struct QuickPeekHUDRootView: View {
    @Bindable public var coordinator: AppCoordinator
    @Bindable public var shortcuts: AppShortcuts
    public var updater: AppUpdater?
    @Bindable var focusModel: QuickPeekHUDFocusModel
    public let onClose: @MainActor () -> Void
    public let onCommand: @MainActor (AppCommand) -> Void
    private let onResignTextInput: @MainActor () -> Void
    private let onRequestKeyFocus: @MainActor () -> Void

    @FocusState private var isSearchFocused: Bool

    public init(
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
    }

    private var lang: AppLanguage {
        coordinator.language
    }

    private var activeInspectorCard: RewindCard? {
        coordinator.inspectedCard ?? coordinator.hudFocusedCard
    }

    private func requestDeleteCards(ids: [String], bypassConfirmation: Bool) {
        if !bypassConfirmation {
            isSearchFocused = false
            onResignTextInput()
        }
        Task { @MainActor in
            await coordinator.requestDeleteCards(ids: ids, bypassConfirmation: bypassConfirmation)
        }
    }

    public var body: some View {
        let captureTitle = ShortcutAction.captureSelection.title(in: lang)
        let visibleCardCount: Int = {
            if coordinator.isHUDSearching {
                return coordinator.filteredCards.count
            }
            switch coordinator.hudSection {
            case .allHistory, .hot: return coordinator.filteredCards.count
            case .unplaced, .place: return coordinator.browseRecords.count
            case .map: return coordinator.activePlaces.count
            }
        }()

        VStack(alignment: .leading, spacing: 8) {
            // Top bar
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.blue)
                Label("Coding Rewind", systemImage: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Button {
                    onCommand(.captureSelection)
                } label: {
                    HStack(spacing: 5) {
                        Label(captureTitle, systemImage: "plus.viewfinder")
                        Text(shortcuts.hint(for: .captureSelection))
                            .foregroundStyle(.secondary)
                    }
                }
                .rewindButtonRole(.secondary)
                .accessibilityLabel(captureTitle)
                .accessibilityIdentifier(AXID.HUD.capture)
                .help(shortcuts.instruction(for: .captureSelection))
                Button {
                    onCommand(.refreshHotStream)
                } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 22, height: 22)
                }
                .rewindButtonRole(.toolbar)
                .accessibilityLabel(AppStrings.syncNow(in: lang))
                .accessibilityIdentifier(AXID.HUD.refresh)
                .help(AppStrings.syncNowHelp(in: lang))
                Button {
                    onCommand(.openSettings)
                } label: {
                    Image(systemName: "gearshape").frame(width: 22, height: 22)
                }
                .rewindButtonRole(.toolbar)
                .accessibilityLabel(AppStrings.settingsLabel(in: lang))
                .accessibilityIdentifier(AXID.HUD.settings)
                .help(AppStrings.settingsShortcutHelp(in: lang))
                Button { onClose() } label: {
                    Image(systemName: "xmark").frame(width: 22, height: 22)
                }
                .keyboardShortcut(.cancelAction)
                .rewindButtonRole(.toolbar)
                .accessibilityLabel(AppStrings.closeHUDLabel(in: lang))
                .accessibilityIdentifier(AXID.HUD.close)
                .help(AppStrings.closeHUDHelp(in: lang))
            }

            if let updater, case .readyToInstall(let staged) = updater.state {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(AppStrings.updateReadyHUDTitle(version: staged.candidate.version, in: lang))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Button(AppStrings.restartToUpdateShortButton(in: lang)) {
                        Task { @MainActor in
                            await updater.installReadyUpdateAndRelaunch()
                        }
                    }
                    .rewindButtonRole(.secondary)
                    .controlSize(.small)
                    .accessibilityIdentifier(AXID.HUD.restartToUpdate)
                }
                .padding(7)
                .background(Color.accentColor.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }

            if let msg = coordinator.bannerMessage {
                HStack(spacing: 6) {
                    Image(systemName: coordinator.isErrorBanner ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(coordinator.isErrorBanner ? .orange : .green)
                    Text(msg).font(.system(size: 11)).lineLimit(2)
                    Spacer()
                    Button { coordinator.bannerMessage = nil } label: {
                        Image(systemName: "xmark")
                    }
                    .rewindButtonRole(.toolbar)
                    .accessibilityLabel(AppStrings.dismissBannerLabel(in: lang))
                    .accessibilityIdentifier(AXID.HUD.bannerDismiss)
                }
                .padding(7)
                .background((coordinator.isErrorBanner ? Color.orange : Color.green).opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }

            if let draft = coordinator.conversationDraft {
                Pass1Bridge(HUDConversationDraftView(), fill: true) {
                    $0.update(
                        coordinator: coordinator,
                        draft: draft,
                        language: lang,
                        onCommand: onCommand
                    )
                }
            } else {
                // Spotlight-style search bar
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    TextField(AppStrings.paletteSearchPlaceholder(in: lang), text: $coordinator.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($isSearchFocused)
                        .accessibilityLabel(AppStrings.searchAccessibilityLabel(in: lang))
                        .accessibilityIdentifier(AXID.HUD.search)
                    if coordinator.isHUDSearching {
                        Text(AppStrings.paletteSearchAllHistoryBadge(count: coordinator.filteredCards.count, in: lang))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Button {
                            coordinator.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .rewindButtonRole(.toolbar)
                        .focusEffectDisabled()
                        .accessibilityLabel(AppStrings.paletteSearchClearLabel(in: lang))
                        .accessibilityIdentifier(AXID.HUD.searchClear)
                    } else {
                        Text("⌘K")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary.opacity(0.75))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.06)))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 9))

                // Scope & active project chips + "+ 新建项目"
                Pass1Bridge(HUDSectionBar()) {
                    $0.update(
                        coordinator: coordinator,
                        language: lang,
                        isCreatingPlace: focusModel.isShowingCreatePlace,
                        onToggleCreatePlace: {
                            coordinator.closePlacePicker()
                            focusModel.isShowingCreatePlace.toggle()
                            if focusModel.isShowingCreatePlace {
                                onRequestKeyFocus()
                            }
                        }
                    )
                }

                if focusModel.isShowingCreatePlace {
                    Pass1Bridge(HUDQuickCreatePlaceView()) {
                        $0.update(
                            coordinator: coordinator,
                            language: lang,
                            onDismiss: {
                                focusModel.isShowingCreatePlace = false
                            }
                        )
                    }
                }

                if coordinator.placePicker != nil {
                    Pass1Bridge(HUDPlacePickerView()) {
                        $0.update(coordinator: coordinator, language: lang)
                    }
                }

                // Main content: Map view or Dual-Pane Palette
                if !coordinator.isHUDSearching && coordinator.hudSection == .map {
                    Pass1Bridge(HUDPlaceMapView(), fill: true) {
                        $0.update(coordinator: coordinator, language: lang)
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(alignment: .top, spacing: 10) {
                        // Left Pane (~300pt): Navigable clip list
                        leftListPane
                            .frame(width: 300)
                            .frame(maxHeight: .infinity)

                        Divider()

                        // Right Pane: Always-visible "当时在讨论什么" provenance + full verbatim + notes + inline metadata edit
                        rightInspectorPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if coordinator.canEndUnarchivedConversation {
                    Button(AppStrings.keepClipsSkipArchiveButton(in: lang)) {
                        coordinator.endUnarchivedConversation()
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.HUD.handoffSkipArchive)
                }
                if coordinator.canEndUnconfirmedConversation {
                    Button(
                        AppStrings.clearUnconfirmedButton(
                            hostName: coordinator.effectiveConversationHost.displayName,
                            in: lang
                        )
                    ) {
                        coordinator.endUnconfirmedConversation()
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.HUD.handoffClearUnconfirmed)
                }
                if let pending = coordinator.pendingDeleteConfirmation {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.red)
                        Text(
                            AppStrings.deleteConfirmationMessage(
                                count: pending.cardIDs.count,
                                allOfflinePending: pending.allOfflinePending,
                                in: lang
                            )
                        )
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button(AppStrings.cancelButton(in: lang)) {
                            coordinator.cancelDeleteConfirmation()
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.HUD.confirmDeleteCancel)
                        Button(AppStrings.confirmDeleteButton(in: lang)) {
                            Task { @MainActor in
                                await coordinator.confirmPendingDelete()
                            }
                        }
                        .buttonStyle(RewindDestructiveButtonStyle())
                        .accessibilityIdentifier(AXID.HUD.confirmDeleteConfirm)
                        .disabled(coordinator.isMutatingCards)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.red.opacity(0.10))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
                            }
                    )
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(AXID.HUD.confirmDeleteBar)
                }

                Divider()

                // Bottom footer & keyboard legend
                HStack(spacing: 10) {
                    Text(AppStrings.selectedCountText(count: coordinator.checkedCardIDs.count, in: lang))
                        .font(.system(size: 11, weight: .medium))
                    let effectiveHost = coordinator.effectiveConversationHost
                    Toggle(
                        AppStrings.archiveOnLaunchTitle(for: effectiveHost, in: lang),
                        isOn: $coordinator.markSynthesizedOnLaunch
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .accessibilityIdentifier(AXID.HUD.archiveOnLaunch)
                    .help(AppStrings.archiveOnLaunchHelp(for: effectiveHost, in: lang))

                    let checkedIDs = coordinator.checkedActionableCardIDs
                    if !checkedIDs.isEmpty {
                        let batchDisabled = coordinator.isMutatingCards
                            || checkedIDs.contains(where: { coordinator.isCardLocked($0) })
                        HStack(spacing: 6) {
                            Button(AppStrings.archiveSelectedShortButton(in: lang)) {
                                Task { @MainActor in
                                    await coordinator.archiveCards(ids: coordinator.checkedActionableCardIDs)
                                }
                            }
                            .rewindButtonRole(.secondary)
                            .accessibilityIdentifier(AXID.HUD.archiveSelected)
                            .help(AppStrings.archiveSelectedHelp(in: lang))
                            .disabled(batchDisabled)

                            Button(AppStrings.deleteSelectedShortButton(in: lang)) {
                                requestDeleteCards(
                                    ids: coordinator.checkedActionableCardIDs,
                                    bypassConfirmation: isOptionKeyHeld()
                                )
                            }
                            .rewindButtonRole(.secondary)
                            .foregroundStyle(Color.red)
                            .accessibilityIdentifier(AXID.HUD.deleteSelected)
                            .help(AppStrings.deleteSelectedHelp(in: lang))
                            .disabled(batchDisabled)
                        }
                    }

                    Spacer(minLength: 6)

                    let hostLabel = AppStrings.conversationHostLabel(in: lang)
                    let launchEnabled = !(coordinator.checkedCardIDs.isEmpty || coordinator.isLaunchingConversation)
                    Picker("", selection: Binding(
                        get: { coordinator.effectiveConversationHost },
                        set: { coordinator.conversationHost = $0 }
                    )) {
                        ForEach(ConversationHost.allCases, id: \.self) { host in
                            Text(host.displayName).tag(host)
                        }
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .fixedSize()
                    .labelsHidden()
                    .accessibilityLabel(hostLabel)
                    .accessibilityIdentifier(AXID.HUD.conversationHost)
                    .disabled(coordinator.isLaunchingConversation || coordinator.activeConversationHost != nil)

                    Button {
                        onCommand(.launchConversation)
                    } label: {
                        HStack(spacing: 6) {
                            Text(coordinator.conversationActionTitle)
                            Text("⌘↵")
                        }
                    }
                    .buttonStyle(RewindLaunchButtonStyle())
                    .keyboardShortcut(.return, modifiers: [.command])
                    .accessibilityLabel(coordinator.conversationActionTitle)
                    .accessibilityIdentifier(AXID.HUD.launch)
                    .accessibilityValue(
                        AXID.SemanticValue.hudLaunch(
                            enabled: launchEnabled,
                            selectedCount: coordinator.checkedCardIDs.count,
                            host: coordinator.effectiveConversationHost
                        )
                    )
                    .disabled(!launchEnabled)
                }

                Text(AppStrings.paletteShortcutBarHint(in: lang))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityIdentifier(AXID.HUD.shortcutBar)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.HUD.root)
        .accessibilityValue(
            AXID.SemanticValue.hudRoot(
                section: coordinator.hudSection,
                filter: coordinator.statusFilter,
                selectedCount: coordinator.checkedCardIDs.count,
                host: coordinator.effectiveConversationHost,
                cardCount: visibleCardCount
            )
        )
        .environment(\.locale, lang.locale)
        .padding(.top, 22)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .frame(minWidth: QuickPeekHUDPanel.minimumSize.width, minHeight: QuickPeekHUDPanel.minimumSize.height)
        .onChange(of: focusModel.searchFocusToken) { _, _ in
            if coordinator.conversationDraft == nil,
               coordinator.placePicker == nil,
               !focusModel.isShowingCreatePlace {
                isSearchFocused = true
            }
        }
        .task(id: activeInspectorCard?.id) {
            if let id = activeInspectorCard?.id {
                coordinator.ensureHUDCardDetailLoaded(id: id)
            }
        }
        .onKeyPress(.space) {
            guard !isSearchFocused,
                  !focusModel.isEditingInspectorMetadata,
                  !focusModel.isShowingCreatePlace,
                  !WorkspaceKeyInput.isEditingTextInput(responder: NSApp.keyWindow?.firstResponder),
                  coordinator.conversationDraft == nil,
                  coordinator.placePicker == nil else {
                return .ignored
            }
            coordinator.toggleFocusedCardCheck()
            return .handled
        }
    }

    @ViewBuilder
    private var leftListPane: some View {
        let showCardList = coordinator.isHUDSearching
            || coordinator.hudSection == .hot
            || coordinator.hudSection == .allHistory
        if showCardList {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    ForEach(StatusFilter.allCases, id: \.self) { filter in
                        Button(filter.label(in: lang)) { coordinator.statusFilter = filter }
                            .rewindButtonRole(.toolbar)
                            .font(.system(size: 11, weight: coordinator.statusFilter == filter ? .semibold : .regular))
                            .foregroundStyle(coordinator.statusFilter == filter ? Color.accentColor : Color.secondary)
                            .accessibilityAddTraits(coordinator.statusFilter == filter ? .isSelected : [])
                            .accessibilityIdentifier(AXID.HUD.filter(filter))
                    }
                    Spacer()
                }

                if coordinator.filteredCards.isEmpty {
                    emptyStateView
                } else {
                    let focusedID = activeInspectorCard?.id
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(coordinator.filteredCards) { card in
                                    cardRow(card, isFocused: card.id == focusedID)
                                        .id(card.id)
                                }
                            }
                            .padding(.trailing, 2)
                        }
                        .onChange(of: focusedID) { _, newID in
                            if let newID {
                                proxy.scrollTo(newID)
                            }
                        }
                    }
                }
            }
        } else {
            browseList
        }
    }

    @ViewBuilder
    private var rightInspectorPane: some View {
        if let inspectedCard = activeInspectorCard {
            Pass1Bridge(HUDCardInspectorView(), fill: true) {
                $0.update(
                    card: inspectedCard,
                    detailState: coordinator.cardDetailState(for: inspectedCard.id),
                    language: lang,
                    isLocked: coordinator.isCardLocked(inspectedCard.id),
                    showsCloseButton: coordinator.inspectedCardID != nil,
                    placeTitle: coordinator.placeTitle(for:),
                    actions: HUDCardInspectorActions(
                        host: .live(coordinator: coordinator),
                        copyText: { coordinator.copyClipText(inspectedCard.verbatimText) },
                        sourceAction: { coordinator.performSourceAction(for: inspectedCard) },
                        exportOriginal: {
                            Task { await coordinator.exportOriginal(clipID: inspectedCard.id) }
                        },
                        retry: { coordinator.reloadCardDetail(id: inspectedCard.id) },
                        close: { coordinator.closeCardPreview() },
                        updateMetadata: { patch in
                            let targetID = inspectedCard.id
                            Task { @MainActor in
                                _ = await coordinator.updateSnippetMetadata(id: targetID, patch: patch)
                            }
                        },
                        editingMetadataChanged: { isEditing in
                            guard focusModel.isEditingInspectorMetadata != isEditing else { return }
                            focusModel.isEditingInspectorMetadata = isEditing
                            if isEditing {
                                isSearchFocused = false
                                onRequestKeyFocus()
                            } else {
                                onResignTextInput()
                            }
                        }
                    )
                )
            }
            .id(inspectedCard.id)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary.opacity(0.6))
                Text(AppStrings.paletteEmptyInspectorText(in: lang))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.primary.opacity(0.03))
            )
        }
    }

    @ViewBuilder
    private var browseList: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .place(let ref) = coordinator.hudSection {
                HStack(spacing: 6) {
                    Button(AppStrings.backToMapButton(in: lang)) { coordinator.hudSection = .map }
                        .rewindButtonRole(.toolbar)
                        .font(.system(size: 11))
                        .accessibilityIdentifier(AXID.HUD.placeBack)
                    Text(coordinator.placeTitle(for: ref))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text("#\(ref.tag)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            let records = coordinator.browseRecords
            if records.isEmpty {
                Text(AppStrings.browseEmpty(coordinator.hudSection, in: lang))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let targetID = coordinator.placeTargetID
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(records) { record in
                                Pass1Bridge(HUDRecordRowView()) {
                                    $0.update(
                                        record: record,
                                        isFocused: record.id == targetID,
                                        placeTitle: coordinator.placeTitle(for:),
                                        language: lang,
                                        onFocus: { coordinator.focusHUDCard(id: record.id) },
                                        onRemovePlace: { ref in
                                            Task { @MainActor in await coordinator.removePlace(ref, from: record.id) }
                                        }
                                    )
                                }
                                .id(record.id)
                            }
                        }
                        .padding(.trailing, 2)
                    }
                    .onChange(of: targetID) { _, newID in
                        if let newID {
                            proxy.scrollTo(newID)
                        }
                    }
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 16)
            HStack(spacing: 8) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 18))
                    .foregroundStyle(.blue)
                Text(AppStrings.emptyStateHeading(isAllCardsEmpty: coordinator.cards.isEmpty && (coordinator.libraryRecords ?? []).isEmpty, in: lang))
                    .font(.system(size: 12.5, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("• \(shortcuts.instruction(for: .captureSelection))")
                Text(
                    AppStrings.emptyBulletToggleAndLaunch(
                        toggleInstruction: shortcuts.instruction(for: .toggleHUD),
                        in: lang
                    )
                )
                Text(AppStrings.emptyBulletMemosAndOffline(in: lang))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button(AppStrings.settingsShortcutHelp(in: lang)) { onCommand(.openSettings) }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.HUD.emptySettings)
                if !coordinator.cards.isEmpty || !(coordinator.libraryRecords ?? []).isEmpty {
                    Button(AppStrings.clearFiltersButton(in: lang)) {
                        coordinator.searchText = ""
                        coordinator.statusFilter = .all
                    }
                    .rewindButtonRole(.toolbar)
                    .font(.system(size: 11))
                    .accessibilityIdentifier(AXID.HUD.emptyClearFilters)
                }
            }
            .padding(.top, 2)
            Spacer(minLength: 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }

    private func cardRow(_ card: RewindCard, isFocused: Bool) -> some View {
        let checked = coordinator.checkedCardIDs.contains(card.id)
        let isInspected = coordinator.inspectedCardID == card.id || isFocused
        let isLocked = coordinator.isCardLocked(card.id)
        let isPendingDelete = coordinator.pendingDeleteConfirmation?.cardIDs.contains(card.id) == true
        return HUDCardRowView(
            card: card,
            isChecked: checked,
            isFocused: isFocused,
            isInspected: isInspected,
            isLocked: isLocked,
            isMutating: coordinator.isMutatingCards,
            isPendingDelete: isPendingDelete,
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
                    coordinator.focusedCardID = card.id
                    coordinator.toggleCheck(for: card.id)
                },
                togglePreview: { coordinator.toggleCardPreview(id: card.id) },
                copyText: { coordinator.copyClipText(card.verbatimText) },
                sourceAction: { coordinator.performSourceAction(for: card) },
                archive: {
                    Task { @MainActor in
                        await coordinator.archiveCards(ids: [card.id])
                    }
                },
                delete: { bypass in
                    requestDeleteCards(ids: [card.id], bypassConfirmation: bypass)
                }
            )
        )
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
private struct HUDCardRowView: View {
    let card: RewindCard
    let isChecked: Bool
    let isFocused: Bool
    let isInspected: Bool
    let isLocked: Bool
    let isMutating: Bool
    let isPendingDelete: Bool
    let language: AppLanguage
    let actions: HUDCardRowActions

    @State private var isHovered = false

    var body: some View {
        let backgroundColor: Color = isPendingDelete
            ? Color.red.opacity(0.10)
            : (isChecked
                ? Color.accentColor.opacity(0.12)
                : (isFocused ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor)))
        let actionOpacity = (isHovered || isChecked || isFocused || isPendingDelete) ? 0.95 : 0.55

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Button(action: actions.toggleSelect) {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isChecked ? Color.accentColor : .secondary)
                }
                .rewindButtonRole(.toolbar)
                .focusEffectDisabled()

                Circle()
                    .fill(card.status == .ready ? Color.green : Color.orange)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)

                Text("#\(card.sourcePlatform)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if card.isOfflinePending {
                    Text(AppStrings.pendingSyncBadge(in: language))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }

                Spacer(minLength: 2)

                HStack(spacing: 3) {
                    Button(action: actions.togglePreview) {
                        Text(AppStrings.contextPreviewButton(in: language))
                            .font(.system(size: 9.5, weight: isInspected ? .semibold : .regular))
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .contentShape(Rectangle())
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .foregroundStyle(isInspected ? Color.accentColor : Color.secondary)
                    .opacity(isInspected ? 1.0 : actionOpacity)
                    .accessibilityAddTraits(isInspected ? [.isSelected] : [])
                    .accessibilityIdentifier(AXID.HUD.cardPreview(card.id))
                    .help(AppStrings.contextPreviewHelp(isInspected: isInspected, in: language))

                    if let locator = card.sourceLocator {
                        Button(AppStrings.sourceActionButton(for: locator, in: language), action: actions.sourceAction)
                            .rewindButtonRole(.toolbar)
                            .focusEffectDisabled()
                            .font(.system(size: 9.5))
                            .lineLimit(1)
                            .accessibilityIdentifier(AXID.HUD.cardSource(card.id))
                    }

                    Button(action: actions.archive) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 10.5))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .foregroundStyle(Color.secondary)
                    .opacity(actionOpacity)
                    .accessibilityIdentifier(AXID.HUD.cardArchive(card.id))
                    .accessibilityLabel(AppStrings.archiveClipLabel(in: language))
                    .help(AppStrings.archiveClipHelp(in: language))
                    .disabled(isLocked || isMutating)

                    Button {
                        actions.delete(isOptionKeyHeld())
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .foregroundStyle((isHovered || isPendingDelete) ? Color.red : Color.secondary)
                    .opacity(actionOpacity)
                    .accessibilityIdentifier(AXID.HUD.cardDelete(card.id))
                    .accessibilityLabel(AppStrings.deleteClipLabel(in: language))
                    .help(AppStrings.deleteClipHelp(in: language))
                    .disabled(isLocked || isMutating)
                }
            }

            if let title = card.title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }

            Pass1Bridge(HUDPlaceChipStrip()) {
                $0.update(
                    snippetID: card.id,
                    refs: card.places,
                    namespace: .hud,
                    title: actions.placeTitle,
                    language: language,
                    onRemove: actions.removePlace
                )
            }

            Text(card.verbatimText)
                .font(card.verbatimText.contains("```") ? .system(size: 11, design: .monospaced) : .system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineSpacing(1.5)
                .lineLimit(2)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(backgroundColor))
        .overlay(alignment: .leading) {
            if let color = card.color {
                Rectangle()
                    .fill(color.displayColor)
                    .frame(width: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isPendingDelete {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.red.opacity(0.65), lineWidth: 1)
            } else if isFocused {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.HUD.card(card.id))
        .accessibilityAddTraits(isChecked ? [.isSelected] : [])
        .onTapGesture {
            actions.focusCard()
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(AppStrings.toggleContextMenu(isInspected: isInspected, in: language), action: actions.togglePreview)

            Button(AppStrings.copyClipTextMenu(in: language), action: actions.copyText)

            if let locator = card.sourceLocator {
                Button(AppStrings.sourceActionButton(for: locator, in: language), action: actions.sourceAction)
                if case .antigravitySession = locator {
                    Button(AppStrings.wakeAntigravityButton(in: language), action: actions.host.wakeAntigravity)
                } else if case .dshSession(let sessionID) = locator {
                    Button(AppStrings.copySessionIDButton(in: language)) {
                        actions.host.copySessionID(sessionID)
                    }
                    Button(AppStrings.wakeDSHButton(in: language), action: actions.host.wakeDSH)
                }
            }

            Button(AppStrings.archiveClipLabel(in: language), action: actions.archive)
                .disabled(isLocked || isMutating)

            Divider()

            Button(AppStrings.deleteClipMenuEllipsis(in: language), role: .destructive) {
                actions.delete(false)
            }
            .disabled(isLocked || isMutating)
        }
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
