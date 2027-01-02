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
    private var controls: InspectorControls?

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
            turnsExpanded = true
            editor = nil
            note.stringValue = ""
            scroll.contentView.scroll(to: .zero)
        }
        guard let item = p.inspectedItem else {
            controls = nil
            rows.display([RewindUI.symbol("sidebar.right", size: 26),
                          RewindUI.label(AppStrings.libraryEmptyInspectorHint(in: lang), color: .secondaryLabelColor, lines: 0)])
            return
        }
        let id = item.id
        let locked = c.isCardLocked(id)
        if locked { editor = nil }
        let host = ClipHostActions.live(coordinator: c)
        let live = LibraryRendering.windowed ? (controls ?? InspectorControls()) : nil
        controls = live
        let edit = live?.edit ?? RewindButton("", id: ID.editMetadata) {}
        edit.updateTitle(AppStrings.inspectorEditMetadataButton(in: lang))
        edit.setAccessibilityHelp(AppStrings.libraryEditMetadataHelp(in: lang))
        edit.invoke = { [weak self] in
            guard let self else { return }
            editor = editor == nil ? SnippetMetadataEditorView() : nil
            update(context)
        }
        edit.isEnabled = !locked
        edit.select(editor != nil)
        var sections: [NSView] = []
        if let live {
            live.title.updateText(item.title)
            sections.append(live.header)
        } else {
            sections.append(NSStackView.row([RewindUI.label(item.title, size: 15, weight: .semibold, lines: 0, selectable: true),
                                             NSView.spring(), edit]))
        }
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
        } else if let live {
            if let metadata = live.metadata(item, lang) { sections.append(metadata) }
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
        if let live {
            live.updateActions(item, context, host, locked)
            sections.append(contentsOf: [live.badges, live.places, live.export, live.actions])
        } else {
            sections.append(contentsOf: actionRows(item, context, host))
        }
        let archived = item.status == .synthesized
        let rebuild = live == nil || live?.item?.id != id || live?.language != lang || live?.locked != locked
        if rebuild || live?.item?.supersededBy != item.supersededBy || live?.item?.status != item.status {
            let banner = supersededBanner(item, context, locked)
            live?.banner = banner
            if let banner { sections.append(banner) }
        } else if let banner = live?.banner { sections.append(banner) }
        if let live {
            sections.append(contentsOf: [live.beforeExcerpt, live.copyRow, live.excerptBox])
        } else {
            sections.append(RewindUI.divider())
            sections.append(NSStackView.row([RewindUI.caption(AppStrings.libraryVerbatimExcerptLabel(in: lang)), NSView.spring(),
                RewindButton(AppStrings.libraryCopyExcerptButton(in: lang), id: ID.copyExcerpt) { c.copyClipText(item.verbatimMarkdown) }]))
            sections.append(context.excerpt(item, lines: 0).surface())
        }
        let detail = p.inspectedDetailState.resolvedDetail
        let provenance = live?.provenance ?? InspectorProvenance(.libraryInspector)
        if rebuild || live?.detail != p.inspectedDetailState || live?.item?.sourceLocator != item.sourceLocator
            || live?.item?.precedingPromptEyebrow != item.precedingPromptEyebrow {
            provenance.update(detailState: p.inspectedDetailState, sessionID: item.sourceLocator?.sessionID ?? detail?.context?.sessionID,
                fallbackPrompt: item.precedingPromptEyebrow, fullExcerptText: nil, isTurnsExpanded: turnsExpanded,
                onExpansionChange: { [weak self] in self?.turnsExpanded = $0 }, language: lang,
                onCopySessionID: host.copySessionID, onRetry: { c.reloadCardDetail(id: id) })
        }
        sections.append(provenance.view)
        let notes = detail?.notes ?? []
        let caption = live?.noteCount ?? RewindUI.caption("")
        caption.updateText(AppStrings.libraryNotesSectionLabel(notes.count, in: lang))
        sections.append(caption)
        let previous = live?.detail?.resolvedDetail?.notes ?? []
        let messages = notes.enumerated().map { index, entry -> NSView in
            if let live, live.language == lang, previous.indices.contains(index), entry == previous[index] {
                return live.messages[index]
            }
            let date = entry.createdAt.formatted(LibraryDates.timestamp(lang))
            return RewindUI.message(entry.author + " · " + date, text: entry.content)
        }
        live?.messages = messages
        sections.append(contentsOf: messages)
        if live?.language != lang { note.configure(AppStrings.libraryNotePlaceholder(in: lang), id: ID.noteField) }
        add.updateTitle(AppStrings.libraryAddNoteButton(in: lang))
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
        if let live {
            if rebuild || live.item?.resolvedLinks != item.resolvedLinks {
                live.links = item.resolvedLinks.isEmpty ? nil : links(item, context, locked)
            }
            if let links = live.links { sections.append(links) }
            sections.append(contentsOf: live.related(id, context))
            sections.append(contentsOf: [live.beforeFooter, live.footer])
            live.item = item
            live.language = lang
            live.locked = locked
            live.detail = p.inspectedDetailState
            // Only insert/remove rows for structural changes (editor, links, notes, etc.).
            if !rows.arrangedSubviews.elementsEqual(sections, by: { $0 === $1 }) { rows.display(sections) }
            return
        }
        if !item.resolvedLinks.isEmpty { sections.append(links(item, context, locked)) }
        let related = p.relatedPlaceItems
        if !related.isEmpty {
            sections.append(NSStackView.row([RewindUI.caption(AppStrings.libraryRelatedClipsLabel(related.count, in: lang)), NSView.spring(),
                context.button(AppStrings.libraryMergeStartChatButton(in: lang), ID.mergeStartChat,
                               .stageAndOpenHandoff(clipIDs: [id] + related.map(\.id)), role: .secondary)]))
            for peer in related {
                let symbol = c.selection(for: peer.id).checked ? "checkmark.circle.fill" : "doc.text"
                sections.append(NSStackView.row([context.button(peer.title, ID.related(peer.id), .focusClip(peer.id), symbol: symbol),
                    NSView.spring(), RewindUI.caption(peer.createdAt.formatted(LibraryDates.day(lang)))]))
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

    private func actionRows(_ item: LibraryClipItem, _ context: LibraryContext, _ host: ClipHostActions) -> [NSView] {
        let lang = context.lang
        let id = item.id
        var sections: [NSView] = []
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
        return sections
    }

    private func supersededBanner(_ item: LibraryClipItem, _ context: LibraryContext, _ locked: Bool) -> NSView? {
        let lang = context.lang
        let id = item.id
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
            return banner.surface(.systemOrange, opacity: 0.1).identified(ID.supersededBanner, role: .group)
        }
        return nil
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

@MainActor
private final class InspectorControls {
    private typealias ID = AXID.Library.Inspector
    var item: LibraryClipItem?
    var language: AppLanguage?
    var detail: CardDetailLoadState?
    var locked = false
    var banner: NSView?
    var links: NSView?
    var messages: [NSView] = []

    let title = RewindUI.label("", size: 15, weight: .semibold, lines: 0, selectable: true)
    let edit = RewindButton("", id: ID.editMetadata) {}
    lazy var header = NSStackView.row([title, NSView.spring(), edit])
    private let fields = (0..<4).map { _ in RewindUI.label("", lines: 0, selectable: true) }
    private lazy var metadataBox = NSStackView.column(fields, spacing: 4).surface()
    private let sourceIcon = RewindUI.symbol("doc.text", size: 10)
    private let source = RewindUI.caption("")
    private let sourceTitle = RewindUI.caption("")
    private let roleIcon = RewindUI.symbol("text.quote", size: 10)
    private let roleName = RewindUI.label("", size: 10, weight: .medium)
    private lazy var role = NSStackView.row([roleIcon, roleName], spacing: 3).identified(ID.rolePill, role: .group)
    private let color = RewindUI.label("", size: 10).identified(ID.colorPill)
    private let status = RewindUI.caption("")
    lazy var badges = NSStackView.row([NSStackView.row([sourceIcon, source], spacing: 3), sourceTitle,
                                       NSView.spring(), role, color, status])
    private let chips = NSStackView.row(spacing: 4)
    private var placeChips: [(box: NSBox, label: NSTextField, remove: RewindButton)] = []
    private let choose = RewindButton("", id: ID.choosePlace, role: .secondary) {}
    lazy var places = NSStackView.row([chips, NSView.spring(), choose])
    let export = RewindButton("", id: ID.exportOriginal, role: .secondary) {}
    private let open = RewindButton("", id: ID.sourceAction, role: .secondary) {}
    private let wake = RewindButton("") {}
    private let copyID = RewindButton("", id: ID.copySessionID) {}
    lazy var actions = NSScrollView.scrolling(NSStackView.row([open, wake, copyID]), horizontal: true)
    let beforeExcerpt = RewindUI.divider()
    private let excerptTitle = RewindUI.caption("")
    private let copy = RewindButton("", id: ID.copyExcerpt) {}
    lazy var copyRow = NSStackView.row([excerptTitle, NSView.spring(), copy])
    private let excerpt = RewindUI.label("", size: 12, lines: 0, selectable: true)
    lazy var excerptBox = excerpt.surface()
    let provenance = InspectorProvenance(.libraryInspector)
    let noteCount = RewindUI.caption("")
    private let relatedCount = RewindUI.caption("")
    private let merge = RewindButton("", id: ID.mergeStartChat, role: .secondary) {}
    private lazy var relatedHeader = NSStackView.row([relatedCount, NSView.spring(), merge])
    private var peers: [(row: NSStackView, button: RewindButton, date: NSTextField)] = []
    let beforeFooter = RewindUI.divider()
    private let archive = RewindButton("", id: ID.archive, role: .secondary) {}
    private let delete = RewindButton("", id: ID.delete, role: .secondary) {}
    lazy var footer = NSStackView.row([archive, NSView.spring(), delete])

    func metadata(_ item: LibraryClipItem, _ lang: AppLanguage) -> NSView? {
        let values: [(String, String?)] = [(AppStrings.metadataSessionLabel(in: lang), item.sessionTopic),
                      (AppStrings.metadataContextLabel(in: lang), item.contextSummary),
                      (AppStrings.metadataKeywordsLabel(in: lang), item.keywords.joined(separator: ", ")),
                      (AppStrings.metadataCustomTagsLabel(in: lang), item.customTags.map { "#" + $0 }.joined(separator: " "))]
        for (field, (label, value)) in zip(fields, values) {
            field.showText(value.flatMap { $0.isEmpty ? nil : label + "  " + $0 })
        }
        return fields.allSatisfy(\.isHidden) ? nil : metadataBox
    }

    private func updateBadges(_ item: LibraryClipItem, _ lang: AppLanguage) {
        let symbol: String = switch item.source {
        case .geminiWeb: "sparkles"
        case .antigravity: "bolt.horizontal.circle"
        case .chatGPTApp: "bubble.left.and.bubble.right"
        case .x: "at"
        case nil: "doc.text"
        }
        sourceIcon.image = RewindUI.symbolImage(symbol)
        source.updateText(AppStrings.librarySourceDisplayName(source: item.source, platform: item.sourcePlatform, in: lang))
        sourceTitle.updateText(item.sourceTitle)
        role.isHidden = item.role == nil
        if let value = item.role {
            let name = AppStrings.snippetRoleName(value, in: lang)
            role.setAccessibilityLabel(name)
            roleName.updateText(name)
            roleName.textColor = value.tint
            roleIcon.image = RewindUI.symbolImage(value.symbolName)
            roleIcon.contentTintColor = value.tint
        }
        color.showText(item.color.map { AppStrings.snippetColorName($0, in: lang) })
        color.textColor = item.color?.tint
        status.updateText(AppStrings.snippetStatusBadge(item.status, in: lang))
    }

    private func updatePlaces(_ item: LibraryClipItem, _ context: LibraryContext) {
        let namespace = AXID.PlaceChipNamespace.libraryInspector
        let id = item.id
        while placeChips.count > item.places.count { placeChips.removeLast().box.removeFromSuperview() }
        for (index, ref) in item.places.enumerated() {
            if index == placeChips.count {
                let label = RewindUI.label("", size: 10.5, weight: .medium)
                let remove = RewindButton("", symbol: "xmark") {}
                remove.controlSize = .mini
                remove.imagePosition = .imageOnly
                let box = NSStackView.row([label, remove], spacing: 2)
                    .surface(.controlAccentColor, opacity: 0.12, radius: 10, inset: 2)
                chips.addArrangedSubview(box)
                placeChips.append((box, label, remove))
            }
            let (box, label, remove) = placeChips[index]
            let name = context.coordinator.placeTitle(for: ref)
            label.updateText(name)
            box.identified(namespace.chip(snippetID: id, tag: ref.tag), role: .group)
            remove.identified(namespace.remove(snippetID: id, tag: ref.tag),
                              label: AppStrings.removePlaceLabel(title: name, in: context.lang))
            remove.invoke = { context.dispatch(.removePlace(clipID: id, ref: ref)) }
        }
        chips.isHidden = item.places.isEmpty
    }

    func updateActions(_ item: LibraryClipItem, _ context: LibraryContext, _ host: ClipHostActions, _ locked: Bool) {
        let lang = context.lang
        let id = item.id
        let c = context.coordinator
        updateBadges(item, lang)
        updatePlaces(item, context)
        choose.updateTitle(AppStrings.libraryChoosePlaceButton(in: lang))
        choose.invoke = { context.dispatch(.openPlacePicker(clipIDs: [id])) }
        export.isHidden = !item.hasOriginal
        export.updateTitle(AppStrings.exportOriginal(in: lang))
        export.invoke = { context.dispatch(.exportOriginal(clipID: id)) }
        actions.isHidden = item.sourceLocator == nil
        open.updateTitle(item.sourceLocator.map { AppStrings.sourceActionButton(for: $0, in: lang) } ?? "")
        open.invoke = { context.dispatch(.triggerSourceAction(item)) }
        switch item.sourceLocator {
        case .antigravitySession:
            wake.identified(ID.wakeAntigravity).updateTitle(AppStrings.wakeAntigravityButton(in: lang))
            wake.invoke = host.wakeAntigravity
            wake.isHidden = false
        case .dshSession:
            wake.identified(ID.wakeDSH).updateTitle(AppStrings.wakeDSHButton(in: lang))
            wake.invoke = host.wakeDSH
            wake.isHidden = false
        default:
            wake.isHidden = true
            wake.invoke = {}
        }
        if case .dshSession(let sid) = item.sourceLocator {
            copyID.updateTitle(AppStrings.copySessionIDButton(in: lang))
            copyID.invoke = { host.copySessionID(sid) }
            copyID.isHidden = false
        } else {
            copyID.isHidden = true
            copyID.invoke = {}
        }
        excerptTitle.updateText(AppStrings.libraryVerbatimExcerptLabel(in: lang))
        copy.updateTitle(AppStrings.libraryCopyExcerptButton(in: lang))
        copy.invoke = { c.copyClipText(item.verbatimMarkdown) }
        excerpt.font = item.isCodeDominant ? RewindUI.font(11.5, monospaced: true) : RewindUI.font(12)
        excerpt.updateText(item.verbatimMarkdown)
        let archived = item.status == .synthesized
        archive.updateTitle(archived ? AppStrings.libraryUnarchiveButton(in: lang) : AppStrings.libraryArchiveButton(in: lang))
        archive.isEnabled = !locked
        archive.invoke = { context.dispatch(archived ? .unarchiveClips([id]) : .archiveClips([id])) }
        delete.updateTitle(AppStrings.libraryDeleteButton(in: lang))
        delete.isEnabled = !locked
        delete.invoke = { context.dispatch(.requestDelete([id], immediate: false)) }
    }

    func related(_ id: String, _ context: LibraryContext) -> [NSView] {
        let related = context.projection.relatedPlaceItems
        let lang = context.lang
        guard !related.isEmpty else {
            peers.removeAll()
            merge.invoke = {}
            return []
        }
        relatedCount.updateText(AppStrings.libraryRelatedClipsLabel(related.count, in: lang))
        merge.updateTitle(AppStrings.libraryMergeStartChatButton(in: lang))
        let ids = [id] + related.map(\.id)
        merge.invoke = { context.dispatch(.stageAndOpenHandoff(clipIDs: ids)) }
        while peers.count > related.count { peers.removeLast() }
        for (index, peer) in related.enumerated() {
            if index == peers.count {
                let button = context.button("", ID.related(peer.id), .focusClip(peer.id))
                button.imagePosition = .imageLeading
                let date = RewindUI.caption("")
                peers.append((NSStackView.row([button, NSView.spring(), date]), button, date))
            }
            let (_, button, date) = peers[index]
            let symbol = context.coordinator.selection(for: peer.id).checked ? "checkmark.circle.fill" : "doc.text"
            button.identified(ID.related(peer.id)).updateTitle(peer.title)
            button.image = RewindUI.symbolImage(symbol)
            button.invoke = { context.dispatch(.focusClip(peer.id)) }
            date.updateText(peer.createdAt.formatted(LibraryDates.day(lang)))
        }
        return [relatedHeader] + peers.map(\.row)
    }
}
