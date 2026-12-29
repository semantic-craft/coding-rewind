// SPDX-License-Identifier: MIT

import AppKit
import TestSynchronization
@testable import CodingRewindApp

extension NSView {
    // Capture the submitted work without retaining the picker across unmount.
    func placePickerSubmission() -> Task<Void, Never>? {
        if let picker = self as? HUDPlacePickerView { return picker.submissionTask }
        for child in subviews {
            if let task = child.placePickerSubmission() { return task }
        }
        return nil
    }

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

/// Cross the queued observation delivery and then AppKit's layout pass.
@MainActor
func flushAppKitUpdates() async throws {
    try await nextMainTurn()
    for window in NSApplication.shared.windows where window.isVisible {
        window.contentView?.layoutSubtreeIfNeeded()
    }
}

/// Each advance releases exactly one scheduled poll, even if its owner was
/// cancelled. This exercises the post-suspension guard on close/termination.
@MainActor
final class ManualPoll {
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var intervals: [Duration] = []

    func wait(_ interval: Duration) async {
        intervals.append(interval)
        await withCheckedContinuation { pending = $0 }
    }

    func advance() {
        pending?.resume()
        pending = nil
    }
}
