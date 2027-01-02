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
    private var controls: HUDInspectorControls?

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
        let windowed = LibraryRendering.windowed
        let modeChanged = windowed != (controls != nil)
        if modeChanged {
            controls = windowed ? HUDInspectorControls() : nil
            if let controls {
                header.display([controls.top, controls.toolbar])
                details.display([controls.summary, controls.provenance.view])
            }
        }
        let changed = modeChanged || self.language != language
            || self.card.map { LibraryRendering.sameValue($0, card) } != true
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
        let date = card.createdAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(lang.locale))
        if let controls {
            controls.title.updateText("\(card.sourceTitle) · \(date)")
            controls.close.isHidden = !showsClose
            controls.close.setAccessibilityLabel(AppStrings.inspectorCloseLabel(in: lang))
            controls.close.invoke = { [weak self] in self?.actions?.close() }
            controls.edit.isHidden = actions?.updateMetadata == nil
            controls.edit.isEnabled = !locked
            controls.edit.updateTitle(AppStrings.inspectorEditMetadataButton(in: lang))
            controls.edit.setAccessibilityHelp(AppStrings.inspectorEditMetadataHelp(in: lang))
            controls.edit.invoke = { [weak self] in self?.toggleEditing() }
            controls.edit.contentTintColor = editor == nil ? nil : .controlAccentColor
            editButton = controls.edit
            controls.copy.updateTitle(AppStrings.copyClipTextMenu(in: lang))
            controls.copy.setAccessibilityHelp(AppStrings.inspectorCopyTextHelp(in: lang))
            controls.copy.invoke = { [weak self] in self?.actions?.copyText() }
            controls.export.isHidden = !card.hasOriginal
            controls.export.updateTitle(AppStrings.exportOriginal(in: lang))
            controls.export.invoke = { [weak self] in self?.actions?.exportOriginal() }
            controls.source.isHidden = card.sourceLocator == nil
            controls.source.updateTitle(card.sourceLocator.map { AppStrings.sourceActionButton(for: $0, in: lang) } ?? "")
            controls.source.invoke = { [weak self] in self?.actions?.sourceAction() }
            switch card.sourceLocator {
            case .antigravitySession:
                controls.wake.identified(IDs.wakeAntigravity).updateTitle(AppStrings.wakeAntigravityButton(in: lang))
                controls.wake.invoke = { [weak self] in self?.actions?.host.wakeAntigravity() }
                controls.wake.isHidden = false
            case .dshSession:
                controls.wake.identified(IDs.wakeDSH).updateTitle(AppStrings.wakeDSHButton(in: lang))
                controls.wake.invoke = { [weak self] in self?.actions?.host.wakeDSH() }
                controls.wake.isHidden = false
            default:
                controls.wake.isHidden = true
                controls.wake.invoke = {}
            }
            return
        }
        header.clearRows()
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
        let keywords = card.keywords.prefix(5).compactMap { keyword -> String? in
            let value = keyword.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "#" })
            return value.isEmpty ? nil : "#\(value)"
        }
        if let controls {
            controls.updateSummary(card, lang, placeNames, keywords)
            controls.notes?.removeFromSuperview()
            controls.notes = nil
        } else {
            buildSummary(card, lang, keywords)
        }
        let provenance = controls?.provenance ?? InspectorProvenance(.hudInspector)
        provenance.update(detailState: state, sessionID: card.effectiveSessionID(context: state.resolvedDetail?.context),
                          fallbackPrompt: nil, fullExcerptText: card.verbatimText, isTurnsExpanded: turnsExpanded,
                          onExpansionChange: { [weak self] in self?.turnsExpanded = $0 }, language: lang,
                          onCopySessionID: { [weak self] in self?.actions?.host.copySessionID($0) },
                          onRetry: { [weak self] in self?.actions?.retry() })
        if controls == nil { details.appendRow(provenance.view) }
        if let notes = state.resolvedDetail?.notes, !notes.isEmpty {
            let title = AppStrings.inspectorNotesHeading(count: notes.count, in: lang)
            let style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(lang.locale)
            let disclosure = RewindUI.disclosure(title, id: IDs.toggleNotes, expanded: notesExpanded,
                                                  changed: { [weak self] in self?.notesExpanded = $0 }) {
                notes.map { RewindUI.message("\($0.author) · \($0.createdAt.formatted(style))", text: $0.content) }
            }
            controls?.notes = disclosure
            details.appendRow(disclosure)
        }
    }

    private func buildSummary(_ card: RewindCard, _ lang: AppLanguage, _ keywords: [String]) {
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
        if !keywords.isEmpty {
            summary.appendRow(RewindUI.label(keywords.joined(separator: "  "), size: 10.5, color: .secondaryLabelColor, lines: 2))
        }
        if summary.arrangedSubviews.count == 1 { summary.appendRow(RewindUI.caption(card.sourceTitle)) }
        details.appendRow(summary.surface(.controlAccentColor, opacity: 0.07))
    }
}

@MainActor
private final class HUDInspectorControls {
    private typealias ID = AXID.HUD.Inspector
    let title = RewindUI.label("", size: 11, weight: .semibold)
    let close = RewindButton("", id: ID.close, symbol: "xmark") {}
    lazy var top = NSStackView.row([title, NSView.spring(), close])
    let edit = RewindButton("", id: ID.editMetadata) {}
    let copy = RewindButton("", id: ID.copyText) {}
    let export = RewindButton("", id: ID.exportOriginal) {}
    let source = RewindButton("", id: ID.sourceAction) {}
    let wake = RewindButton("") {}
    lazy var toolbar = NSScrollView.scrolling(NSStackView.row([edit, copy, export, source, wake], spacing: 8), horizontal: true)
    let provenance = InspectorProvenance(.hudInspector)
    var notes: NSView?

    private let heading = RewindUI.label("", size: 11, weight: .semibold, color: .controlAccentColor)
    private let platform = RewindUI.caption("")
    private let name = RewindUI.label("", size: 13, weight: .semibold, lines: 0, selectable: true)
    private let session = RewindUI.label("", lines: 0, selectable: true)
    private let context = RewindUI.label("", lines: 0, selectable: true)
    private let keywords = RewindUI.label("", size: 10.5, color: .secondaryLabelColor, lines: 2)
    private let fallback = RewindUI.caption("")
    private let badges = NSStackView.row()
    private var labels: [NSTextField] = []
    private lazy var places = NSScrollView.scrolling(badges, horizontal: true)
    lazy var summary = NSStackView.column([
        NSStackView.row([RewindUI.symbol("text.bubble.fill"), heading, NSView.spring(), platform]),
        name, session, context, places, keywords, fallback
    ], spacing: 5).surface(.controlAccentColor, opacity: 0.07)

    func updateSummary(_ card: RewindCard, _ lang: AppLanguage, _ names: [String], _ tags: [String]) {
        heading.updateText(AppStrings.paletteContextCardHeading(in: lang))
        platform.updateText("#\(card.sourcePlatform)")
        name.showText(card.title)
        session.showText(card.sessionTopic.flatMap { $0.isEmpty ? nil : "\(AppStrings.metadataSessionLabel(in: lang))  \($0)" })
        context.showText(card.contextSummary)
        keywords.showText(tags.joined(separator: "  "))
        while labels.count > names.count {
            badges.arrangedSubviews.last?.removeFromSuperview()
            labels.removeLast()
        }
        for (index, text) in names.enumerated() {
            if index == labels.count {
                let label = RewindUI.caption(text)
                labels.append(label)
                badges.addArrangedSubview(label.surface(.controlAccentColor, opacity: 0.12, inset: 3))
            } else {
                labels[index].updateText(text)
            }
        }
        places.isHidden = names.isEmpty
        let empty = name.isHidden && session.isHidden && context.isHidden && places.isHidden && keywords.isHidden
        fallback.showText(empty ? card.sourceTitle : nil)
    }
}
