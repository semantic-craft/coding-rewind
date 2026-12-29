// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibraryReadingStripView: RewindView {
    private typealias ID = AXID.Library
    private let rows = NSStackView.column()
    private let tools = NSStackView.row()
    private var expanded = Set<String>()
    private var context: LibraryContext?

    func update(_ context: LibraryContext) {
        self.context = context
        if subviews.isEmpty {
            install(NSStackView.column([tools, NSScrollView.scrolling(rows.padded(4))]))
            identified(ID.readingStrip, role: .group)
        }
        let p = context.projection
        let lang = context.lang
        rows.clearRows()
        tools.clearRows()
        guard !p.visibleItems.isEmpty else { rows.appendRow(context.emptyState()); return }
        let grouped = context.coordinator.libraryScope == .tensions && !p.tensions.isEmpty
        let title = grouped ? AppStrings.libraryReadingStripTensionSummary(tensions: p.tensions.count, clips: p.visibleItems.count, in: lang)
            : AppStrings.libraryReadingStripItemCount(p.visibleItems.count, in: lang)
        tools.display([RewindUI.caption(title), NSView.spring(),
            RewindButton(AppStrings.libraryReadingStripExpandAll(in: lang), id: ID.readingStripExpandAll) { [weak self] in
                self?.expanded = Set(p.visibleItems.map(\.id))
                self?.update(context)
            },
            RewindButton(AppStrings.libraryReadingStripCollapseAll(in: lang), id: ID.readingStripCollapseAll) { [weak self] in
                self?.expanded.removeAll()
                self?.update(context)
            }.enabled(!expanded.isEmpty)])
        var remaining = p.visibleItems
        if grouped {
            let byID = Dictionary(uniqueKeysWithValues: remaining.map { ($0.id, $0) })
            let involved = Set(p.tensions.flatMap(\.involvedClipIDs))
            remaining.removeAll { involved.contains($0.id) }
            for tension in p.tensions {
                let items = tension.involvedClipIDs.compactMap { byID[$0] }
                guard !items.isEmpty else { continue }
                let group = NSStackView.column([context.tensionHeader(tension, reading: true)])
                for item in items { group.appendRow(row(item, context, scope: tension.id)) }
                rows.appendRow(group.surface(tension.kind.tint).identified(ID.readingStripTension(tension.id), role: .group))
            }
            if !remaining.isEmpty { rows.appendRow(RewindUI.caption(AppStrings.libraryReadingStripOtherClipsHeading(in: lang))) }
        }
        for item in remaining { rows.appendRow(row(item, context)) }
    }

    private func toggle(_ id: String) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
        if let context { update(context) }
    }

    private func row(_ item: LibraryClipItem, _ context: LibraryContext, scope: String? = nil) -> NSView {
        let id = item.id
        let lang = context.lang
        let open = expanded.contains(id)
        let focused = context.focused == id
        let header = NSStackView.row([context.check(item, ID.readingStripCheck(id, scopeID: scope))])
        if let role = item.role { header.addArrangedSubview(context.role(role, id: ID.readingStripRole(id, scopeID: scope))) }
        header.addArrangedSubview(RewindUI.label(item.title, size: 13, weight: .semibold, lines: open ? 2 : 1))
        header.addArrangedSubview(NSView.spring())
        header.addArrangedSubview(context.source(item.source, item.sourcePlatform))
        header.addArrangedSubview(RewindUI.caption(item.createdAt.formatted(.dateTime.month().day().hour().minute().locale(lang.locale))))
        let label = open ? AppStrings.libraryReadingStripCollapseExcerpt(in: lang) : AppStrings.libraryReadingStripExpandExcerpt(in: lang)
        header.addArrangedSubview(RewindUI.icon(open ? "chevron.down" : "chevron.right", label,
            ID.readingStripToggle(id, scopeID: scope)) { [weak self] in self?.toggle(id) })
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
        if open {
            let actions = NSStackView.row()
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
            body.appendRow(actions)
        }
        let toggleRow: () -> Void = { [weak self] in self?.toggle(id) }
        return context.card(item, id: ID.readingStripRow(id, scopeID: scope), content: body,
                            onPress: focused ? toggleRow : nil)
    }
}
