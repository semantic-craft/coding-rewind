// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibraryCompareBenchView: RewindView {
    private typealias ID = AXID.Library.CompareBench
    private enum DrawerTab: String { case synthesis, links }
    private static let synthesisRoles: [SnippetRole] = [.claim, .decision, .question, .evidence]

    private struct ColumnContent: Equatable {
        let bench: LibraryCompareBenchProjection
        let language: AppLanguage
        let lockedIDs: Set<String>
    }

    private let content = NSStackView.column()
    private var renderedColumns: ColumnContent?
    private var columnBoxes: [String: NSBox] = [:]
    private let columnArea = RewindView()
    private let divider = RewindUI.divider()
    private let drawer = NSStackView.column()
    private let titleField = RewindField()
    private let bodyField = RewindField()
    private let rationale = RewindField()
    private let create = RewindButton("", id: ID.synthCreate, role: .primary) {}
    private let linkRow = NSStackView.row()
    private var context: LibraryContext!
    private var bench: LibraryCompareBenchProjection { context.projection.compareBench }
    private var lockedIDs: Set<String> { context.coordinator.lockedConversationCardIDs }
    private var language: AppLanguage { context.lang }
    private var synthesisTitle: String { titleField.stringValue }
    private var synthesisBody: String { bodyField.stringValue }
    private var linkRationale: String { rationale.stringValue }
    private var activeTab: DrawerTab = .synthesis
    private var synthesisRole: SnippetRole = .claim
    private var linkSourceID = ""
    private var linkTargetID = ""
    private var linkKind: SnippetLinkKind = .supports

    private var benchItemIDs: [String] {
        bench.items.map(\.id)
    }

    private var itemsByID: [String: LibraryClipItem] {
        Dictionary(uniqueKeysWithValues: bench.items.map { ($0.id, $0) })
    }

    private var effectiveSourceID: String {
        if bench.items.contains(where: { $0.id == linkSourceID }) {
            return linkSourceID
        }
        return bench.items.first?.id ?? ""
    }

    private var effectiveTargetID: String {
        let source = effectiveSourceID
        if bench.items.contains(where: { $0.id == linkTargetID }), linkTargetID != source {
            return linkTargetID
        }
        return bench.items.first(where: { $0.id != source })?.id ?? ""
    }

    private var isSynthesisDisabled: Bool {
        synthesisBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || bench.items.contains(where: { lockedIDs.contains($0.id) })
    }

    private var isAddLinkDisabled: Bool {
        let source = effectiveSourceID
        let target = effectiveTargetID
        return source.isEmpty || target.isEmpty || source == target || lockedIDs.contains(source)
    }

    func update(_ context: LibraryContext) {
        self.context = context
        if subviews.isEmpty {
            identified(ID.container, role: .group)
            install(content)
            titleField.submit = { [weak bodyField] in
                guard let bodyField else { return }
                bodyField.window?.makeFirstResponder(bodyField)
            }
            rationale.submit = { [weak self] in self?.submitLink() }
            bodyField.usesSingleLineMode = false
            bodyField.cell?.wraps = true
            bodyField.cell?.isScrollable = false
            bodyField.maximumNumberOfLines = 4
            bodyField.sized(height: 58)
            bodyField.change = { [weak self] _ in
                guard let self else { return }
                create.isEnabled = !isSynthesisDisabled
            }
            create.invoke = { [weak self] in self?.submitSynthesis() }
        }
        syncLinkEndpoints()
        let heading = AppStrings.libraryCompareBenchTitle(count: bench.items.count, in: language)
        let header = NSStackView.row([RewindUI.symbol("rectangle.split.2x1"), RewindUI.label(heading, size: 13, weight: .semibold)])
        for ref in bench.sharedPlaces {
            header.addArrangedSubview(RewindUI.caption(context.coordinator.placeTitle(for: ref)))
        }
        header.addArrangedSubview(NSView.spring())
        header.addArrangedSubview(context.button(AppStrings.libraryCompareSendToChatButton(in: language), ID.handoff,
                                                .stageAndOpenHandoff(clipIDs: benchItemIDs), role: .secondary))
        header.addArrangedSubview(context.button(AppStrings.libraryCompareCloseButton(in: language), ID.close, .closeCompareBench))
        updateColumns()
        content.display([header, columnArea, divider, drawer])
        renderDrawer()
    }

    private func updateColumns() {
        // Leave the scroll views and AppKit field editor attached during focus and inspector changes.
        let next = ColumnContent(bench: bench, language: language, lockedIDs: lockedIDs)
        if renderedColumns == next {
            for (id, box) in columnBoxes { context.updateCardStyle(box, clipID: id) }
            return
        }
        renderedColumns = next
        columnBoxes.removeAll()
        let columns = NSStackView.panes(bench.items.map(column))
        columns.distribution = .fillEqually
        let area: NSView
        if bench.items.count > 3 {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = columns
            columns.translatesAutoresizingMaskIntoConstraints = false
            let clip = scroll.contentView
            NSLayoutConstraint.activate([columns.heightAnchor.constraint(equalTo: clip.heightAnchor),
                columns.topAnchor.constraint(equalTo: clip.topAnchor), columns.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
                columns.widthAnchor.constraint(equalToConstant: CGFloat(bench.items.count) * 290)])
            area = scroll
        } else { area = columns }
        columnArea.install(area)
    }

    private func column(_ item: LibraryClipItem) -> NSView {
        let id = item.id
        let header = NSStackView.row(spacing: 4)
        if let role = item.role {
            header.addArrangedSubview(RewindUI.symbol(role.symbolName, size: 11, color: role.tint))
            header.addArrangedSubview(RewindUI.label(AppStrings.snippetRoleName(role, in: language), size: 10, color: role.tint))
        }
        header.addArrangedSubview(context.button(item.title, ID.focus(id), .focusClip(id)))
        header.addArrangedSubview(NSView.spring())
        if item.sourceLocator != nil {
            header.addArrangedSubview(RewindUI.icon("arrow.up.right", AppStrings.libraryReadingStripOpenSource(in: language),
                ID.source(id)) { [weak self] in self?.context.dispatch(.triggerSourceAction(item)) })
        }
        header.addArrangedSubview(RewindUI.icon("xmark", AppStrings.libraryCompareRemoveClipHelp(in: language),
            ID.remove(id)) { [weak self] in self?.context.dispatch(.removeFromCompareBench(id)) })
        let text = NSStackView.column()
        if let prompt = item.precedingPromptEyebrow, !prompt.isEmpty {
            text.appendRow(RewindUI.label(prompt, color: .secondaryLabelColor, lines: 0))
        }
        text.appendRow(context.excerpt(item, lines: 0))
        for link in bench.internalLinks where link.sourceID == id || link.targetID == id {
            let outgoing = link.sourceID == id
            let peer = outgoing ? link.targetID : link.sourceID
            let kind = AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: outgoing ? .outgoing : .incoming, in: language)
            let title = kind + " · " + (itemsByID[peer]?.title ?? peer)
            let button = remove(link, id: ID.linkRemove(id: link.id, isOutgoing: outgoing))
            text.appendRow(NSStackView.row([RewindUI.label(title, color: link.kind.tint, lines: 0), button]))
            if let reason = link.rationale, !reason.isEmpty { text.appendRow(RewindUI.label(reason, lines: 0)) }
        }
        let date = item.createdAt.formatted(LibraryDates.timestamp(language))
        let source = NSStackView.row([context.source(item.source, item.sourcePlatform), NSView.spring(), RewindUI.caption(date)])
        let body = NSStackView.column([header, source, RewindUI.divider(), NSScrollView.scrolling(text.padded(2))])
        let card = context.framedCard(item, id: ID.column(id), content: body)
        columnBoxes[id] = card.box
        return card.view
    }

    private func remove(_ link: LibraryBenchLink, id: String) -> NSView {
        RewindUI.icon("minus.circle", AppStrings.libraryRemoveLinkHelp(in: language), id) { [weak self] in
            self?.context.dispatch(.removeLink(sourceID: link.sourceID, targetID: link.targetID, kind: link.kind))
        }.enabled(!lockedIDs.contains(link.sourceID))
    }

    private func renderDrawer() {
        setAccessibilityValue(AXID.SemanticValue.libraryCompareBench(itemCount: bench.items.count, tab: activeTab.rawValue))
        let tabs = NSStackView.row()
        for tab in [DrawerTab.synthesis, .links] {
            let synth = tab == .synthesis
            let title = synth ? AppStrings.libraryCompareTabSynthesis(in: language) : AppStrings.libraryCompareTabLinks(in: language)
            let button = RewindButton(title, id: synth ? ID.tabSynthesis : ID.tabLinks, role: .chip) { [weak self] in
                self?.activeTab = tab
                self?.renderDrawer()
            }
            button.select(activeTab == tab)
            tabs.addArrangedSubview(button)
        }
        tabs.addArrangedSubview(NSView.spring())
        if activeTab == .synthesis {
            let roles = NSStackView.row()
            for role in Self.synthesisRoles {
                let button = RewindButton(AppStrings.snippetRoleName(role, in: language), id: ID.synthRole(role), role: .chip) {
                    [weak self] in
                    self?.synthesisRole = role
                    self?.renderDrawer()
                }
                button.select(synthesisRole == role, tint: role.tint)
                roles.addArrangedSubview(button)
            }
            roles.addArrangedSubview(NSView.spring())
            create.title = AppStrings.libraryCompareSynthCreateButton(in: language)
            create.isEnabled = !isSynthesisDisabled
            roles.addArrangedSubview(create)
            titleField.configure(AppStrings.libraryCompareSynthTitlePlaceholder(in: language), id: ID.synthTitle)
            bodyField.configure(AppStrings.libraryCompareSynthBodyPlaceholder(in: language), id: ID.synthBody)
            drawer.display([tabs, roles, titleField, bodyField])
        } else {
            displayLinks(tabs)
        }
    }

    private func displayLinks(_ tabs: NSView) {
        let source = RewindPicker(benchItemIDs, selected: effectiveSourceID, id: ID.linkSource,
            label: AppStrings.libraryCompareLinkSourceLabel(in: language), title: { itemsByID[$0]?.title ?? $0 }) { [weak self] in
                self?.linkSourceID = $0
                self?.syncLinkEndpoints()
                self?.renderDrawer()
            }
        let kind = RewindPicker(SnippetLinkKind.allCases, selected: linkKind, id: ID.linkKind,
            label: AppStrings.libraryCompareLinkKindLabel(in: language),
            title: { AppStrings.libraryLinkDirectionLabel(kind: $0, direction: .outgoing, in: language) }) {
                [weak self] in self?.linkKind = $0
            }
        let target = RewindPicker(benchItemIDs.filter { $0 != effectiveSourceID }, selected: effectiveTargetID, id: ID.linkTarget,
            label: AppStrings.libraryCompareLinkTargetLabel(in: language), title: { itemsByID[$0]?.title ?? $0 }) { [weak self] in
                self?.linkTargetID = $0
            }
        let endpoints = NSStackView.row([source, kind, target])
        endpoints.distribution = .fillEqually
        rationale.configure(AppStrings.libraryCompareLinkRationalePlaceholder(in: language), id: ID.linkRationale)
        linkRow.display([rationale, RewindButton(AppStrings.libraryCompareLinkAddButton(in: language), id: ID.linkAdd, role: .primary) {
            [weak self] in self?.submitLink()
        }.enabled(!isAddLinkDisabled)])
        var rows = [tabs, endpoints, linkRow]
        if !bench.internalLinks.isEmpty {
            let links = NSStackView.row([RewindUI.caption(AppStrings.libraryCompareExistingLinksLabel(bench.internalLinks.count, in: language))])
            for link in bench.internalLinks {
                let from = itemsByID[link.sourceID]?.title ?? link.sourceID
                let to = itemsByID[link.targetID]?.title ?? link.targetID
                let name = AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: .outgoing, in: language)
                links.addArrangedSubview(RewindUI.label(from + " " + name + " " + to, color: link.kind.tint))
                links.addArrangedSubview(remove(link, id: ID.drawerLinkRemove(link.id)))
            }
            rows.append(NSScrollView.scrolling(links, horizontal: true))
        }
        drawer.display(rows)
    }

    private func syncLinkEndpoints() {
        let ids = benchItemIDs
        guard ids.count >= 2 else {
            linkSourceID = ""
            linkTargetID = ""
            return
        }
        if !ids.contains(linkSourceID) {
            linkSourceID = ids[0]
        }
        if !ids.contains(linkTargetID) || linkTargetID == linkSourceID {
            linkTargetID = ids.first(where: { $0 != linkSourceID }) ?? ids[1]
        }
    }

    private func submitSynthesis() {
        let trimmedBody = synthesisBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { return }
        let trimmedTitle = synthesisTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTitle = trimmedTitle.isEmpty ? nil : trimmedTitle
        context.dispatch(.createSynthesisClip(
            title: cleanedTitle,
            text: trimmedBody,
            role: synthesisRole,
            sourceClipIDs: benchItemIDs
        ))
        titleField.stringValue = ""
        bodyField.stringValue = ""
        create.isEnabled = false
    }

    private func submitLink() {
        let source = effectiveSourceID
        let target = effectiveTargetID
        guard !isAddLinkDisabled else { return }
        let cleanedRationale = SnippetLink.sanitizeRationale(linkRationale)
        context.dispatch(.addLink(sourceID: source, targetID: target, kind: linkKind, rationale: cleanedRationale))
        rationale.stringValue = ""
    }
}
