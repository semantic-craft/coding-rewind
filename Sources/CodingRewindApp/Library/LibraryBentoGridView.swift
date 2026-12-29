// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

extension LibraryContext {
    private typealias ID = AXID.Library

    func source(_ kind: CaptureSourceKind?, _ platform: String) -> NSView {
        let symbol: String = switch kind {
        case .geminiWeb: "sparkles"
        case .antigravity: "bolt.horizontal.circle"
        case .chatGPTApp: "bubble.left.and.bubble.right"
        case .x: "at"
        case nil: "doc.text"
        }
        return NSStackView.row([RewindUI.symbol(symbol, size: 10),
            RewindUI.caption(AppStrings.librarySourceDisplayName(source: kind, platform: platform, in: lang))], spacing: 3)
    }

    func role(_ role: SnippetRole, id: String) -> NSView {
        let name = AppStrings.snippetRoleName(role, in: lang)
        return NSStackView.row([RewindUI.symbol(role.symbolName, size: 10, color: role.tint),
            RewindUI.label(name, size: 10, weight: .medium, color: role.tint)], spacing: 3)
            .identified(id, label: name, role: .group)
    }

    func excerpt(_ item: LibraryClipItem, lines: Int) -> NSTextField {
        let preview = lines > 0 && !item.codePreviewLines.isEmpty ? item.codePreviewLines : item.verbatimMarkdown
        let label = RewindUI.label(preview, size: 12, lines: lines, selectable: lines == 0)
        if item.isCodeDominant { label.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular) }
        return label
    }

    func card(_ item: LibraryClipItem, id: String, content: NSView, onPress: (() -> Void)? = nil) -> ClipSurface {
        framedCard(item, id: id, content: content, onPress: onPress).view
    }

    func updateCardStyle(_ box: NSBox, clipID: String) {
        let checked = coordinator.selection(for: clipID).checked
        box.fillColor = checked ? NSColor.controlAccentColor.withAlphaComponent(0.09) : .textBackgroundColor
        box.borderColor = focused == clipID ? .controlAccentColor : .separatorColor
    }

    func framedCard(_ item: LibraryClipItem, id: String, content: NSView,
                    onPress: (() -> Void)? = nil) -> (view: ClipSurface, box: NSBox) {
        let focus: () -> Void = { [coordinator] in
            Task { await coordinator.handleLibraryIntent(.focusClip(item.id)) }
        }
        let view = ClipSurface(onPress: onPress ?? focus).identified(id, role: .group)
        let box = content.surface(radius: 10, inset: 11)
        updateCardStyle(box, clipID: item.id)
        view.install(box)
        if let tint = item.color?.tint { view.addStripe(tint) }
        return (view, box)
    }

    func tensionHeader(_ tension: KnowledgeTension, reading: Bool) -> NSView {
        let id = tension.id
        let related = tension.relatedTitles.first ?? ""
        let title = tension.primaryTitle + (related.isEmpty ? "" : " ↔ " + related)
        let kind = AppStrings.libraryTensionKindTitle(tension.kind, in: lang)
        let label = kind + "  " + title
        let row = NSStackView.row()
        if reading {
            row.addArrangedSubview(RewindUI.label(label, weight: .medium, color: tension.kind.tint, lines: 2))
        } else {
            let focus = button(label, ID.tensionFocus(id), .focusClip(tension.primaryClipID), symbol: tension.kind.symbolName)
            focus.contentTintColor = tension.kind.tint
            focus.select(focused == tension.primaryClipID)
            row.addArrangedSubview(focus)
        }
        row.addArrangedSubview(NSView.spring())
        if tension.involvedClipIDs.count >= 2 {
            row.addArrangedSubview(button(AppStrings.libraryCompareButton(in: lang),
                reading ? ID.readingStripTensionCompare(id) : ID.tensionCompare(id), .openCompareBench(tension.involvedClipIDs)))
        }
        if tension.kind == .supersededActive || tension.kind == .answeredOpenQuestion {
            row.addArrangedSubview(button(AppStrings.libraryArchiveButton(in: lang),
                reading ? ID.readingStripTensionArchive(id) : ID.tensionArchive(id), .archiveClips([tension.primaryClipID]))
                .enabled(!reading || !coordinator.lockedConversationCardIDs.contains(tension.primaryClipID)))
        }
        row.addArrangedSubview(button(AppStrings.libraryTensionSendToChatButton(in: lang),
            reading ? ID.readingStripTensionChat(id) : ID.tensionChat(id), .stageAndOpenHandoff(clipIDs: tension.involvedClipIDs)))
        return row
    }

    func emptyState() -> NSView {
        let tensions = coordinator.libraryScope == .tensions
        let hint = tensions ? AppStrings.libraryEmptyTensionsHint(in: lang) : AppStrings.libraryEmptyScopeTitle(in: lang)
        return NSStackView.column([RewindUI.symbol(tensions ? "checkmark.circle" : "tray", size: 26),
                                   RewindUI.label(hint, color: .secondaryLabelColor, lines: 0)]).padded(24)
    }
}

final class LibraryBentoGridView: RewindView {
    private typealias ID = AXID.Library
    private let document = NSStackView.column(spacing: 14)
    private let grid = NSStackView.column(spacing: 14)
    private var cards: [NSView] = []
    private var columns = 0

    func update(_ context: LibraryContext) {
        if subviews.isEmpty { install(NSScrollView.scrolling(document.padded(3))) }
        let p = context.projection
        document.clearRows()
        cards = []
        grid.clearRows()
        guard !p.visibleItems.isEmpty else { document.appendRow(context.emptyState()); return }
        if context.coordinator.libraryScope == .unplacedInbox {
            document.appendRow(triage(context))
        } else if context.coordinator.libraryScope == .tensions && !p.tensions.isEmpty {
            let banner = NSStackView.column([RewindUI.caption(AppStrings.libraryTensionsBannerHeadline(p.tensions.count, in: context.lang))])
            for tension in p.tensions.prefix(8) { banner.appendRow(context.tensionHeader(tension, reading: false)) }
            document.appendRow(banner.surface(.systemOrange, opacity: 0.07).identified(ID.tensionsBanner, role: .group))
        }
        cards = p.visibleItems.map { card($0, context) }
        document.appendRow(grid)
        columns = 0
        arrange()
    }

    override func layout() {
        super.layout()
        arrange()
    }

    private func arrange() {
        let count = max(1, Int((bounds.width + 8) / 292))
        guard columns != count, !cards.isEmpty else { return }
        columns = count
        grid.clearRows()
        for start in stride(from: 0, to: cards.count, by: columns) {
            let row = NSStackView.row(spacing: 14)
            row.alignment = .top
            row.distribution = .fillEqually
            for index in start..<(start + columns) {
                let view = index < cards.count ? cards[index] : NSView.spring()
                view.removeFromSuperview()
                row.addArrangedSubview(view)
            }
            grid.appendRow(row)
        }
    }

    private func triage(_ context: LibraryContext) -> NSView {
        let lang = context.lang
        let progress = context.projection.triageProgress
        let done = progress.triagedInSessionCount
        let remaining = progress.remainingUnplacedCount
        let bar = NSProgressIndicator()
        bar.isIndeterminate = false
        bar.maxValue = 1
        bar.doubleValue = min(1, max(0, Double(done) / Double(max(1, remaining + done))))
        let heading = AppStrings.libraryTriageHeadline(remaining: remaining, triaged: done, in: lang)
        let column = NSStackView.column([NSStackView.row([RewindUI.caption(heading), NSView.spring(), bar.sized(width: 110)])])
        if let item = context.projection.inspectedItem {
            let row = NSStackView.row()
            for (index, candidate) in item.suggestedPlaces.prefix(3).enumerated() {
                let title = "[\(index + 1)] \(candidate.place.title) · \(AppStrings.librarySuggestionReason(candidate.reason, in: lang))"
                row.addArrangedSubview(context.button(title, ID.triageSuggest(index),
                    .acceptSuggestedPlaces(clipID: item.id, refs: [candidate.place.ref], advanceFocus: false), role: .chip))
            }
            if let first = item.suggestedPlaces.first {
                row.addArrangedSubview(context.button(AppStrings.libraryAcceptAndNextButton(in: lang), ID.triageAcceptNext,
                    .acceptSuggestedPlaces(clipID: item.id, refs: [first.place.ref], advanceFocus: true), role: .secondary))
            }
            row.addArrangedSubview(context.button(AppStrings.libraryChoosePlaceButton(in: lang), ID.triageOpenPicker,
                                                  .openPlacePicker(clipIDs: [item.id])))
            column.appendRow(NSScrollView.scrolling(row, horizontal: true))
        }
        return column.surface(.controlAccentColor, opacity: 0.08).identified(ID.triageBanner, role: .group)
    }

    private func card(_ item: LibraryClipItem, _ context: LibraryContext) -> NSView {
        let lang = context.lang
        let lines = NSStackView.column([NSStackView.row([context.check(item, ID.cardCheck(item.id)),
            RewindUI.label(item.title, size: 13, weight: .semibold, lines: 2)])])
        if let prompt = item.precedingPromptEyebrow, !prompt.isEmpty {
            lines.appendRow(RewindUI.label(prompt, color: .secondaryLabelColor, lines: 2))
        }
        lines.appendRow(context.excerpt(item, lines: item.isCodeDominant ? 6 : 4))
        let badges = NSStackView.row([context.source(item.source, item.sourcePlatform)])
        if let role = item.role { badges.addArrangedSubview(context.role(role, id: ID.cardRole(item.id))) }
        if !item.resolvedLinks.isEmpty {
            badges.addArrangedSubview(RewindUI.symbol("link", size: 10))
            badges.addArrangedSubview(RewindUI.caption(String(item.resolvedLinks.count)))
        }
        if let slot = item.hitSlot { badges.addArrangedSubview(RewindUI.caption(AppStrings.libraryHitSlotBadge(slot, in: lang))) }
        if item.isQueuedOffline { badges.addArrangedSubview(RewindUI.caption(AppStrings.pendingSyncBadge(in: lang))) }
        badges.addArrangedSubview(NSView.spring())
        badges.addArrangedSubview(RewindUI.caption(item.createdAt.formatted(.dateTime.month().day().hour().minute().locale(lang.locale))))
        lines.appendRow(badges)
        if !item.places.isEmpty { lines.appendRow(context.chips(item)) }
        let row = NSStackView.row()
        if item.places.isEmpty && context.coordinator.libraryScope == .unplacedInbox {
            for candidate in item.suggestedPlaces.prefix(2) {
                row.addArrangedSubview(context.button("+ " + candidate.place.title, ID.cardSuggest(item.id, tag: candidate.place.ref.tag),
                    .acceptSuggestedPlaces(clipID: item.id, refs: [candidate.place.ref], advanceFocus: false), role: .chip))
            }
        }
        row.addArrangedSubview(NSView.spring())
        row.addArrangedSubview(context.button(AppStrings.libraryChoosePlaceButton(in: lang), ID.cardChoosePlace(item.id),
                                              .openPlacePicker(clipIDs: [item.id])))
        let archived = item.status == .synthesized
        row.addArrangedSubview(context.button(archived ? AppStrings.libraryUnarchiveButton(in: lang) : AppStrings.libraryArchiveButton(in: lang),
            ID.cardArchive(item.id), archived ? .unarchiveClips([item.id]) : .archiveClips([item.id]))
            .enabled(!context.coordinator.lockedConversationCardIDs.contains(item.id)))
        lines.appendRow(row)
        return context.card(item, id: ID.card(item.id), content: lines)
    }
}
