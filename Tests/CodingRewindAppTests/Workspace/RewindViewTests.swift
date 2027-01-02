// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Testing
@testable import CodingRewindApp

extension AppShortcutsTests {
    @Test func nativeFieldDeliversAccessibilityEditsWithoutAFieldEditor() {
        let field = RewindField("Tags", id: "tags")
        var edits: [String] = []
        field.change = { edits.append($0) }
        field.setAccessibilityValue("#project/alpha")
        #expect(field.stringValue == "#project/alpha")
        #expect(edits == ["#project/alpha"])
    }

    @Test func metadataEditorRebasesCleanDraftWithoutClobberingLocalEdits() throws {
        let editor = SnippetMetadataEditorView()
        let ids = AXID.MetadataEditor.libraryInspector
        func update(_ draft: SnippetMetadataDraft) {
            editor.update(initialDraft: draft, isDisabled: false, language: .en,
                          namespace: ids, onSave: { _ in }, onCancel: {})
        }
        func button(_ id: String, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityIdentifier() == id { return button }
            let detached = (view as? NSStackView)?.detachedViews ?? []
            for child in view.subviews + detached {
                if let match = button(id, in: child) { return match }
            }
            return nil
        }

        update(.init(title: "Old", color: nil))
        let title = try #require(editor.editableField(ids.title))
        let clearColor = try #require(button(ids.clearColor, in: editor))
        let save = try #require(button(ids.save, in: editor))
        #expect(title.stringValue == "Old")
        #expect(clearColor.isHidden)
        #expect(!save.isEnabled)

        update(.init(title: "Saved", color: .purple))
        #expect(title.stringValue == "Saved")
        #expect(!clearColor.isHidden)
        #expect(!save.isEnabled)

        title.setAccessibilityValue("In Progress")
        #expect(save.isEnabled)
        update(.init(title: "Background", color: .rose))
        #expect(title.stringValue == "In Progress")
        #expect(save.isEnabled)
    }

    @Test func nativeMetadataFocusAndReturnSubmitOnlyValidatedChanges() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 380),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let editor = SnippetMetadataEditorView()
        var saved: [SnippetMetadataPatch] = []
        editor.update(initialDraft: .init(title: "Original"), isDisabled: false, language: .en,
                      namespace: .libraryInspector, onSave: { saved.append($0) }, onCancel: {})
        window.contentView = editor
        defer { window.contentView = nil }
        let title = try #require(editor.editableField("library.inspector.metadata.title"))
        #expect(title.accessibilityRole() == .textField)
        #expect(title.focusRingType != .none)
        let input = try #require(title.currentEditor() as? NSTextView)
        #expect(window.firstResponder === input)
        input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(saved.isEmpty)
        input.selectAll(nil)
        input.insertText("Revised", replacementRange: input.selectedRange())
        input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(saved == [SnippetMetadataPatch(title: "Revised")])
    }

    @Test(arguments: [2, 3], [AppLanguage.en, .zhHans])
    func untrustedGuideOffersAppDrag(minor: Int, language: AppLanguage) throws {
        let model = AccessibilityGuideModel(isTrusted: false, language: language,
                                            osVersion: .init(majorVersion: 27, minorVersion: minor, patchVersion: 0),
                                            appBundleURL: URL(fileURLWithPath: "/Applications/CodingRewind.app"))
        #expect(model.isOverridePane == (minor == 3))
        let guide = AccessibilityGuideView(model: model, onOpenSettings: {}, onResetApproval: {},
                                           onRevealInFinder: {}, onClose: {})
        let panel = NSPanel(contentRect: guide.bounds, styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.contentView = guide
        defer { panel.contentView = nil }
        guide.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let views = descendants(guide)
        let tile = try #require(views.first { $0 is NSDraggingSource && $0.accessibilityHelp() == model.appBundleURL.path })
        #expect(tile.bounds.height >= 38)
        let tileFrame = tile.convert(tile.bounds, to: guide)
        #expect(guide.bounds.contains(tileFrame))
        let actions = views.compactMap { $0 as? NSButton }
        #expect(actions.count == 3)
        for action in actions {
            let frame = action.convert(action.bounds, to: guide)
            #expect(guide.bounds.contains(frame))
            #expect(frame.maxY <= tileFrame.minY)
        }
    }

    @Test func nativeGuideObservesPermissionAndLanguageChanges() async throws {
        let model = AccessibilityGuideModel(isTrusted: false, language: .en,
                                            osVersion: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0),
                                            appBundleURL: URL(fileURLWithPath: "/Applications/CodingRewind.app"))
        var closed = false
        let guide = AccessibilityGuideView(model: model, onOpenSettings: {}, onResetApproval: {},
                                           onRevealInFinder: {}, onClose: { closed = true })
        func buttons(_ root: NSView) -> [NSButton] {
            root.subviews.flatMap { child -> [NSButton] in
                if let button = child as? NSButton { return [button] }
                return buttons(child)
            }
        }
        #expect(buttons(guide).contains { $0.title == "Reopen Settings" })
        model.language = .zhHans
        model.isTrusted = true
        for _ in 0..<10 where buttons(guide).count != 1 { await Task.yield() }
        let done = try #require(buttons(guide).first)
        #expect(buttons(guide).count == 1)
        #expect(done.title == "完成")
        #expect(done.accessibilityRole() == .button)
        done.performClick(nil)
        #expect(closed)
    }
}
