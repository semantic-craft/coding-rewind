// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibraryInspectorColumnView: RewindView {
    private typealias ID = AXID.Library.Inspector
    private let rows = NSStackView.column(spacing: 12)
    private lazy var scroll = NSScrollView.scrolling(rows.padded(15))
    private let note = RewindField()
    private let add = RewindButton("", id: ID.addNote, role: .secondary) {}
    private lazy var input = NSStackView.row([note, add])
    private var editor: SnippetMetadataEditorView?
    private var currentID: String?
    private var turnsExpanded = true

    func update(_ context: LibraryContext) {
        if subviews.isEmpty {
            identified(ID.container, role: .group)
            install(scroll)
        }
        let c = context.coordinator
        let p = context.projection
        let lang = context.lang
        if currentID != p.inspectedItem?.id {
            currentID = p.inspectedItem?.id
            editor = nil
            note.stringValue = ""
            scroll.contentView.scroll(to: .zero)
        }
        guard let item = p.inspectedItem else {
            rows.display([RewindUI.symbol("sidebar.right", size: 26),
                          RewindUI.label(AppStrings.libraryEmptyInspectorHint(in: lang), color: .secondaryLabelColor, lines: 0)])
            return
        }
        let id = item.id
        let locked = c.isCardLocked(id)
        if locked { editor = nil }
        let host = ClipHostActions.live(coordinator: c)
        let edit = RewindButton(AppStrings.inspectorEditMetadataButton(in: lang), id: ID.editMetadata,
                                help: AppStrings.libraryEditMetadataHelp(in: lang)) { [weak self] in
            guard let self else { return }
            editor = editor == nil ? SnippetMetadataEditorView() : nil
            update(context)
        }
        edit.select(editor != nil)
        var sections: [NSView] = [NSStackView.row([RewindUI.label(item.title, size: 15, weight: .semibold, lines: 0, selectable: true),
                                                   NSView.spring(), edit.enabled(!locked)])]
        if let editor {
            editor.update(initialDraft: .init(item: item), isDisabled: locked, language: lang, namespace: .libraryInspector,
                          onSave: { [weak self] patch in
                self?.editor = nil
                self?.update(context)
                context.dispatch(.updateMetadata(clipID: id, patch: patch))
            }, onCancel: { [weak self] in
                self?.editor = nil
                self?.update(context)
            })
            sections.append(editor)
        } else {
            let metadata = NSStackView.column(spacing: 4)
            func line(_ label: String, _ value: String?) {
                guard let value, !value.isEmpty else { return }
                metadata.appendRow(RewindUI.label(label + "  " + value, lines: 0, selectable: true))
            }
            line(AppStrings.metadataSessionLabel(in: lang), item.sessionTopic)
            line(AppStrings.metadataContextLabel(in: lang), item.contextSummary)
            line(AppStrings.metadataKeywordsLabel(in: lang), item.keywords.joined(separator: ", "))
            line(AppStrings.metadataCustomTagsLabel(in: lang), item.customTags.map { "#" + $0 }.joined(separator: " "))
            if !metadata.arrangedSubviews.isEmpty { sections.append(metadata.surface()) }
        }
        let badges = NSStackView.row([context.source(item.source, item.sourcePlatform), RewindUI.caption(item.sourceTitle), NSView.spring()])
        if let role = item.role { badges.addArrangedSubview(context.role(role, id: ID.rolePill)) }
        if let color = item.color {
            badges.addArrangedSubview(RewindUI.label(AppStrings.snippetColorName(color, in: lang), size: 10, color: color.tint)
                .identified(ID.colorPill))
        }
        badges.addArrangedSubview(RewindUI.caption(AppStrings.snippetStatusBadge(item.status, in: lang)))
        sections.append(badges)
        let places = NSStackView.row()
        if !item.places.isEmpty { places.addArrangedSubview(context.chips(item, namespace: .libraryInspector)) }
        places.addArrangedSubview(NSView.spring())
        places.addArrangedSubview(context.button(AppStrings.libraryChoosePlaceButton(in: lang), ID.choosePlace,
                                                .openPlacePicker(clipIDs: [id]), role: .secondary))
        sections.append(places)
        if item.hasOriginal {
            sections.append(context.button(AppStrings.exportOriginal(in: lang), ID.exportOriginal, .exportOriginal(clipID: id), role: .secondary))
        }
        if let locator = item.sourceLocator {
            let actions = NSStackView.row([context.button(AppStrings.sourceActionButton(for: locator, in: lang),
                                                         ID.sourceAction, .triggerSourceAction(item), role: .secondary)])
            if case .antigravitySession = locator {
                actions.addArrangedSubview(RewindButton(AppStrings.wakeAntigravityButton(in: lang), id: ID.wakeAntigravity,
                                                        action: host.wakeAntigravity))
            } else if case .dshSession(let sid) = locator {
                actions.addArrangedSubview(RewindButton(AppStrings.wakeDSHButton(in: lang), id: ID.wakeDSH, action: host.wakeDSH))
                actions.addArrangedSubview(RewindButton(AppStrings.copySessionIDButton(in: lang), id: ID.copySessionID) {
                    host.copySessionID(sid)
                })
            }
            sections.append(NSScrollView.scrolling(actions, horizontal: true))
        }
        let archived = item.status == .synthesized
        if let peer = item.supersededBy, let title = peer.peerTitle {
            let banner = NSStackView.column([RewindUI.label(AppStrings.librarySupersededBannerText(title, in: lang), lines: 0)])
            if let reason = peer.rationale, !reason.isEmpty { banner.appendRow(RewindUI.label(reason, lines: 0)) }
            let actions = NSStackView.row([context.button(AppStrings.libraryViewSupersedingClipButton(in: lang),
                                                         ID.supersededView, .focusClip(peer.peerID)), NSView.spring()])
            if !archived {
                actions.addArrangedSubview(context.button(AppStrings.libraryArchiveButton(in: lang), ID.supersededArchive,
                                                          .archiveClips([id])).enabled(!locked))
            }
            banner.appendRow(actions)
            sections.append(banner.surface(.systemOrange, opacity: 0.1).identified(ID.supersededBanner, role: .group))
        }
        sections.append(RewindUI.divider())
        sections.append(NSStackView.row([RewindUI.caption(AppStrings.libraryVerbatimExcerptLabel(in: lang)), NSView.spring(),
            RewindButton(AppStrings.libraryCopyExcerptButton(in: lang), id: ID.copyExcerpt) { c.copyClipText(item.verbatimMarkdown) }]))
        sections.append(context.excerpt(item, lines: 0).surface())
        let detail = p.inspectedDetailState.resolvedDetail
        let provenance = ClipProvenanceSectionView()
        provenance.update(detailState: p.inspectedDetailState, sessionID: item.sourceLocator?.sessionID ?? detail?.context?.sessionID,
            fallbackPrompt: item.precedingPromptEyebrow, fullExcerptText: nil, isTurnsExpanded: turnsExpanded,
            onExpansionChange: { [weak self] in self?.turnsExpanded = $0 }, language: lang,
            namespace: .libraryInspector, style: .libraryBoxed, onCopySessionID: host.copySessionID,
            onRetry: { c.reloadCardDetail(id: id) })
        sections.append(provenance)
        let notes = detail?.notes ?? []
        sections.append(RewindUI.caption(AppStrings.libraryNotesSectionLabel(notes.count, in: lang)))
        for entry in notes {
            let date = entry.createdAt.formatted(.dateTime.month().day().hour().minute().locale(lang.locale))
            sections.append(RewindUI.message(entry.author + " · " + date, text: entry.content))
        }
        note.configure(AppStrings.libraryNotePlaceholder(in: lang), id: ID.noteField)
        add.title = AppStrings.libraryAddNoteButton(in: lang)
        note.change = { [weak add] in add?.isEnabled = !locked && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        note.change?(note.stringValue)
        add.invoke = { [weak self] in
            guard let self, !c.isCardLocked(id), add.isEnabled else { return }
            context.dispatch(.appendNote(clipID: id, text: note.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)))
            note.stringValue = ""
            add.isEnabled = false
        }
        note.submit = add.invoke
        sections.append(input)
        if !item.resolvedLinks.isEmpty { sections.append(links(item, context, locked)) }
        let related = p.relatedPlaceItems
        if !related.isEmpty {
            sections.append(NSStackView.row([RewindUI.caption(AppStrings.libraryRelatedClipsLabel(related.count, in: lang)), NSView.spring(),
                context.button(AppStrings.libraryMergeStartChatButton(in: lang), ID.mergeStartChat,
                               .stageAndOpenHandoff(clipIDs: [id] + related.map(\.id)), role: .secondary)]))
            for peer in related {
                let symbol = c.checkedCardIDs.contains(peer.id) ? "checkmark.circle.fill" : "doc.text"
                sections.append(NSStackView.row([context.button(peer.title, ID.related(peer.id), .focusClip(peer.id), symbol: symbol),
                    NSView.spring(), RewindUI.caption(peer.createdAt.formatted(.dateTime.month().day().locale(lang.locale)))]))
            }
        }
        let archive = archived ? AppStrings.libraryUnarchiveButton(in: lang) : AppStrings.libraryArchiveButton(in: lang)
        sections.append(RewindUI.divider())
        sections.append(NSStackView.row([
            context.button(archive, ID.archive, archived ? .unarchiveClips([id]) : .archiveClips([id]), role: .secondary).enabled(!locked),
            NSView.spring(),
            context.button(AppStrings.libraryDeleteButton(in: lang), ID.delete, .requestDelete([id], immediate: false),
                           role: .secondary).enabled(!locked)
        ]))
        rows.display(sections)
    }

    private func links(_ item: LibraryClipItem, _ context: LibraryContext, _ locked: Bool) -> NSView {
        let lang = context.lang
        let links = item.resolvedLinks
        let peers = links.filter { !$0.isDangling }.map(\.peerID)
        let header = NSStackView.row([RewindUI.caption(AppStrings.libraryKnowledgeLinksLabel(links.count, in: lang)), NSView.spring()])
        if !peers.isEmpty {
            header.addArrangedSubview(context.button(AppStrings.libraryMergeStartChatButton(in: lang), ID.linksStartChat,
                                                   .stageAndOpenHandoff(clipIDs: [item.id] + peers), role: .secondary))
        }
        let column = NSStackView.column([header])
        for link in links {
            let title = AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: link.direction, in: lang)
            let peer = link.peerTitle ?? AppStrings.libraryDanglingLinkTitle(link.peerID, in: lang)
            let focus = context.button(title + " · " + peer, ID.linkFocus(link.id), .focusClip(link.peerID), symbol: link.kind.symbolName)
            focus.contentTintColor = link.kind.tint
            let row = NSStackView.row([focus.enabled(!link.isDangling), NSView.spring()])
            if !link.isDangling {
                row.addArrangedSubview(RewindUI.icon("rectangle.split.2x1", AppStrings.libraryCompareWithPeerHelp(in: lang),
                    ID.linkCompare(link.id)) { context.dispatch(.openCompareBench([item.id, link.peerID])) })
            }
            row.addArrangedSubview(RewindUI.icon("minus.circle", AppStrings.libraryRemoveLinkHelp(in: lang), ID.linkRemove(link.id)) {
                let outgoing = link.direction == .outgoing
                context.dispatch(.removeLink(sourceID: outgoing ? item.id : link.peerID,
                                             targetID: outgoing ? link.peerID : item.id, kind: link.kind))
            }.enabled(!locked))
            column.appendRow(row)
            if let rationale = link.rationale, !rationale.isEmpty { column.appendRow(RewindUI.label(rationale, lines: 0)) }
        }
        return column.identified(ID.knowledgeLinks, role: .group)
    }
}
