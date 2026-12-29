// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

@MainActor
final class DraftPromptTextView: NSTextView {
    private var onCancel: (() -> Void)?

    convenience init(delegate: NSTextViewDelegate, onCancel: @escaping () -> Void) {
        self.init(frame: .zero)
        configurePlainEditor()
        self.delegate = delegate
        self.onCancel = onCancel
    }

    private var didRequestInitialFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !didRequestInitialFocus else { return }
        didRequestInitialFocus = true
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollRangeToVisible(NSRange(location: 0, length: 0))
        _ = window.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        let flags = WorkspaceKeyInput.relevantModifiers(for: event)
        let hadMarked = hasMarkedText()
        super.keyDown(with: event)
        if hadMarked, event.keyCode == 53, flags.isEmpty, hasMarkedText() {
            discardMarkedComposition()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              window?.firstResponder === self,
              !hasMarkedText() else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = WorkspaceKeyInput.relevantModifiers(for: event)
        guard let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        if flags == [.command] {
            switch key {
            case "a":
                selectAll(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "v":
                guard isEditable else { return false }
                pasteAsPlainText(nil)
                return true
            case "x":
                guard isEditable else { return false }
                cut(nil)
                return true
            case "z":
                guard isEditable else { return false }
                undoManager?.undo()
                return true
            default:
                break
            }
        } else if flags == [.command, .shift], key == "z" {
            guard isEditable else { return false }
            undoManager?.redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() {
            discardMarkedComposition()
            return
        }
        if let onCancel {
            onCancel()
        } else {
            super.cancelOperation(sender)
        }
    }

    func discardMarkedComposition() {
        inputContext?.discardMarkedText()
        if hasMarkedText() {
            let range = markedRange()
            if range.location != NSNotFound {
                setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: range)
            }
            unmarkText()
        }
    }
}
