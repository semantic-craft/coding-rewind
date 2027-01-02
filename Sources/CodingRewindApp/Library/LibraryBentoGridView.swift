// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

struct LibraryListInput: Equatable {
    let version: Int
    let language: AppLanguage
    let scope: LibraryScope
    let places: [PlaceRecord]

    @MainActor init(_ context: LibraryContext) {
        version = context.coordinator.libraryScopedVersion
        language = context.lang
        scope = context.coordinator.libraryScope
        places = context.coordinator.places
    }

    func needsReset(from previous: Self?) -> Bool {
        language != previous?.language || scope != previous?.scope || places != previous?.places
    }
}

extension LibraryContext {
    private typealias ID = AXID.Library

    func source(_ kind: CaptureSourceKind?, _ platform: String, windowed: Bool = false) -> NSView {
        let symbol: String = switch kind {
        case .geminiWeb: "sparkles"
        case .antigravity: "bolt.horizontal.circle"
        case .chatGPTApp: "bubble.left.and.bubble.right"
        case .x: "at"
        case nil: "doc.text"
        }
        return SlotLines.row([RewindUI.symbol(symbol, size: 10),
            RewindUI.caption(AppStrings.librarySourceDisplayName(source: kind, platform: platform, in: lang))], spacing: 3, windowed: windowed)
    }

    func role(_ role: SnippetRole, id: String, windowed: Bool = false) -> NSView {
        let name = AppStrings.snippetRoleName(role, in: lang)
        return SlotLines.row([RewindUI.symbol(role.symbolName, size: 10, color: role.tint),
            RewindUI.label(name, size: 10, weight: .medium, color: role.tint)], spacing: 3, windowed: windowed)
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

    func interactiveCard(_ item: LibraryClipItem, id: String, content: NSView, check: RewindButton,
                         archive: RewindButton? = nil, focusChanged: ((ClipSurface, Bool) -> Void)? = nil) -> ClipSurface {
        let (view, box) = framedCard(item, id: id, content: content)
        let clipID = item.id
        let c = coordinator
        var focused = self.focused == clipID
        var checked = c.checkedCardIDs.contains(clipID)
        var locked = c.isCardLocked(clipID)
        view.setAccessibilitySelected(checked)
        focusChanged?(view, focused)
        view.updateInteractionState = { [weak view] focusID in
            guard let view else { return }
            let nextFocus = focusID == clipID
            if focused != nextFocus {
                focused = nextFocus
                box.borderColor = focused ? .controlAccentColor : .separatorColor
                focusChanged?(view, focused)
            }
            if checked != c.checkedCardIDs.contains(clipID) {
                checked.toggle()
                box.fillColor = checked ? NSColor.controlAccentColor.withAlphaComponent(0.09) : .textBackgroundColor
                view.setAccessibilitySelected(checked)
                check.setAccessibilitySelected(checked)
                check.image = NSImage(systemSymbolName: checked ? "checkmark.square.fill" : "square", accessibilityDescription: nil)
            }
            if locked != c.isCardLocked(clipID) {
                locked.toggle()
                check.isEnabled = !locked
                archive?.isEnabled = !locked
            }
        }
        return view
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
        let box = view.installCard(content, inset: 11, radius: 10)
        updateCardStyle(box, clipID: item.id)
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
    private let viewport = LibraryVirtualizedScrollView<String, LibraryClipItem>(estimate: 178, spacing: 14, inset: 3, grid: true)
    private var input: LibraryListInput?
    private var context: LibraryContext?
    private var focus: String?
    private var progress: TriageProgressSnapshot?
    private let document = NSStackView.column(spacing: 14)
    private let grid = NSStackView.column(spacing: 14)
    private var cards: [NSView] = []
    private var columns = 0

    func update(_ context: LibraryContext) {
        guard LibraryRendering.windowed else {
            if input != nil || subviews.isEmpty { install(NSScrollView.scrolling(document.padded(3))) }
            input = nil
            renderAll(context)
            return
        }
        let next = LibraryListInput(context)
        let p = context.projection
        self.context = context
        if input == nil {
            grid.clearRows()
            document.clearRows()
            cards.removeAll()
            install(viewport)
        }
        let changed = input != next
        if changed || (next.scope == .unplacedInbox && (focus != context.focused || progress != p.triageProgress))
            || (next.scope == .tensions && focus != context.focused) {
            viewport.setHeader(banner(context), refreshImmediately: !changed)
            progress = p.triageProgress
        }
        if changed {
            viewport.setItems(p.visibleItems, key: \.id, reset: next.needsReset(from: input),
                              sameValue: LibraryRendering.sameValue) { [weak self] item in
                guard let self, let context = self.context else { return NSView() }
                return self.card(item, context)
            }
            input = next
        }
        viewport.updateInteractionState { view, _ in (view as? ClipSurface)?.updateInteractionState?(context.focused) }
        if let id = context.focused, changed || focus != id { viewport.scrollToSlot(id) }
        focus = context.focused
    }

    private func renderAll(_ context: LibraryContext) {
        let p = context.projection
        document.clearRows()
        cards = []
        grid.clearRows()
        if let header = banner(context) { document.appendRow(header) }
        guard !p.visibleItems.isEmpty else { return }
        cards = p.visibleItems.map { card($0, context) }
        document.appendRow(grid)
        columns = 0
        arrange()
    }

    private func banner(_ context: LibraryContext) -> NSView? {
        let p = context.projection
        guard !p.visibleItems.isEmpty else { return context.emptyState() }
        if context.coordinator.libraryScope == .unplacedInbox {
            return triage(context)
        } else if context.coordinator.libraryScope == .tensions && !p.tensions.isEmpty {
            let banner = NSStackView.column([RewindUI.caption(AppStrings.libraryTensionsBannerHeadline(p.tensions.count, in: context.lang))])
            for tension in p.tensions.prefix(8) { banner.appendRow(context.tensionHeader(tension, reading: false)) }
            return banner.surface(.systemOrange, opacity: 0.07).identified(ID.tensionsBanner, role: .group)
        }
        return nil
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
        let check = context.check(item, ID.cardCheck(item.id))
        let windowed = LibraryRendering.windowed
        var lines = [SlotLines.row([check,
            RewindUI.label(item.title, size: 13, weight: .semibold, lines: 2)], windowed: windowed)]
        if let prompt = item.precedingPromptEyebrow, !prompt.isEmpty {
            lines.append(RewindUI.label(prompt, color: .secondaryLabelColor, lines: 2))
        }
        lines.append(context.excerpt(item, lines: item.isCodeDominant ? 6 : 4))
        var badges = [context.source(item.source, item.sourcePlatform, windowed: windowed)]
        if let role = item.role { badges.append(context.role(role, id: ID.cardRole(item.id), windowed: windowed)) }
        if !item.resolvedLinks.isEmpty {
            badges.append(RewindUI.symbol("link", size: 10))
            badges.append(RewindUI.caption(String(item.resolvedLinks.count)))
        }
        if let slot = item.hitSlot { badges.append(RewindUI.caption(AppStrings.libraryHitSlotBadge(slot, in: lang))) }
        if item.isQueuedOffline { badges.append(RewindUI.caption(AppStrings.pendingSyncBadge(in: lang))) }
        badges.append(NSView.spring())
        badges.append(RewindUI.caption(item.createdAt.formatted(LibraryDates.timestamp(lang))))
        lines.append(SlotLines.row(badges, windowed: windowed))
        if !item.places.isEmpty { lines.append(context.chips(item, windowed: windowed)) }
        var row: [NSView] = []
        if item.places.isEmpty && context.coordinator.libraryScope == .unplacedInbox {
            for candidate in item.suggestedPlaces.prefix(2) {
                row.append(context.button("+ " + candidate.place.title, ID.cardSuggest(item.id, tag: candidate.place.ref.tag),
                    .acceptSuggestedPlaces(clipID: item.id, refs: [candidate.place.ref], advanceFocus: false), role: .chip))
            }
        }
        row.append(NSView.spring())
        row.append(context.button(AppStrings.libraryChoosePlaceButton(in: lang), ID.cardChoosePlace(item.id),
                                              .openPlacePicker(clipIDs: [item.id])))
        let archived = item.status == .synthesized
        let archive = context.button(archived ? AppStrings.libraryUnarchiveButton(in: lang) : AppStrings.libraryArchiveButton(in: lang),
            ID.cardArchive(item.id), archived ? .unarchiveClips([item.id]) : .archiveClips([item.id]))
            .enabled(!context.coordinator.lockedConversationCardIDs.contains(item.id))
        row.append(archive)
        lines.append(SlotLines.row(row, windowed: windowed))
        return context.interactiveCard(item, id: ID.card(item.id), content: SlotLines.column(lines, windowed: windowed), check: check, archive: archive)
    }
}
