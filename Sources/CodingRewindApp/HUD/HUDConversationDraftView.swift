// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class HUDConversationDraftView: RewindView, NSTextViewDelegate {
    private typealias IDs = AXID.Draft
    private lazy var editor = DraftPromptTextView(delegate: self) { [weak self] in
        guard let coordinator = self?.coordinator, !coordinator.isLaunchingConversation else { return }
        coordinator.dismissConversationDraft()
    }
    private let picker = NSPopUpButton()
    private let archive = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let heading = RewindUI.label("", size: 12, weight: .semibold)
    private let subtitle = RewindUI.caption("")
    private let reset = RewindButton("", id: IDs.reset, role: .secondary) {}
    private let close = RewindButton("", id: IDs.close, symbol: "xmark") {}
    private let back = RewindButton("", id: IDs.cancel, role: .secondary) {}
    private let primary = RewindButton("", role: .primary) {}
    private let secondary = RewindButton("", role: .secondary) {}
    private var modes: [ConversationPromptMode: RewindButton] = [:]
    private weak var coordinator: AppCoordinator?
    private var replacingText = false

    private func build() {
        identified(IDs.container, role: .group)
        subtitle.setContentCompressionResistancePriority(.init(740), for: .horizontal)
        let top = NSStackView.row([RewindUI.symbol("square.and.pencil"),
                                   NSStackView.column([heading, subtitle], spacing: 1), NSView.spring()])
        for mode in ConversationPromptMode.allCases {
            let button = RewindButton("", id: IDs.mode(mode), role: .chip) { [weak self] in
                self?.coordinator?.selectConversationDraftMode(mode)
            }
            top.addArrangedSubview(button)
            modes[mode] = button
        }
        reset.invoke = { [weak self] in self?.coordinator?.resetConversationDraft() }
        close.invoke = { [weak self] in self?.coordinator?.dismissConversationDraft() }
        back.invoke = close.invoke
        top.addArrangedSubview(reset)
        top.addArrangedSubview(close)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.focusRingType = .exterior
        scroll.documentView = editor
        picker.controlSize = .small
        picker.addItems(withTitles: ConversationHost.allCases.map(\.displayName))
        picker.target = self
        picker.action = #selector(changeHost)
        archive.controlSize = .small
        archive.target = self
        archive.action = #selector(changeArchive)
        install(NSStackView.column([
            top, scroll, RewindUI.divider(), NSStackView.row([picker, archive, NSView.spring()], spacing: 10),
            NSStackView.row([back, NSView.spring(), secondary, primary], spacing: 8)
        ]))
    }

    func update(coordinator: AppCoordinator, draft: ConversationDraft, language: AppLanguage,
                onCommand: @escaping (AppCommand) -> Void) {
        self.coordinator = coordinator
        if subviews.isEmpty { build() }
        let host = coordinator.effectiveConversationHost
        let busy = coordinator.isLaunchingConversation
        heading.stringValue = AppStrings.draftComposerTitle(count: draft.cardIDs.count, in: language)
        subtitle.stringValue = AppStrings.draftComposerSubtitle(in: language)
        for (mode, button) in modes {
            button.title = AppStrings.draftPromptModeTitle(mode, in: language)
            button.select(draft.mode == mode)
            button.isEnabled = !busy
        }
        reset.title = AppStrings.draftResetButton(in: language)
        reset.setAccessibilityHelp(AppStrings.draftResetHelp(in: language))
        reset.isHidden = !draft.isEdited
        close.identified(IDs.close, label: AppStrings.draftCloseLabel(in: language))
        back.title = AppStrings.draftBackButton(in: language)
        editor.identified(IDs.editor, label: AppStrings.draftEditorAccessibilityLabel(in: language))
        editor.isEditable = !busy
        if !editor.hasMarkedText(), editor.string != draft.text {
            let location = min(editor.selectedRange().location, draft.text.utf16.count)
            replacingText = true
            editor.string = draft.text
            editor.undoManager?.removeAllActions()
            editor.setSelectedRange(.init(location: location, length: 0))
            replacingText = false
        }
        picker.identified(IDs.host, label: AppStrings.conversationHostLabel(in: language))
        picker.selectItem(withTitle: host.displayName)
        picker.isEnabled = !busy && coordinator.activeConversationHost == nil
        archive.title = AppStrings.archiveOnLaunchTitle(for: host, in: language)
        archive.identified(IDs.archiveOnLaunch, label: archive.title)
        archive.setAccessibilityHelp(AppStrings.archiveOnLaunchHelp(for: host, in: language))
        archive.state = coordinator.markSynthesizedOnLaunch ? .on : .off
        for button in [archive, reset, close, back] { button.isEnabled = !busy }

        for button in [primary, secondary] {
            let direct = (button === primary) == host.prefersDirectDraftAction
            let label = direct ? AppStrings.draftSendDirectButton(for: host, in: language)
                               : AppStrings.draftCopyAndWakeButton(hostName: host.displayName, in: language)
            button.configureAction(
                id: direct ? IDs.sendDirect : IDs.copyAndWake,
                title: button === primary ? label + "  ⌘↵" : label,
                label: label,
                help: direct ? AppStrings.draftSendDirectHelp(for: host, in: language)
                             : AppStrings.draftCopyAndWakeHelp(for: host, in: language),
                enabled: !busy && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) { onCommand(direct ? .sendConversationDraft : .copyDraftAndWakeHost) }
        }
    }

    @objc private func changeHost() {
        guard let host = ConversationHost.allCases.first(where: { $0.displayName == picker.titleOfSelectedItem }) else { return }
        coordinator?.selectConversationDraftHost(host)
    }

    @objc private func changeArchive() {
        coordinator?.setArchiveOnLaunch(archive.state == .on)
    }

    func textDidChange(_ notification: Notification) {
        guard !replacingText, !editor.hasMarkedText() else { return }
        coordinator?.updateConversationDraftText(editor.string)
    }
}
