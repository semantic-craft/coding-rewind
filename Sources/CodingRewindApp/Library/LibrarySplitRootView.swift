// SPDX-License-Identifier: MIT

import CodingRewindCore
import AppKit
import Observation

@MainActor
@Observable
public final class LibraryWindowFocusModel {
    public var searchFocusToken: Int = 0
    public init() {}
    public func requestSearchFocus() { searchFocusToken &+= 1 }
}

@MainActor
struct LibraryContext {
    let coordinator: AppCoordinator
    let projection: LibraryWorkspaceProjection
    var lang: AppLanguage { coordinator.language }
    var focused: String? { projection.inspectedItem?.id }

    func dispatch(_ intent: LibraryUserIntent) {
        Task { [coordinator] in await coordinator.handleLibraryIntent(intent) }
    }

    func button(_ title: String, _ id: String, _ intent: LibraryUserIntent,
                symbol: String? = nil, role: RewindButtonRole = .toolbar) -> RewindButton {
        let button = RewindButton(title, id: id, role: role, symbol: symbol) { [coordinator] in
            Task { await coordinator.handleLibraryIntent(intent) }
        }
        button.setContentCompressionResistancePriority(.init(470), for: .horizontal)
        return button
    }

    func check(_ item: LibraryClipItem, _ id: String) -> RewindButton {
        let checked = coordinator.selection(for: item.id).checked
        let view = button("", id, .toggleChecked(item.id), symbol: checked ? "checkmark.square.fill" : "square")
        view.imagePosition = .imageOnly
        view.setAccessibilitySelected(checked)
        view.setAccessibilityLabel(item.title)
        return view.enabled(!coordinator.lockedConversationCardIDs.contains(item.id))
    }

    func chips(_ item: LibraryClipItem, namespace: AXID.PlaceChipNamespace = .libraryCard, scopeID: String? = nil) -> NSView {
        let strip = HUDPlaceChipStrip()
        strip.update(snippetID: item.id, refs: item.places, namespace: namespace, scopeID: scopeID,
                     title: coordinator.placeTitle(for:), language: lang) { [coordinator] ref in
            Task { await coordinator.handleLibraryIntent(.removePlace(clipID: item.id, ref: ref)) }
        }
        return strip
    }
}

final class LibrarySplitRootView: NSView {
    private typealias ID = AXID.Library
    private let coordinator: AppCoordinator
    private let focus: LibraryWindowFocusModel
    private var token: Int
    private let command: (AppCommand) -> Void
    private let resign: () -> Void
    private let sidebar = LibrarySidebarView()
    private let split = NSSplitView()
    private let center = NSStackView.column()
    private let bar = NSStackView.row()
    private let search = RewindField()
    private var inspector: LibraryInspectorColumnView?
    private var bench: LibraryCompareBenchView?
    private var picker: HUDPlacePickerView?
    private var draft: HUDConversationDraftView?
    private let workspace = RewindView()
    private let grid = LibraryBentoGridView()
    private let reading = LibraryReadingStripView()
    private let timeline = LibrarySessionTimelineView()
    private lazy var observation = ViewObservation { [weak self] in self?.render() }

    init(coordinator: AppCoordinator, focusModel: LibraryWindowFocusModel,
         onCommand: @escaping (AppCommand) -> Void, onResignTextInput: @escaping () -> Void) {
        self.coordinator = coordinator
        focus = focusModel
        token = focusModel.searchFocusToken
        command = onCommand
        resign = onResignTextInput
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        identified(ID.root, role: .group)
        search.change = { coordinator.applyFilter(.searchLibrary($0)) }
        search.submit = onResignTextInput
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(workspace)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        setWidth(sidebar, 200, 220, 260)
        workspace.install(center, inset: 12)
        pin(split)
        observation.start()
    }

    func stopObserving() { observation.stop() }

    required init?(coder: NSCoder) { fatalError() }

    private func setWidth(_ view: NSView, _ min: CGFloat, _ ideal: CGFloat, _ max: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        let preferred = view.widthAnchor.constraint(equalToConstant: ideal)
        preferred.priority = .defaultLow
        NSLayoutConstraint.activate([preferred, view.widthAnchor.constraint(greaterThanOrEqualToConstant: min),
                                    view.widthAnchor.constraint(lessThanOrEqualToConstant: max)])
    }

    private func render() {
        let c = coordinator
        let p = c.libraryProjection
        let context = LibraryContext(coordinator: c, projection: p)
        let ids = c.checkedActionableCardIDs
        let lang = c.language
        setAccessibilityValue(AXID.SemanticValue.libraryRoot(scope: c.libraryScope, layout: c.libraryLayoutMode,
            itemCount: p.visibleItems.count, selectedCount: ids.count, compareCount: p.compareBench.items.count,
            tensionCount: p.tensions.count, inspectorOpen: c.isLibraryInspectorPresented))
        sidebar.update(context)
        if c.isLibraryInspectorPresented {
            if inspector == nil {
                let view = LibraryInspectorColumnView()
                inspector = view
                split.addArrangedSubview(view)
                split.setHoldingPriority(.defaultHigh, forSubviewAt: 2)
                setWidth(view, 300, 344, 440)
            }
            inspector?.update(context)
        } else {
            inspector?.removeFromSuperview()
            inspector = nil
        }
        toolbar(context)
        var rows: [NSView] = [bar]
        if let message = c.bannerMessage {
            rows.append(NSStackView.row([
                RewindUI.symbol(c.isErrorBanner ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"),
                RewindUI.label(message, lines: 2), NSView.spring(),
                RewindUI.icon("xmark", AppStrings.dismissBannerLabel(in: lang), ID.bannerDismiss) { c.dismissBanner() }
            ]).surface(c.isErrorBanner ? .systemOrange : .systemGreen, opacity: 0.12))
        }
        if p.compareBench.isActive {
            let view = bench ?? LibraryCompareBenchView()
            bench = view
            view.update(context)
            rows.append(view)
        } else {
            bench = nil
            switch c.libraryLayoutMode {
            case .bentoCards: grid.update(context); rows.append(grid)
            case .sessionTimeline: timeline.update(context); rows.append(timeline)
            case .readingStrip: reading.update(context); rows.append(reading)
            }
        }
        if c.placePicker != nil {
            let view = picker ?? HUDPlacePickerView()
            picker = view
            view.update(coordinator: c, language: lang)
            rows.append(view)
        } else { picker = nil }
        if let pending = c.pendingDeleteConfirmation {
            let message = AppStrings.deleteConfirmationMessage(count: pending.cardIDs.count,
                allOfflinePending: pending.allOfflinePending, in: lang)
            rows.append(RewindUI.deleteBar(message, coordinator: c, bar: ID.deleteConfirm,
                                           cancel: ID.deleteConfirmCancel, confirm: ID.deleteConfirmConfirm))
        }
        if !ids.isEmpty && c.conversationDraft == nil { rows.append(dock(context, ids)) }
        center.display(rows)
        if let model = c.conversationDraft {
            let view = draft ?? HUDConversationDraftView()
            view.update(coordinator: c, draft: model, language: lang, onCommand: command)
            if draft == nil {
                draft = view
                let overlay = ClipSurface { [resign] in
                    if !c.isLaunchingConversation { resign(); c.dismissConversationDraft() }
                }
                let card = ClipSurface(onPress: {})
                card.install(view.surface(.windowBackgroundColor, opacity: 1, inset: 14))
                overlay.install(card, inset: 22)
                overlay.wantsLayer = true
                overlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
                workspace.pin(overlay)
            }
        } else if draft != nil {
            workspace.subviews.last?.removeFromSuperview()
            draft = nil
        }
        if token != focus.searchFocusToken {
            token = focus.searchFocusToken
            window?.makeFirstResponder(search)
        }
    }

    private func toolbar(_ context: LibraryContext) {
        let c = coordinator
        let lang = c.language
        let title = AppStrings.libraryScopeTitle(c.libraryScope, placeTitle: c.placeTitle(for:), in: lang)
        search.configure(AppStrings.librarySearchPlaceholder(in: lang), id: ID.searchField)
        search.reflect(c.librarySearchText)
        var tools: [NSView] = [RewindUI.label(title, size: 16, weight: .semibold),
                               RewindUI.caption(String(context.projection.visibleItems.count)), search]
        if !c.librarySearchText.isEmpty {
            tools.append(RewindUI.icon("xmark.circle.fill", AppStrings.libraryClearSearchLabel(in: lang),
                                       ID.searchClear) { c.applyFilter(.searchLibrary("")) })
        }
        for mode in LibraryLayoutMode.allCases {
            let icon: String = switch mode {
            case .bentoCards: "rectangle.grid.2x2"
            case .sessionTimeline: "list.bullet.indent"
            case .readingStrip: "text.alignleft"
            }
            let button = context.button("", ID.layout(mode), .setLayoutMode(mode), symbol: icon)
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel(AppStrings.libraryLayoutTitle(mode, in: lang))
            button.select(c.libraryLayoutMode == mode)
            button.contentTintColor = c.libraryLayoutMode == mode ? .controlAccentColor : .secondaryLabelColor
            tools.append(button)
        }
        tools.append(RewindUI.icon("arrow.clockwise", AppStrings.syncNow(in: lang), ID.toolbarRefresh) {
            Task { await c.refreshLibraryWorkspace() }
        })
        tools.append(RewindUI.icon("sidebar.right", AppStrings.libraryInspectorToggleHelp(in: lang), ID.toolbarInspectorToggle) {
            c.isLibraryInspectorPresented.toggle()
        })
        bar.display(tools)
    }

    private func dock(_ context: LibraryContext, _ ids: [String]) -> NSView {
        let lang = context.lang
        let canCompare = (2...4).contains(ids.count)
        let row = NSStackView.row([
            RewindUI.caption(AppStrings.libraryHandoffSelectedCount(ids.count, in: lang)),
            context.button(AppStrings.libraryClearSelectionButton(in: lang), ID.handoffDockClear, .clearChecked),
            context.button(AppStrings.libraryBatchPlaceButton(in: lang), ID.handoffDockPlace, .openPlacePicker(clipIDs: ids)),
            NSView.spring()
        ])
        if canCompare {
            row.addArrangedSubview(context.button(AppStrings.libraryCompareShortcutButton(in: lang),
                                                  ID.handoffDockCompare, .openCompareBench(ids)))
        }
        row.addArrangedSubview(RewindButton(coordinator.conversationActionTitle, id: ID.handoffDockLaunch, role: .primary) {
            [command] in command(.launchConversation)
        }.enabled(!coordinator.isLaunchingConversation))
        return row.surface(.controlAccentColor, opacity: 0.1).identified(ID.handoffDock, role: .group)
            .semantic(AXID.SemanticValue.libraryHandoffDock(selectedCount: ids.count, compareEnabled: canCompare))
    }
}
