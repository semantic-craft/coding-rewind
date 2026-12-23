// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import SwiftUI

@MainActor
public final class LibraryWorkspaceWindow: NSWindow {
    var onPerformKeyEquivalent: ((NSEvent) -> Bool)?
    var onKeyDownEvent: ((NSEvent) -> Bool)?
    var onCancelEscape: (() -> Bool)?
    var onWillOrderOut: (() -> Void)?
    var onDidOrderOut: (() -> Void)?
    var onWillOrderIn: (() -> Void)?

    public override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place == .out {
            onWillOrderOut?()
            super.order(place, relativeTo: otherWin)
            onDidOrderOut?()
        } else {
            onWillOrderIn?()
            super.order(place, relativeTo: otherWin)
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPerformKeyEquivalent?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if onKeyDownEvent?(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        if onCancelEscape?() == true {
            return
        }
        super.cancelOperation(sender)
    }
}

@MainActor
public final class LibraryWindowController: NSWindowController, NSWindowDelegate {
    private let coordinator: AppCoordinator
    private let focusModel = LibraryWindowFocusModel()
    private let onCommand: @MainActor (AppCommand) -> Void
    private var hostingView: NSHostingView<LibrarySplitRootView>?
    nonisolated(unsafe) private var notificationObservers: [any NSObjectProtocol] = []
    public private(set) var isContentMounted: Bool = false

    public init(
        coordinator: AppCoordinator,
        language: AppLanguage,
        onCommand: @escaping @MainActor (AppCommand) -> Void
    ) {
        self.coordinator = coordinator
        self.onCommand = onCommand

        let initialSize = NSSize(width: 1280, height: 800)
        let window = LibraryWorkspaceWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = AppStrings.libraryWindowTitle(in: language)
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 980, height: 640)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("CodingRewindLibraryWindow")
        window.contentView = NSView()

        super.init(window: window)
        window.delegate = self

        window.onWillOrderIn = { [weak self] in
            self?.mountContentIfNeeded()
        }
        window.onWillOrderOut = { [weak self] in
            self?.resignHostedFirstResponderIfNeeded()
        }
        window.onDidOrderOut = { [weak self] in
            self?.unmountContentIfNeeded()
        }
        window.onPerformKeyEquivalent = { [weak self] event in
            self?.handlePerformKeyEquivalent(event) ?? false
        }
        window.onKeyDownEvent = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        window.onCancelEscape = { [weak self] in
            self?.handleEscapeKey() ?? false
        }

        let center = NotificationCenter.default
        notificationObservers = [
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: NSApplication.shared,
                queue: nil
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.unmountContentIfNeeded()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.unmountContentIfNeeded()
                    }
                }
            },
            center.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: NSApplication.shared,
                queue: nil
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self,
                              self.window?.isVisible == true,
                              self.window?.isMiniaturized == false else { return }
                        self.mountContentIfNeeded()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.window?.isVisible == true,
                              self.window?.isMiniaturized == false else { return }
                        self.mountContentIfNeeded()
                    }
                }
            }
        ]
    }

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func updateLanguage(_ language: AppLanguage) {
        window?.title = AppStrings.libraryWindowTitle(in: language)
    }

    public func mountContentIfNeeded() {
        guard !isContentMounted, let window else { return }
        let hosting = NSHostingView(
            rootView: LibrarySplitRootView(
                coordinator: coordinator,
                focusModel: focusModel,
                onCommand: onCommand,
                onResignTextInput: { [weak self] in self?.resignTextInputIfNeeded() }
            )
        )
        hosting.sizingOptions = []
        window.contentView = hosting
        hostingView = hosting
        isContentMounted = true
    }

    public func unmountContentIfNeeded() {
        guard isContentMounted || hostingView != nil else { return }
        resignHostedFirstResponderIfNeeded()
        hostingView = nil
        window?.contentView = NSView()
        isContentMounted = false
    }

    public func presentAndFocus() {
        let wasMounted = isContentMounted
        mountContentIfNeeded()
        guard let window else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if !wasMounted {
            window.layoutIfNeeded()
            if !window.makeFirstResponder(nil) {
                window.endEditing(for: nil)
            }
            let searchFocusToken = focusModel.searchFocusToken
            DispatchQueue.main.async { [weak self, weak mountedHosting = hostingView] in
                guard let self,
                      let mountedHosting,
                      self.isContentMounted,
                      self.hostingView === mountedHosting,
                      let window = self.window,
                      window.isVisible,
                      self.focusModel.searchFocusToken == searchFocusToken,
                      self.coordinator.conversationDraft == nil,
                      self.coordinator.placePicker == nil,
                      self.isEditingTextInput else {
                    return
                }
                if !window.makeFirstResponder(nil) {
                    window.endEditing(for: nil)
                }
            }
        } else if !(window.firstResponder is NSTextView) {
            window.makeFirstResponder(nil)
        }
    }

    public func focusDraftEditorIfPresent() {
        mountContentIfNeeded()
        guard let window, let contentView = window.contentView else { return }
        contentView.layoutSubtreeIfNeeded()
        WorkspaceKeyInput.focusDraftTextView(in: window, container: contentView)
    }

    public func commitDraftEditorIfPresent() {
        WorkspaceKeyInput.commitDraftTextViewIfMarked(in: window?.contentView, coordinator: coordinator)
    }

    public func windowWillClose(_ notification: Notification) {
        unmountContentIfNeeded()
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        unmountContentIfNeeded()
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        if window?.isVisible == true {
            mountContentIfNeeded()
        }
    }

    private var isEditingTextInput: Bool {
        WorkspaceKeyInput.isEditingTextInput(responder: window?.firstResponder)
    }

    private var keyState: WorkspaceKeyState {
        WorkspaceKeyState(
            hasMarkedText: WorkspaceKeyInput.hasMarkedTextInput(responder: window?.firstResponder),
            isEditingTextInput: isEditingTextInput,
            hasPlacePicker: coordinator.placePicker != nil,
            hasPendingDeleteConfirmation: coordinator.pendingDeleteConfirmation != nil,
            hasConversationDraft: coordinator.conversationDraft != nil,
            isLaunchingConversation: coordinator.isLaunchingConversation,
            prefersDirectDraftAction: coordinator.effectiveConversationHost.prefersDirectDraftAction,
            hasCompareBench: !coordinator.libraryCompareBenchClipIDs.isEmpty
        )
    }

    private func resignTextInputIfNeeded() {
        guard let window else { return }
        WorkspaceKeyInput.resignTextInputIfNeeded(in: window)
    }

    private func resignHostedFirstResponderIfNeeded() {
        guard let window else { return }
        WorkspaceKeyInput.resignHostedFirstResponderIfNeeded(in: window, hostingView: hostingView)
    }

    private func handleEscapeKey() -> Bool {
        executeEscapeAction(WorkspaceKeyDecision.decideEscape(surface: .library, state: keyState))
    }

    private func handlePerformKeyEquivalent(_ event: NSEvent) -> Bool {
        guard window?.isVisible == true, event.type == .keyDown else { return false }
        let keyEvent = WorkspaceKeyEvent(event: event)
        let state = keyState
        guard !state.hasMarkedText else { return false }
        if keyEvent.isEscape, keyEvent.modifiers.isEmpty {
            return executeEscapeAction(WorkspaceKeyDecision.decideEscape(surface: .library, state: state))
        }
        if let shared = WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(
            surface: .library,
            event: keyEvent,
            state: state
        ) {
            return executeSharedShortcut(shared)
        }
        let key = keyEvent.normalizedCharacter
        if keyEvent.modifiers == [.command], key == "f" {
            focusModel.requestSearchFocus()
            return true
        }
        if keyEvent.modifiers == [.command], key == "i" {
            coordinator.isLibraryInspectorPresented.toggle()
            return true
        }
        if keyEvent.modifiers == [.option] {
            if key == "1" || keyEvent.keyCode == 18 { dispatchIntent(.setLayoutMode(.bentoCards)); return true }
            if key == "2" || keyEvent.keyCode == 19 { dispatchIntent(.setLayoutMode(.sessionTimeline)); return true }
            if key == "3" || keyEvent.keyCode == 20 { dispatchIntent(.setLayoutMode(.readingStrip)); return true }
            if key == "d" || keyEvent.keyCode == 2 {
                guard !state.hasConversationDraft, !state.isEditingTextInput else { return false }
                if state.hasCompareBench { return executeEscapeAction(.closeCompareBench) }
                return triggerCompareBenchShortcut()
            }
        }
        return false
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let state = keyState
        guard window?.isVisible == true,
              !state.isEditingTextInput,
              !state.hasMarkedText,
              !state.hasConversationDraft,
              !state.hasPlacePicker else {
            return false
        }
        let keyEvent = WorkspaceKeyEvent(event: event)
        guard keyEvent.modifiers.isEmpty else { return false }
        if keyEvent.isEscape { return handleEscapeKey() }
        if let shared = WorkspaceKeyDecision.decideSharedUnmodifiedReturn(event: keyEvent, state: state) {
            return executeSharedShortcut(shared)
        }
        let key = keyEvent.normalizedCharacter
        if key == "j" || keyEvent.keyCode == 125 { dispatchIntent(.stepFocus(delta: 1)); return true }
        if key == "k" || keyEvent.keyCode == 126 { dispatchIntent(.stepFocus(delta: -1)); return true }
        if key == "1" { return triggerSuggestionShortcut(index: 0, advanceFocus: false) }
        if key == "2" { return triggerSuggestionShortcut(index: 1, advanceFocus: false) }
        if keyEvent.isReturn, coordinator.libraryScope == .unplacedInbox {
            return triggerSuggestionShortcut(index: 0, advanceFocus: true)
        }
        if key == "p" { return triggerPlacePickerShortcut() }
        if key == "e" { return triggerArchiveShortcut() }
        return false
    }

    private func executeEscapeAction(_ action: WorkspaceEscapeAction) -> Bool {
        switch action {
        case .closePlacePicker:
            resignTextInputIfNeeded()
            coordinator.closePlacePicker()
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
        case .closeCompareBench:
            resignTextInputIfNeeded()
            dispatchIntent(.closeCompareBench)
            return true
        case .resignTextInput:
            resignTextInputIfNeeded()
            return true
        case .passThroughForMarkedText, .clearSearchText, .closeHUDPanel, .closeCardPreview, .unhandled:
            return false
        }
    }

    private func executeSharedShortcut(_ shortcut: WorkspaceSharedShortcut) -> Bool {
        switch shortcut {
        case .consumeNoOp:
            return true
        case .openRewindPalette:
            onCommand(.presentHUDAndFocus)
            return true
        case .openSource:
            return false
        case .openPlacePicker:
            return triggerPlacePickerShortcut()
        case .submitConversationDraft(let command):
            commitDraftEditorIfPresent()
            resignTextInputIfNeeded()
            onCommand(command)
            return true
        case .launchConversation:
            onCommand(.launchConversation)
            return true
        case .requestDelete(let immediate):
            return triggerDeleteShortcut(immediate: immediate)
        case .archive:
            return triggerArchiveShortcut()
        case .confirmPendingDelete:
            Task { @MainActor [weak coordinator] in
                await coordinator?.confirmPendingDelete()
            }
            return true
        }
    }

    private func dispatchIntent(_ intent: LibraryUserIntent) {
        Task { @MainActor [weak coordinator] in
            await coordinator?.handleLibraryIntent(intent)
        }
    }

    private func targetIDs() -> [String] {
        let checked = coordinator.checkedActionableCardIDs
        if !checked.isEmpty {
            return checked
        }
        if let focused = coordinator.libraryProjection.inspectedItem?.id {
            return [focused]
        }
        return []
    }

    private func triggerSuggestionShortcut(index: Int, advanceFocus: Bool) -> Bool {
        guard let item = coordinator.libraryProjection.inspectedItem,
              item.suggestedPlaces.indices.contains(index) else {
            return false
        }
        let ref = item.suggestedPlaces[index].place.ref
        dispatchIntent(.acceptSuggestedPlaces(clipID: item.id, refs: [ref], advanceFocus: advanceFocus))
        return true
    }

    private func triggerPlacePickerShortcut() -> Bool {
        let ids = targetIDs()
        guard !ids.isEmpty else { return false }
        dispatchIntent(.openPlacePicker(clipIDs: ids))
        return true
    }

    private func triggerArchiveShortcut() -> Bool {
        let ids = targetIDs()
        guard !ids.isEmpty else { return false }
        dispatchIntent(.archiveClips(ids))
        return true
    }

    private func triggerDeleteShortcut(immediate: Bool) -> Bool {
        let ids = targetIDs()
        guard !ids.isEmpty else { return false }
        dispatchIntent(.requestDelete(ids, immediate: immediate))
        return true
    }

    private func triggerCompareBenchShortcut() -> Bool {
        let checked = coordinator.checkedActionableCardIDs
        if checked.count >= 2 {
            dispatchIntent(.openCompareBench(Array(checked.prefix(4))))
            return true
        }
        if let focused = coordinator.libraryProjection.inspectedItem,
           let peer = focused.resolvedLinks.first(where: { !$0.isDangling }) {
            dispatchIntent(.openCompareBench([focused.id, peer.peerID]))
            return true
        }
        return false
    }
}
