// SPDX-License-Identifier: MIT

import AppKit
@testable import CodingRewindApp

extension NSView {
    func editableField(_ id: String) -> NSTextField? {
        guard let field = control(NSTextField.self, identifiedBy: id), field.isEditable else { return nil }
        return field
    }

    func control<T: NSControl>(_ type: T.Type, identifiedBy id: String) -> T? {
        if let control = self as? T, control.accessibilityIdentifier() == id { return control }
        for child in subviews {
            if let match = child.control(type, identifiedBy: id) { return match }
        }
        return nil
    }
}

@MainActor
func focusHUDSearchField(in panel: QuickPeekHUDPanel) -> Bool {
    panel.focusSearchField()
    guard let root = panel.contentView,
          let search = root.editableField(AXID.HUD.search),
          let editor = search.currentEditor() as? NSTextView else { return false }
    return editor === panel.firstResponder && editor.isDescendant(of: root)
}

@MainActor
func editTextField(_ field: NSTextField, in window: NSWindow, value: String) -> Bool {
    guard field.window === window, field.isEnabled, field.isEditable,
          window.makeFirstResponder(field),
          let editor = field.currentEditor() as? NSTextView,
          editor === window.firstResponder else { return false }
    editor.selectAll(nil)
    editor.insertText(value, replacementRange: editor.selectedRange())
    return editor.string == value
}
