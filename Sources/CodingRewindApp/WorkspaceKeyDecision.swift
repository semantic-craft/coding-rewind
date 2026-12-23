// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

package enum WorkspaceKeyInput {
    @MainActor
    package static func isEditingTextInput(responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        return (responder is NSTextView)
            || (responder is NSText)
            || ((responder as? NSTextField)?.isEditable == true)
    }

    @MainActor
    package static func hasMarkedTextInput(responder: NSResponder?) -> Bool {
        (responder as? NSTextInputClient)?.hasMarkedText() == true
    }

    package static func relevantModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
    }

    package static func relevantModifiers(for event: NSEvent) -> NSEvent.ModifierFlags {
        relevantModifiers(event.modifierFlags)
    }

    @MainActor
    package static func resignTextInputIfNeeded(in window: NSWindow) {
        guard isEditingTextInput(responder: window.firstResponder) else { return }
        if !window.makeFirstResponder(nil) {
            window.endEditing(for: nil)
        }
    }

    @MainActor
    package static func resignHostedFirstResponderIfNeeded(in window: NSWindow, hostingView: NSView?) {
        guard let hostingView,
              let responder = window.firstResponder as? NSView,
              responder.isDescendant(of: hostingView) else {
            return
        }
        if !window.makeFirstResponder(nil) {
            window.endEditing(for: nil)
        }
    }

    @MainActor
    static func findDraftTextView(in view: NSView) -> DraftPromptTextView? {
        if let draft = view as? DraftPromptTextView {
            return draft
        }
        for child in view.subviews {
            if let found = findDraftTextView(in: child) {
                return found
            }
        }
        return nil
    }

    @MainActor
    static func focusDraftTextView(in window: NSWindow, container: NSView?) {
        guard let container, let editor = findDraftTextView(in: container) else { return }
        _ = window.makeFirstResponder(editor)
    }

    @MainActor
    static func commitDraftTextViewIfMarked(in container: NSView?, coordinator: AppCoordinator) {
        guard let container,
              let editor = findDraftTextView(in: container),
              editor.hasMarkedText() else {
            return
        }
        editor.unmarkText()
        coordinator.updateConversationDraftText(editor.string)
    }

    @MainActor
    static func findEditableTextField(in view: NSView, matchingIdentifier identifier: String? = nil) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable {
            if let identifier {
                if field.accessibilityIdentifier() == identifier {
                    return field
                }
            } else {
                return field
            }
        }
        for child in view.subviews {
            if let found = findEditableTextField(in: child, matchingIdentifier: identifier) {
                return found
            }
        }
        return nil
    }

    @MainActor
    @discardableResult
    static func focusSearchTextField(in window: NSWindow, container: NSView?, selectAll: Bool = false) -> Bool {
        guard let container else { return false }
        let field = findEditableTextField(in: container, matchingIdentifier: AXID.HUD.search)
            ?? findEditableTextField(in: container)
        guard let field else { return false }
        let focused = window.makeFirstResponder(field)
        if focused, selectAll, let editor = field.currentEditor() {
            editor.selectAll(nil)
        }
        return focused
    }
}

package enum WorkspaceKeySurface: Equatable, Sendable {
    case hud
    case library
}

package struct WorkspaceKeyState: Equatable, Sendable {
    package var hasMarkedText = false
    package var isEditingTextInput = false
    package var hasPlacePicker = false
    package var hasPendingDeleteConfirmation = false
    package var hasConversationDraft = false
    package var isLaunchingConversation = false
    package var prefersDirectDraftAction = false
    package var hasInspectedCard = false
    package var canLaunchFromHUD = false
    package var hasCompareBench = false
    package var hasSearchText = false
    package var isEditingInspectorMetadata = false
    package var hasFocusedCard = false
}

package struct WorkspaceKeyEvent: Equatable, Sendable {
    package let keyCode: UInt16
    package let normalizedCharacter: String?
    package let modifiers: NSEvent.ModifierFlags
    package let isARepeat: Bool

    package init(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false
    ) {
        self.keyCode = keyCode
        self.normalizedCharacter = charactersIgnoringModifiers?.lowercased()
        self.modifiers = WorkspaceKeyInput.relevantModifiers(modifiers)
        self.isARepeat = isARepeat
    }

    package init(event: NSEvent) {
        self.init(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags,
            isARepeat: event.isARepeat
        )
    }

    package var isEscape: Bool { keyCode == 53 }
    package var isReturn: Bool { keyCode == 36 || keyCode == 76 }
    package var isDelete: Bool { keyCode == 51 || keyCode == 117 }
    package var isSpace: Bool { keyCode == 49 }
    package var isDownArrow: Bool { keyCode == 125 }
    package var isUpArrow: Bool { keyCode == 126 }
}

package enum WorkspaceEscapeAction: Equatable, Sendable {
    case passThroughForMarkedText
    case closePlacePicker
    case cancelDeleteConfirmation
    case dismissConversationDraft
    case blockWhileLaunchingDraft
    case clearSearchText
    case closeCardPreview
    case closeHUDPanel
    case closeCompareBench
    case resignTextInput
    case unhandled

    package var consumesTransientOverlay: Bool {
        switch self {
        case .closePlacePicker, .cancelDeleteConfirmation, .dismissConversationDraft,
             .blockWhileLaunchingDraft, .clearSearchText, .closeCardPreview,
             .closeCompareBench, .resignTextInput:
            return true
        case .passThroughForMarkedText, .closeHUDPanel, .unhandled:
            return false
        }
    }
}

package enum WorkspaceMarkedTextDisposition: Equatable, Sendable {
    case ignoreWithoutSuper
    case deferToSuper
}

package enum WorkspaceSharedShortcut: Equatable, Sendable {
    case consumeNoOp
    case openRewindPalette
    case openSource
    case openPlacePicker
    case submitConversationDraft(AppCommand)
    case launchConversation
    case requestDelete(immediate: Bool)
    case archive
    case confirmPendingDelete
}

package enum WorkspaceHUDReturnAction: Equatable, Sendable {
    case confirmPendingDelete
    case copyFocusedClipWithContext
}

package enum WorkspaceKeyDecision {
    package static func decideEscape(
        surface: WorkspaceKeySurface,
        state: WorkspaceKeyState
    ) -> WorkspaceEscapeAction {
        if state.hasMarkedText { return .passThroughForMarkedText }
        if state.hasPlacePicker { return .closePlacePicker }
        if state.hasPendingDeleteConfirmation { return .cancelDeleteConfirmation }
        if state.hasConversationDraft {
            return state.isLaunchingConversation ? .blockWhileLaunchingDraft : .dismissConversationDraft
        }
        switch surface {
        case .hud:
            if state.hasSearchText { return .clearSearchText }
            return state.hasInspectedCard ? .closeCardPreview : .closeHUDPanel
        case .library:
            if state.hasCompareBench { return .closeCompareBench }
            return state.isEditingTextInput ? .resignTextInput : .unhandled
        }
    }

    package static func decideMarkedTextPerformKeyEquivalent(
        surface: WorkspaceKeySurface,
        event: WorkspaceKeyEvent
    ) -> WorkspaceMarkedTextDisposition {
        if surface == .hud, event.modifiers.isEmpty || event.isEscape {
            return .ignoreWithoutSuper
        }
        return .deferToSuper
    }

    package static func decideSharedPerformKeyEquivalent(
        surface: WorkspaceKeySurface,
        event: WorkspaceKeyEvent,
        state: WorkspaceKeyState
    ) -> WorkspaceSharedShortcut? {
        guard !state.hasMarkedText else { return nil }
        if event.normalizedCharacter == "k", event.modifiers == [.command], !state.hasConversationDraft {
            return .openRewindPalette
        }
        if event.isReturn, event.modifiers == [.command] {
            if state.hasConversationDraft {
                guard !state.isLaunchingConversation else { return .consumeNoOp }
                let command: AppCommand = state.prefersDirectDraftAction
                    ? .sendConversationDraft
                    : .copyDraftAndWakeHost
                return .submitConversationDraft(command)
            }
            return (surface == .library || state.canLaunchFromHUD) ? .launchConversation : nil
        }
        if event.normalizedCharacter == "p", event.modifiers == [.command], !state.hasConversationDraft {
            switch surface {
            case .hud:
                return state.hasPlacePicker ? .consumeNoOp : .openPlacePicker
            case .library:
                return state.isEditingTextInput ? nil : .openPlacePicker
            }
        }
        if surface == .hud,
           event.normalizedCharacter == "o",
           event.modifiers == [.command],
           !state.hasConversationDraft,
           !state.hasPlacePicker,
           !state.isEditingInspectorMetadata {
            return .openSource
        }
        guard !state.isEditingTextInput, !state.hasConversationDraft else { return nil }
        if event.isDelete {
            if event.modifiers == [.command] { return .requestDelete(immediate: false) }
            if event.modifiers == [.command, .option] { return .requestDelete(immediate: true) }
        }
        if event.normalizedCharacter == "e", event.modifiers == [.command] {
            return .archive
        }
        return nil
    }

    package static func decideSharedUnmodifiedReturn(
        event: WorkspaceKeyEvent,
        state: WorkspaceKeyState
    ) -> WorkspaceSharedShortcut? {
        guard !state.hasMarkedText,
              !state.isEditingTextInput,
              event.isReturn,
              event.modifiers.isEmpty,
              state.hasPendingDeleteConfirmation else {
            return nil
        }
        return .confirmPendingDelete
    }

    package static func decideHUDNavigation(
        event: WorkspaceKeyEvent,
        state: WorkspaceKeyState
    ) -> Int? {
        guard !state.hasMarkedText,
              event.modifiers.isEmpty,
              !state.hasConversationDraft,
              !state.hasPlacePicker,
              !state.hasPendingDeleteConfirmation,
              !state.isEditingInspectorMetadata else {
            return nil
        }
        if event.isDownArrow { return 1 }
        if event.isUpArrow { return -1 }
        return nil
    }

    package static func decideHUDReturn(
        event: WorkspaceKeyEvent,
        state: WorkspaceKeyState
    ) -> WorkspaceHUDReturnAction? {
        guard !state.hasMarkedText,
              event.isReturn,
              event.modifiers.isEmpty,
              !state.hasConversationDraft,
              !state.hasPlacePicker,
              !state.isEditingInspectorMetadata else {
            return nil
        }
        if state.hasPendingDeleteConfirmation {
            return state.isEditingTextInput ? nil : .confirmPendingDelete
        }
        return state.hasFocusedCard ? .copyFocusedClipWithContext : nil
    }
}
