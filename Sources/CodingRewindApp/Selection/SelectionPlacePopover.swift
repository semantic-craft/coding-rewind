// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Observation

// MARK: - Inline Project Quick Switcher / Creator Popover

@MainActor
@Observable
package final class SelectionPlacePopoverModel {
    package enum Row: Equatable {
        case auto
        case place(PlaceRecord)
        case create(String)
    }

    package var query: String = "" {
        didSet {
            errorMessage = nil
            reconcileHighlightAfterQueryChange()
        }
    }
    package var places: [PlaceRecord] = []
    package var currentPlace: PlaceRef?
    package private(set) var language: AppLanguage = .zhHans
    package private(set) var highlightedIndex: Int = 0
    package private(set) var isCreating: Bool = false
    package var errorMessage: String?

    @ObservationIgnored private var onSelect: @MainActor (PlaceRef?) -> Void = { _ in }
    @ObservationIgnored private var onCreate: (@MainActor (String) async throws -> PlaceRecord)?
    @ObservationIgnored private var onDismiss: @MainActor () -> Void = {}

    package init() {}

    func updateLanguage(_ language: AppLanguage) {
        guard self.language != language else { return }
        self.language = language
    }

    package var activePlaces: [PlaceRecord] {
        places.filter { !$0.archived && $0.ref.kind != .person }
    }

    package var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package var filteredPlaces: [PlaceRecord] {
        let needle = trimmedQuery
        guard !needle.isEmpty else {
            return activePlaces
        }
        return PlaceRecord.fuzzyMatches(needle, in: activePlaces)
    }

    package var hasExactMatch: Bool {
        let needle = trimmedQuery.lowercased()
        guard !needle.isEmpty else { return true }
        return activePlaces.contains { place in
            place.title.lowercased() == needle
                || place.ref.slug.rawValue.lowercased() == needle
                || place.ref.tag.lowercased() == needle
                || place.aliases.contains { $0.lowercased() == needle }
        }
    }

    package var canCreatePlace: Bool {
        !trimmedQuery.isEmpty && !hasExactMatch && onCreate != nil
    }

    package var rows: [Row] {
        var result: [Row] = [.auto]
        result.append(contentsOf: filteredPlaces.prefix(8).map(Row.place))
        if canCreatePlace {
            result.append(.create(trimmedQuery))
        }
        return result
    }

    package func configure(
        places: [PlaceRecord],
        currentPlace: PlaceRef?,
        language: AppLanguage,
        onSelect: @escaping @MainActor (PlaceRef?) -> Void,
        onCreate: (@MainActor (String) async throws -> PlaceRecord)?,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        self.places = places
        self.currentPlace = currentPlace
        self.language = language
        self.onSelect = onSelect
        self.onCreate = onCreate
        self.onDismiss = onDismiss
        self.isCreating = false
        self.errorMessage = nil
        self.query = ""
        if let currentPlace,
           let idx = rows.firstIndex(where: {
               if case .place(let record) = $0 { return record.ref == currentPlace }
               return false
           }) {
            highlightedIndex = idx
        } else {
            highlightedIndex = 0
        }
    }

    func highlightRow(at index: Int) {
        guard index != highlightedIndex, rows.indices.contains(index) else { return }
        highlightedIndex = index
    }

    func search(_ text: String) {
        guard !isCreating else { return }
        query = text
    }

    package func moveHighlight(delta: Int) {
        let count = rows.count
        guard count > 0 else {
            highlightedIndex = 0
            return
        }
        let next = (highlightedIndex + delta) % count
        highlightedIndex = next >= 0 ? next : next + count
    }

    package func selectAuto() {
        guard !isCreating else { return }
        currentPlace = nil
        onSelect(nil)
        onDismiss()
    }

    package func selectPlace(_ record: PlaceRecord) {
        guard !isCreating else { return }
        currentPlace = record.ref
        onSelect(record.ref)
        onDismiss()
    }

    @discardableResult
    package func createAndSelectCurrentQuery() async -> PlaceRecord? {
        let title = trimmedQuery
        guard !title.isEmpty, let onCreate, !isCreating else { return nil }
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }
        do {
            let created = try await onCreate(title)
            if !places.contains(where: { $0.ref == created.ref }) {
                places.append(created)
            }
            currentPlace = created.ref
            onSelect(created.ref)
            onDismiss()
            return created
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    package func commitHighlighted() {
        let currentRows = rows
        guard currentRows.indices.contains(highlightedIndex) else { return }
        switch currentRows[highlightedIndex] {
        case .auto:
            selectAuto()
        case .place(let record):
            selectPlace(record)
        case .create:
            Task { @MainActor [weak self] in
                await self?.createAndSelectCurrentQuery()
            }
        }
    }

    private func reconcileHighlightAfterQueryChange() {
        let currentRows = rows
        guard !currentRows.isEmpty else {
            highlightedIndex = 0
            return
        }
        if !trimmedQuery.isEmpty, currentRows.count > 1 {
            highlightedIndex = 1
        } else {
            highlightedIndex = 0
        }
    }
}

@MainActor
package final class SelectionPlacePopoverPanel: NSPanel {
    package let model = SelectionPlacePopoverModel()
    private let panelView: SelectionPlacePopoverView

    package var interactiveFrame: CGRect {
        frame.insetBy(
            dx: SelectionPopupStyleMetrics.shadowOutset,
            dy: SelectionPopupStyleMetrics.shadowOutset
        )
    }

    init() {
        self.panelView = SelectionPlacePopoverView(model: model)
        let outset = SelectionPopupStyleMetrics.shadowOutset
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SelectionPopupStyleMetrics.placePopoverWidth + outset * 2,
                height: 160 + outset * 2
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        contentView = panelView
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    func present(
        anchoredTo capsuleInteractiveFrame: CGRect,
        places: [PlaceRecord],
        currentPlace: PlaceRef?,
        language: AppLanguage,
        onSelect: @escaping @MainActor (PlaceRef?) -> Void,
        onCreate: (@MainActor (String) async throws -> PlaceRecord)?,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        model.configure(
            places: places,
            currentPlace: currentPlace,
            language: language,
            onSelect: onSelect,
            onCreate: onCreate,
            onDismiss: onDismiss
        )
        panelView.beginPresentation { [weak self] in
            self?.position(anchoredTo: capsuleInteractiveFrame)
        }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(panelView.search)
    }

    // AppKit resizes from the top edge. Re-anchor when a create or error
    // row changes the content height above a bottom-edge selection.
    private func position(anchoredTo capsuleInteractiveFrame: CGRect) {
        let outset = SelectionPopupStyleMetrics.shadowOutset
        let fitting = panelView.fittingSize
        let width = SelectionPopupStyleMetrics.placePopoverWidth
        let height = min(
            SelectionPopupStyleMetrics.placePopoverMaxHeight,
            max(84, ceil(fitting.height - outset * 2))
        )
        let popoverSize = CGSize(width: width, height: height)
        let visible = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: capsuleInteractiveFrame,
            releasePoint: CGPoint(x: capsuleInteractiveFrame.midX, y: capsuleInteractiveFrame.midY),
            screens: NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) },
            mainVisibleFrame: NSScreen.main?.visibleFrame
        )
        let origin = SelectionPopupLayout.popoverOrigin(
            popoverSize: popoverSize,
            capsuleInteractiveFrame: capsuleInteractiveFrame,
            visibleFrame: visible
        )
        setFrame(
            NSRect(
                x: origin.x - outset,
                y: origin.y - outset,
                width: popoverSize.width + outset * 2,
                height: popoverSize.height + outset * 2
            ),
            display: true
        )
    }

    func updateLanguage(_ language: AppLanguage) {
        if isVisible { model.updateLanguage(language) }
    }

    func handleKeyDown(_ event: NSEvent, escape: () -> Void) {
        if let editor = firstResponder as? NSTextView, editor.hasMarkedText() { return }
        switch event.keyCode {
        case 53: escape()
        case 126: model.moveHighlight(delta: -1)
        case 125: model.moveHighlight(delta: 1)
        default: break
        }
    }

    func dismiss() {
        panelView.endPresentation()
        orderOut(nil)
    }
}
