// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

@MainActor
struct HUDCardInspectorActions {
    let host: ClipHostActions
    let copyText: @MainActor () -> Void
    let sourceAction: @MainActor () -> Void
    let exportOriginal: @MainActor () -> Void
    let retry: @MainActor () -> Void
    let close: @MainActor () -> Void
    var updateMetadata: (@MainActor (SnippetMetadataPatch) -> Void)? = nil
    var editingMetadataChanged: (@MainActor (Bool) -> Void)? = nil
}

@MainActor
final class HUDCardInspectorView: RewindView {
    private typealias IDs = AXID.HUD.Inspector
    private let header = NSStackView.column(spacing: 3)
    private let body = NSStackView.column(spacing: 10)
    private let details = NSStackView.column(spacing: 10)
    private var card: RewindCard?
    private var language: AppLanguage?
    private var actions: HUDCardInspectorActions?
    private var editor: SnippetMetadataEditorView?
    private var turnsExpanded = true
    private var notesExpanded = true
    private var locked = false
    private var showsClose = false
    private var lastDetail: CardDetailLoadState?
    private var placeNames: [String] = []
    private weak var editButton: RewindButton?

    func update(card: RewindCard, detailState: CardDetailLoadState, language: AppLanguage,
                isLocked: Bool, showsCloseButton: Bool, placeTitle: (PlaceRef) -> String,
                actions: HUDCardInspectorActions) {
        if self.card == nil {
            identified(IDs.container, role: .group)
            let document = RewindView()
            body.appendRow(details)
            document.install(body, inset: 3)
            let scroll = NSScrollView.scrolling(document)
            install(NSStackView.column([header, RewindUI.divider(), scroll], spacing: 5)
                .surface(.controlBackgroundColor, opacity: 0.95, radius: 9))
        }
        let switched = self.card?.id != card.id
        if switched || isLocked || actions.updateMetadata == nil { finishEditing() }
        if switched {
            turnsExpanded = true
            notesExpanded = true
        }
        let names = card.places.map(placeTitle)
        let changed = self.card != card || self.language != language
        let refreshHeader = changed || locked != isLocked || showsClose != showsCloseButton
            || (self.actions?.updateMetadata == nil) != (actions.updateMetadata == nil)
        self.card = card
        self.language = language
        self.actions = actions
        locked = isLocked
        showsClose = showsCloseButton
        if refreshHeader { buildHeader(card, language) }
        if let editor { configure(editor, card, language) }
        if changed || lastDetail != detailState || names != placeNames {
            lastDetail = detailState
            placeNames = names
            buildDetails(card, detailState, language)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finishEditing() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func finishEditing() {
        guard let editor else { return }
        self.editor = nil
        editor.removeFromSuperview()
        editButton?.contentTintColor = nil
        actions?.editingMetadataChanged?(false)
    }

    private func toggleEditing() {
        guard let card, let language, !locked else { return }
        if editor != nil { return finishEditing() }
        actions?.editingMetadataChanged?(true)
        let editor = SnippetMetadataEditorView()
        self.editor = editor
        configure(editor, card, language)
        body.insertArrangedSubview(editor, at: 0)
        editor.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        editButton?.contentTintColor = .controlAccentColor
        layoutSubtreeIfNeeded()
        editor.scrollToVisible(NSRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func configure(_ editor: SnippetMetadataEditorView, _ card: RewindCard, _ language: AppLanguage) {
        editor.update(initialDraft: .init(card: card), isDisabled: locked, language: language,
                      namespace: .hudInspector, onSave: { [weak self] patch in
            self?.actions?.updateMetadata?(patch)
            self?.finishEditing()
        }, onCancel: { [weak self] in self?.finishEditing() })
    }

    private func buildHeader(_ card: RewindCard, _ lang: AppLanguage) {
        header.clearRows()
        let date = card.createdAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(lang.locale))
        let title = RewindUI.label("\(card.sourceTitle) · \(date)", size: 11, weight: .semibold)
        let top = NSStackView.row([title, NSView.spring()])
        if showsClose {
            let close = RewindButton("", id: IDs.close, symbol: "xmark") { [weak self] in self?.actions?.close() }
            close.identified(IDs.close, label: AppStrings.inspectorCloseLabel(in: lang))
            top.addArrangedSubview(close)
        }
        header.appendRow(top)
        let tools = NSStackView.row(spacing: 8)
        if actions?.updateMetadata != nil {
            let edit = RewindButton(AppStrings.inspectorEditMetadataButton(in: lang), id: IDs.editMetadata,
                                    help: AppStrings.inspectorEditMetadataHelp(in: lang)) { [weak self] in self?.toggleEditing() }
            edit.isEnabled = !locked
            editButton = edit
            tools.addArrangedSubview(edit)
        }
        tools.addArrangedSubview(RewindButton(AppStrings.copyClipTextMenu(in: lang), id: IDs.copyText,
                                              help: AppStrings.inspectorCopyTextHelp(in: lang)) { [weak self] in self?.actions?.copyText() })
        if card.hasOriginal {
            tools.addArrangedSubview(RewindButton(AppStrings.exportOriginal(in: lang), id: IDs.exportOriginal) { [weak self] in
                self?.actions?.exportOriginal()
            })
        }
        if let locator = card.sourceLocator {
            tools.addArrangedSubview(RewindButton(AppStrings.sourceActionButton(for: locator, in: lang), id: IDs.sourceAction) { [weak self] in
                self?.actions?.sourceAction()
            })
            if case .antigravitySession = locator {
                tools.addArrangedSubview(RewindButton(AppStrings.wakeAntigravityButton(in: lang), id: IDs.wakeAntigravity) { [weak self] in
                    self?.actions?.host.wakeAntigravity()
                })
            } else if case .dshSession = locator {
                tools.addArrangedSubview(RewindButton(AppStrings.wakeDSHButton(in: lang), id: IDs.wakeDSH) { [weak self] in
                    self?.actions?.host.wakeDSH()
                })
            }
        }
        header.appendRow(NSScrollView.scrolling(tools, horizontal: true))
    }

    private func buildDetails(_ card: RewindCard, _ state: CardDetailLoadState, _ lang: AppLanguage) {
        details.clearRows()
        let heading = RewindUI.label(AppStrings.paletteContextCardHeading(in: lang), size: 11, weight: .semibold, color: .controlAccentColor)
        let summary = NSStackView.column([NSStackView.row([
            RewindUI.symbol("text.bubble.fill"), heading, NSView.spring(), RewindUI.caption("#\(card.sourcePlatform)")
        ])], spacing: 5)
        if let title = card.title, !title.isEmpty {
            summary.appendRow(RewindUI.label(title, size: 13, weight: .semibold, lines: 0, selectable: true))
        }
        if let session = card.sessionTopic, !session.isEmpty {
            summary.appendRow(RewindUI.label("\(AppStrings.metadataSessionLabel(in: lang))  \(session)", lines: 0, selectable: true))
        }
        if let text = card.contextSummary, !text.isEmpty {
            summary.appendRow(RewindUI.label(text, lines: 0, selectable: true))
        }
        if !placeNames.isEmpty {
            let badges = placeNames.map { RewindUI.caption($0).surface(.controlAccentColor, opacity: 0.12, inset: 3) }
            summary.appendRow(NSScrollView.scrolling(NSStackView.row(badges), horizontal: true))
        }
        let keywords = card.keywords.prefix(5).compactMap { keyword -> String? in
            let value = keyword.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "#" })
            return value.isEmpty ? nil : "#\(value)"
        }
        if !keywords.isEmpty {
            summary.appendRow(RewindUI.label(keywords.joined(separator: "  "), size: 10.5, color: .secondaryLabelColor, lines: 2))
        }
        if summary.arrangedSubviews.count == 1 { summary.appendRow(RewindUI.caption(card.sourceTitle)) }
        details.appendRow(summary.surface(.controlAccentColor, opacity: 0.07))
        let provenance = ClipProvenanceSectionView()
        provenance.update(detailState: state, sessionID: card.effectiveSessionID(context: state.resolvedDetail?.context),
                          fallbackPrompt: nil, fullExcerptText: card.verbatimText, isTurnsExpanded: turnsExpanded,
                          onExpansionChange: { [weak self] in self?.turnsExpanded = $0 }, language: lang,
                          namespace: .hudInspector, style: .hudCompact,
                          onCopySessionID: { [weak self] in self?.actions?.host.copySessionID($0) },
                          onRetry: { [weak self] in self?.actions?.retry() })
        details.appendRow(provenance)
        if let notes = state.resolvedDetail?.notes, !notes.isEmpty {
            let title = AppStrings.inspectorNotesHeading(count: notes.count, in: lang)
            let style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(lang.locale)
            details.appendRow(RewindUI.disclosure(title, id: IDs.toggleNotes, expanded: notesExpanded,
                                                  changed: { [weak self] in self?.notesExpanded = $0 }) {
                notes.map { RewindUI.message("\($0.author) · \($0.createdAt.formatted(style))", text: $0.content) }
            })
        }
    }
}
