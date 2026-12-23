// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Testing
@testable import CodingRewindApp

@MainActor
@Suite
struct WorkspaceKeyDecisionTests {
    @Test("isEditingTextInput matches NSTextView, NSText, and editable NSTextField while rejecting non-editable NSTextField and non-text responders")
    func isEditingTextInputParity() {
        let textView = NSTextView()
        let text = NSText()
        let editableField = NSTextField(string: "editable")
        editableField.isEditable = true
        let readOnlyLabel = NSTextField(labelWithString: "readonly")
        readOnlyLabel.isEditable = false
        let plainView = NSView()

        #expect(WorkspaceKeyInput.isEditingTextInput(responder: textView))
        #expect(WorkspaceKeyInput.isEditingTextInput(responder: text))
        #expect(WorkspaceKeyInput.isEditingTextInput(responder: editableField))
        #expect(!WorkspaceKeyInput.isEditingTextInput(responder: readOnlyLabel))
        #expect(!WorkspaceKeyInput.isEditingTextInput(responder: plainView))
        #expect(!WorkspaceKeyInput.isEditingTextInput(responder: nil))
    }

    @Test("hasMarkedTextInput reflects IME composition state and relevantModifiers strips lock/numpad/function flags")
    func markedTextAndRelevantModifiers() {
        let textView = DraftPromptTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        #expect(!WorkspaceKeyInput.hasMarkedTextInput(responder: textView))
        #expect(!WorkspaceKeyInput.hasMarkedTextInput(responder: NSView()))
        #expect(!WorkspaceKeyInput.hasMarkedTextInput(responder: nil))

        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(WorkspaceKeyInput.hasMarkedTextInput(responder: textView))

        textView.unmarkText()
        #expect(!WorkspaceKeyInput.hasMarkedTextInput(responder: textView))

        let noisyFlags: NSEvent.ModifierFlags = [.command, .option, .capsLock, .numericPad, .function]
        #expect(WorkspaceKeyInput.relevantModifiers(noisyFlags) == [.command, .option])
        #expect(WorkspaceKeyInput.relevantModifiers([.capsLock, .numericPad, .function]).isEmpty)
    }

    @Test("HUD Escape cascade preserves marked-text guard and modal priority before closing panel")
    func hudEscapeCascade() {
        var state = WorkspaceKeyState(
            hasMarkedText: true,
            isEditingTextInput: true,
            hasPlacePicker: true,
            hasPendingDeleteConfirmation: true,
            hasConversationDraft: true,
            isLaunchingConversation: false,
            hasInspectedCard: true
        )
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .passThroughForMarkedText)

        state.hasMarkedText = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .closePlacePicker)

        state.hasPlacePicker = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .cancelDeleteConfirmation)

        state.hasPendingDeleteConfirmation = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .dismissConversationDraft)

        state.isLaunchingConversation = true
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .blockWhileLaunchingDraft)

        state.hasConversationDraft = false
        state.isLaunchingConversation = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .closeCardPreview)

        state.hasInspectedCard = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: state) == .closeHUDPanel)
    }

    @Test("Library Escape cascade preserves compare-bench and edit-mode steps without closing window")
    func libraryEscapeCascade() {
        var state = WorkspaceKeyState(
            hasMarkedText: true,
            isEditingTextInput: true,
            hasPlacePicker: true,
            hasPendingDeleteConfirmation: true,
            hasConversationDraft: true,
            isLaunchingConversation: false,
            hasCompareBench: true
        )
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .passThroughForMarkedText)

        state.hasMarkedText = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .closePlacePicker)

        state.hasPlacePicker = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .cancelDeleteConfirmation)

        state.hasPendingDeleteConfirmation = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .dismissConversationDraft)

        state.isLaunchingConversation = true
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .blockWhileLaunchingDraft)

        state.hasConversationDraft = false
        state.isLaunchingConversation = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .closeCompareBench)

        state.hasCompareBench = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .resignTextInput)

        state.isEditingTextInput = false
        #expect(WorkspaceKeyDecision.decideEscape(surface: .library, state: state) == .unhandled)
    }

    @Test("IME marked text prevents shortcut interception across HUD and Library")
    func imeMarkedTextNonInterception() {
        let state = WorkspaceKeyState(
            hasMarkedText: true,
            isEditingTextInput: true,
            hasPendingDeleteConfirmation: true,
            hasConversationDraft: true,
            hasCompareBench: true
        )
        let escEvent = WorkspaceKeyEvent(keyCode: 53, charactersIgnoringModifiers: "\u{1B}")
        let plainKey = WorkspaceKeyEvent(keyCode: 0, charactersIgnoringModifiers: "a")
        let cmdReturn = WorkspaceKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r", modifiers: [.command])
        let plainReturn = WorkspaceKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r")

        #expect(WorkspaceKeyDecision.decideMarkedTextPerformKeyEquivalent(surface: .hud, event: escEvent) == .ignoreWithoutSuper)
        #expect(WorkspaceKeyDecision.decideMarkedTextPerformKeyEquivalent(surface: .hud, event: plainKey) == .ignoreWithoutSuper)
        #expect(WorkspaceKeyDecision.decideMarkedTextPerformKeyEquivalent(surface: .hud, event: cmdReturn) == .deferToSuper)
        #expect(WorkspaceKeyDecision.decideMarkedTextPerformKeyEquivalent(surface: .library, event: escEvent) == .deferToSuper)

        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdReturn, state: state) == nil)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .library, event: cmdReturn, state: state) == nil)
        #expect(WorkspaceKeyDecision.decideSharedUnmodifiedReturn(event: plainReturn, state: state) == nil)
    }

    @Test("Shared Cmd+Return, Cmd+P, Cmd+E, Cmd+Delete, Opt+Cmd+Delete, and Return rules align across HUD and Library")
    func sharedShortcutDecisionRules() {
        let cmdReturn = WorkspaceKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r", modifiers: [.command])
        let keypadCmdEnter = WorkspaceKeyEvent(keyCode: 76, charactersIgnoringModifiers: "\r", modifiers: [.command, .numericPad])
        let cmdP = WorkspaceKeyEvent(keyCode: 35, charactersIgnoringModifiers: "p", modifiers: [.command])
        let cmdE = WorkspaceKeyEvent(keyCode: 14, charactersIgnoringModifiers: "e", modifiers: [.command])
        let cmdDelete = WorkspaceKeyEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [.command])
        let optCmdForwardDelete = WorkspaceKeyEvent(keyCode: 117, charactersIgnoringModifiers: "\u{F728}", modifiers: [.command, .option])
        let plainReturn = WorkspaceKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r")

        let directDraftState = WorkspaceKeyState(hasConversationDraft: true, prefersDirectDraftAction: true)
        let copyWakeDraftState = WorkspaceKeyState(hasConversationDraft: true, prefersDirectDraftAction: false)
        let launchingDraftState = WorkspaceKeyState(hasConversationDraft: true, isLaunchingConversation: true, prefersDirectDraftAction: true)
        for surface in [WorkspaceKeySurface.hud, WorkspaceKeySurface.library] {
            #expect(
                WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdReturn, state: directDraftState)
                    == .submitConversationDraft(.sendConversationDraft)
            )
            #expect(
                WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: keypadCmdEnter, state: copyWakeDraftState)
                    == .submitConversationDraft(.copyDraftAndWakeHost)
            )
            #expect(
                WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdReturn, state: launchingDraftState)
                    == .consumeNoOp
            )
        }

        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdReturn, state: WorkspaceKeyState(canLaunchFromHUD: false)) == nil)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdReturn, state: WorkspaceKeyState(canLaunchFromHUD: true)) == .launchConversation)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .library, event: cmdReturn, state: WorkspaceKeyState()) == .launchConversation)

        let editingState = WorkspaceKeyState(isEditingTextInput: true)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdP, state: editingState) == .openPlacePicker)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdP, state: WorkspaceKeyState(hasPlacePicker: true)) == .consumeNoOp)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .library, event: cmdP, state: editingState) == nil)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .library, event: cmdP, state: WorkspaceKeyState()) == .openPlacePicker)

        for surface in [WorkspaceKeySurface.hud, WorkspaceKeySurface.library] {
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdE, state: WorkspaceKeyState()) == .archive)
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdDelete, state: WorkspaceKeyState()) == .requestDelete(immediate: false))
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: optCmdForwardDelete, state: WorkspaceKeyState()) == .requestDelete(immediate: true))
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdE, state: editingState) == nil)
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdDelete, state: editingState) == nil)
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: optCmdForwardDelete, state: editingState) == nil)
        }

        #expect(WorkspaceKeyDecision.decideSharedUnmodifiedReturn(event: plainReturn, state: WorkspaceKeyState(hasPendingDeleteConfirmation: true)) == .confirmPendingDelete)
        #expect(WorkspaceKeyDecision.decideSharedUnmodifiedReturn(event: plainReturn, state: WorkspaceKeyState(isEditingTextInput: true, hasPendingDeleteConfirmation: true)) == nil)
        #expect(WorkspaceKeyDecision.decideSharedUnmodifiedReturn(event: plainReturn, state: WorkspaceKeyState()) == nil)
    }

    @Test("CardDetailLoadState.resolvedDetail extracts partial and loaded details uniformly")
    func resolvedDetailExtraction() {
        let sample = CardDetail(
            context: CaptureContext(sessionTitle: "Demo", prompt: "Prompt"),
            notes: [],
            isCompleteFromServer: true
        )
        #expect(CardDetailLoadState.idle.resolvedDetail == nil)
        #expect(CardDetailLoadState.loading(partial: nil).resolvedDetail == nil)
        #expect(CardDetailLoadState.loading(partial: sample).resolvedDetail == sample)
        #expect(CardDetailLoadState.loaded(sample).resolvedDetail == sample)
        #expect(CardDetailLoadState.failed(partial: sample, message: "Offline").resolvedDetail == sample)
        #expect(CardDetailLoadState.failed(partial: nil, message: "Offline").resolvedDetail == nil)
    }

    @Test("Cmd+K, Cmd+O, arrow navigation, Return copy-with-context, and Esc search-clear respect IME and overlay guards")
    func rewindPaletteKeyDecisions() {
        let cmdK = WorkspaceKeyEvent(keyCode: 40, charactersIgnoringModifiers: "k", modifiers: [.command])
        let cmdO = WorkspaceKeyEvent(keyCode: 31, charactersIgnoringModifiers: "o", modifiers: [.command])
        let downArrow = WorkspaceKeyEvent(keyCode: 125, charactersIgnoringModifiers: nil)
        let upArrow = WorkspaceKeyEvent(keyCode: 126, charactersIgnoringModifiers: nil)
        let plainReturn = WorkspaceKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r")

        let searchFocusedState = WorkspaceKeyState(
            isEditingTextInput: true,
            hasSearchText: true,
            hasFocusedCard: true
        )

        // Cmd+K works on both HUD and Library even while editing search, blocked on marked text or draft.
        for surface in [WorkspaceKeySurface.hud, WorkspaceKeySurface.library] {
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdK, state: searchFocusedState) == .openRewindPalette)
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdK, state: WorkspaceKeyState(hasMarkedText: true)) == nil)
            #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: surface, event: cmdK, state: WorkspaceKeyState(hasConversationDraft: true)) == nil)
        }

        // Cmd+O works on HUD even while search is focused, blocked on metadata edit / place picker / draft / Library.
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdO, state: searchFocusedState) == .openSource)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdO, state: WorkspaceKeyState(isEditingInspectorMetadata: true)) == nil)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .hud, event: cmdO, state: WorkspaceKeyState(hasPlacePicker: true)) == nil)
        #expect(WorkspaceKeyDecision.decideSharedPerformKeyEquivalent(surface: .library, event: cmdO, state: WorkspaceKeyState()) == nil)

        // Arrow navigation works while search is focused, blocked during IME marked text or overlays.
        #expect(WorkspaceKeyDecision.decideHUDNavigation(event: downArrow, state: searchFocusedState) == 1)
        #expect(WorkspaceKeyDecision.decideHUDNavigation(event: upArrow, state: searchFocusedState) == -1)
        #expect(WorkspaceKeyDecision.decideHUDNavigation(event: downArrow, state: WorkspaceKeyState(hasMarkedText: true)) == nil)
        #expect(WorkspaceKeyDecision.decideHUDNavigation(event: downArrow, state: WorkspaceKeyState(isEditingInspectorMetadata: true)) == nil)
        #expect(WorkspaceKeyDecision.decideHUDNavigation(event: downArrow, state: WorkspaceKeyState(hasPlacePicker: true)) == nil)

        // Return copies focused clip with context even while search is focused, confirms pending delete when unfocused, and yields to IME/picker/metadata.
        #expect(WorkspaceKeyDecision.decideHUDReturn(event: plainReturn, state: searchFocusedState) == .copyFocusedClipWithContext)
        #expect(WorkspaceKeyDecision.decideHUDReturn(event: plainReturn, state: WorkspaceKeyState(hasPendingDeleteConfirmation: true, hasFocusedCard: true)) == .confirmPendingDelete)
        #expect(WorkspaceKeyDecision.decideHUDReturn(event: plainReturn, state: WorkspaceKeyState(isEditingTextInput: true, hasPendingDeleteConfirmation: true, hasFocusedCard: true)) == nil)
        #expect(WorkspaceKeyDecision.decideHUDReturn(event: plainReturn, state: WorkspaceKeyState(hasMarkedText: true, hasFocusedCard: true)) == nil)
        #expect(WorkspaceKeyDecision.decideHUDReturn(event: plainReturn, state: WorkspaceKeyState(hasPlacePicker: true, hasFocusedCard: true)) == nil)
        #expect(WorkspaceKeyDecision.decideHUDReturn(event: plainReturn, state: WorkspaceKeyState(isEditingInspectorMetadata: true, hasFocusedCard: true)) == nil)

        // Esc clears search text before closing the HUD panel.
        #expect(WorkspaceKeyDecision.decideEscape(surface: .hud, state: searchFocusedState) == .clearSearchText)
        #expect(WorkspaceEscapeAction.clearSearchText.consumesTransientOverlay)
    }
}
