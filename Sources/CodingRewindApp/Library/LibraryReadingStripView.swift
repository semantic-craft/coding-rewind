// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibraryReadingStripView: RewindView {
    private typealias ID = AXID.Library
    private enum SlotKey: Hashable {
        case header(String)
        case other
        case clip(scopeID: String?, clipID: String)
    }
    private enum Slot: Equatable {
        case header(KnowledgeTension)
        case other
        case clip(String?, LibraryClipItem)

        static func sameValue(_ lhs: Self, _ rhs: Self) -> Bool {
            if case .clip(let scope, let item) = lhs, case .clip(let otherScope, let other) = rhs {
                return scope == otherScope && LibraryRendering.sameValue(item, other)
            }
            return lhs == rhs
        }

        var key: SlotKey {
            switch self {
            case .header(let tension): .header(tension.id)
            case .other: .other
            case .clip(let scope, let item): .clip(scopeID: scope, clipID: item.id)
            }
        }
    }

    private let viewport = LibraryVirtualizedScrollView<SlotKey, Slot>(estimate: 100)
    private var input: LibraryListInput?
    private var focus: String?
    private var firstKey: [String: SlotKey] = [:]
    private var collapse: RewindButton?
    private let rows = NSStackView.column()
    private let tools = NSStackView.row()
    private var expanded = Set<String>()
    private var context: LibraryContext?

    func update(_ context: LibraryContext) {
        self.context = context
        let windowed = LibraryRendering.windowed
        let next = LibraryListInput(context)
        let p = context.projection
        let lang = context.lang
        let changed = next != input
        if windowed && !changed {
            updateFocus(context, changed: false)
            return
        }
        if subviews.isEmpty || (input != nil) != windowed {
            tools.removeFromSuperview()
            install(NSStackView.column([tools, windowed ? viewport : NSScrollView.scrolling(rows.padded(4))]))
            identified(ID.readingStrip, role: .group)
        }
        let reset = next.needsReset(from: input)
        input = windowed ? next : nil
        expanded.formIntersection(p.visibleItems.map(\.id))
        rows.clearRows()
        tools.clearRows()
        firstKey.removeAll(keepingCapacity: true)
        guard !p.visibleItems.isEmpty else {
            if windowed {
                viewport.setItems([], key: \.key) { _ in NSView() }
                viewport.setHeader(context.emptyState())
            } else { rows.appendRow(context.emptyState()) }
            return
        }
        viewport.setHeader(nil)
        let grouped = context.coordinator.libraryScope == .tensions && !p.tensions.isEmpty
        let title = grouped ? AppStrings.libraryReadingStripTensionSummary(tensions: p.tensions.count, clips: p.visibleItems.count, in: lang)
            : AppStrings.libraryReadingStripItemCount(p.visibleItems.count, in: lang)
        let collapse = RewindButton(AppStrings.libraryReadingStripCollapseAll(in: lang), id: ID.readingStripCollapseAll) { [weak self] in
            self?.setAllExpanded(false)
        }.enabled(!expanded.isEmpty)
        self.collapse = collapse
        tools.display([RewindUI.caption(title), NSView.spring(),
            RewindButton(AppStrings.libraryReadingStripExpandAll(in: lang), id: ID.readingStripExpandAll) { [weak self] in
                self?.setAllExpanded(true)
            }, collapse])
        var slots: [Slot] = []
        var remaining = p.visibleItems
        if grouped {
            let byID = Dictionary(uniqueKeysWithValues: remaining.map { ($0.id, $0) })
            let involved = Set(p.tensions.flatMap(\.involvedClipIDs))
            remaining.removeAll { involved.contains($0.id) }
            for tension in p.tensions {
                let items = tension.involvedClipIDs.compactMap { byID[$0] }
                guard !items.isEmpty else { continue }
                if windowed {
                    slots.append(.header(tension))
                    slots += items.map { .clip(tension.id, $0) }
                    continue
                }
                let group = NSStackView.column([context.tensionHeader(tension, reading: true)])
                for item in items { group.appendRow(row(item, context, scope: tension.id)) }
                rows.appendRow(group.surface(tension.kind.tint).identified(ID.readingStripTension(tension.id), role: .group))
            }
            if !remaining.isEmpty {
                if windowed { slots.append(.other) }
                else { rows.appendRow(RewindUI.caption(AppStrings.libraryReadingStripOtherClipsHeading(in: lang))) }
            }
        }
        guard windowed else {
            for item in remaining { rows.appendRow(row(item, context)) }
            return
        }
        slots += remaining.map { .clip(nil, $0) }
        for slot in slots {
            if case .clip(_, let item) = slot, firstKey[item.id] == nil { firstKey[item.id] = slot.key }
        }
        viewport.setItems(slots, key: \.key, reset: reset, sameValue: Slot.sameValue) { [weak self] slot in
            guard let self, let context = self.context else { return NSView() }
            switch slot {
            case .clip(let scope, let item): return self.row(item, context, scope: scope)
            case .header(let tension):
                return context.tensionHeader(tension, reading: true).surface(tension.kind.tint)
                    .identified(ID.readingStripTension(tension.id), role: .group)
            case .other: return RewindUI.caption(AppStrings.libraryReadingStripOtherClipsHeading(in: context.lang))
            }
        }
        updateFocus(context, changed: true)
    }

    private func updateFocus(_ context: LibraryContext, changed: Bool) {
        viewport.updateInteractionState { view, slot in
            (view as? ClipSurface)?.updateInteractionState?(context.focused)
            if case .header(let tension) = slot, let box = view as? NSBox,
               let header = box.contentView?.subviews.first as? NSStackView {
                for button in header.arrangedSubviews where button.accessibilityIdentifier() == ID.readingStripTensionArchive(tension.id) {
                    (button as? RewindButton)?.isEnabled = !context.coordinator.isCardLocked(tension.primaryClipID)
                }
            }
        }
        if let id = context.focused, changed || id != focus, let key = firstKey[id] {
            viewport.scrollToSlot(key)
        }
        focus = context.focused
    }

    private func setAllExpanded(_ open: Bool) {
        guard let context else { return }
        expanded = open ? Set(context.projection.visibleItems.map(\.id)) : []
        refreshExpanded(nil)
    }

    private func toggle(_ id: String) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
        refreshExpanded(id)
    }

    private func refreshExpanded(_ id: String?) {
        guard let context else { return }
        if !LibraryRendering.windowed { update(context); return }
        collapse?.isEnabled = !expanded.isEmpty
        viewport.reload { key in
            guard case .clip(_, let clipID) = key else { return false }
            return id == nil || id == clipID
        }
    }

    private func bindPress(_ id: String, _ coordinator: AppCoordinator) -> (ClipSurface, Bool) -> Void {
        { [weak self] view, focused in
            if focused {
                view.onPress = { [weak self] in self?.toggle(id) }
            } else {
                view.onPress = { Task { await coordinator.handleLibraryIntent(.focusClip(id)) } }
            }
        }
    }

    private func row(_ item: LibraryClipItem, _ context: LibraryContext, scope: String? = nil) -> NSView {
        let id = item.id
        let lang = context.lang
        let open = expanded.contains(id)
        let check = context.check(item, ID.readingStripCheck(id, scopeID: scope))
        let simple = !open && item.resolvedLinks.isEmpty && LibraryRendering.windowed
        var controls: [NSView] = [check]
        if let role = item.role { controls.append(context.role(role, id: ID.readingStripRole(id, scopeID: scope), windowed: simple)) }
        controls.append(RewindUI.label(item.title, size: 13, weight: .semibold, lines: open ? 2 : 1))
        controls.append(NSView.spring())
        controls.append(context.source(item.source, item.sourcePlatform, windowed: simple))
        controls.append(RewindUI.caption(item.createdAt.formatted(LibraryDates.timestamp(lang))))
        let label = open ? AppStrings.libraryReadingStripCollapseExcerpt(in: lang) : AppStrings.libraryReadingStripExpandExcerpt(in: lang)
        controls.append(RewindUI.icon(open ? "chevron.down" : "chevron.right", label,
            ID.readingStripToggle(id, scopeID: scope)) { [weak self] in self?.toggle(id) })
        let header = SlotLines.row(controls, windowed: simple)
        if simple {
            let lines = SlotLines.column([header, context.excerpt(item, lines: 2)], windowed: true)
            return context.interactiveCard(item, id: ID.readingStripRow(id, scopeID: scope), content: lines,
                                           check: check, focusChanged: bindPress(id, context.coordinator))
        }
        let body = NSStackView.column([header])
        if open {
            if let prompt = item.precedingPromptEyebrow, !prompt.isEmpty {
                body.appendRow(RewindUI.label(prompt, color: .secondaryLabelColor, lines: 3))
            }
            body.appendRow(context.excerpt(item, lines: 0).surface().identified(ID.readingStripExpanded(id, scopeID: scope), role: .group))
            if !item.places.isEmpty { body.appendRow(context.chips(item, scopeID: scope)) }
        } else { body.appendRow(context.excerpt(item, lines: 2)) }
        if !item.resolvedLinks.isEmpty {
            let links = NSStackView.row()
            for link in item.resolvedLinks.prefix(6) {
                let name = AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: link.direction, in: lang)
                let peer = link.peerTitle ?? AppStrings.libraryDanglingLinkTitle(link.peerID, in: lang)
                let button = context.button(name + " · " + peer, ID.readingStripLink(id, linkID: link.id, scopeID: scope),
                                            .openCompareBench([id, link.peerID]), symbol: link.kind.symbolName)
                button.contentTintColor = link.kind.tint
                links.addArrangedSubview(button.enabled(!link.isDangling))
            }
            body.appendRow(NSScrollView.scrolling(links, horizontal: true))
        }
        let actions = NSStackView.row()
        if open { body.appendRow(actions) }
        let coordinator = context.coordinator
        return context.interactiveCard(item, id: ID.readingStripRow(id, scopeID: scope), content: body,
                                       check: check) { [weak self] view, focused in
            self?.bindPress(id, coordinator)(view, focused)
            guard open, let context = self?.context else { return }
            actions.clearRows()
            if !focused {
                actions.addArrangedSubview(context.button(AppStrings.libraryReadingStripFocusInspector(in: lang),
                    ID.readingStripFocus(id, scopeID: scope), .focusClip(id)))
            }
            if let peer = item.resolvedLinks.first(where: { !$0.isDangling }) {
                actions.addArrangedSubview(context.button(AppStrings.libraryCompareButton(in: lang),
                    ID.readingStripCompare(id, scopeID: scope), .openCompareBench([id, peer.peerID])))
            } else if !focused {
                actions.addArrangedSubview(context.button(AppStrings.libraryCompareWithFocusedButton(in: lang),
                    ID.readingStripCompareWithFocused(id, scopeID: scope), .addToCompareBench(id)))
            }
            if item.sourceLocator != nil {
                actions.addArrangedSubview(context.button(AppStrings.libraryReadingStripOpenSource(in: lang),
                    ID.readingStripSource(id, scopeID: scope), .triggerSourceAction(item)))
            }
            actions.addArrangedSubview(NSView.spring())
        }
    }
}
