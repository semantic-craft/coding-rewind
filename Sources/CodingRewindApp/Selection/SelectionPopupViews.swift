// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

private typealias Metrics = SelectionPopupStyleMetrics

private final class PopupButton: RewindButton {
    private var entered: (() -> Void)?

    func configureRow(selected: Bool, onEnter: @escaping () -> Void) {
        if selected { image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) }
        setAccessibilitySelected(selected)
        alignment = .left
        entered = onEnter
        wantsLayer = true
        layer?.cornerRadius = 5
    }

    private var tracking: NSTrackingArea?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        if let entered { entered() } else if isEnabled { highlight(true) }
    }
    override func mouseExited(with event: NSEvent) { highlight(false) }
}

class PopupSurface: RewindView {
    func setContent(_ content: NSView, radius: CGFloat, padding: CGFloat) {
        let box = content.surface(.controlBackgroundColor, opacity: 1, radius: radius, inset: padding)
        box.borderColor = .labelColor.withAlphaComponent(0.12)
        box.wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        box.shadow = shadow
        install(box, inset: Metrics.shadowOutset)
    }
}

final class SelectionPlacePopoverView: PopupSurface {
    let search = RewindField()
    private var sizeDidChange: (() -> Void)?
    private let model: SelectionPlacePopoverModel
    private let rows = NSStackView.column(spacing: 2)
    private let status = NSStackView.column()
    private lazy var observation = ViewObservation { [weak self] in self?.update() }
    private var items: [SelectionPlacePopoverModel.Row] = []
    private var language: AppLanguage?
    private var height: NSLayoutConstraint!

    init(model: SelectionPlacePopoverModel) {
        self.model = model
        super.init(frame: .zero)
        search.change = { model.search($0) }
        search.submit = { model.commitHighlighted() }
        let scroll = NSScrollView.scrolling(rows)
        height = scroll.heightAnchor.constraint(equalToConstant: 30)
        height.isActive = true
        setContent(NSStackView.column([search, scroll, status], spacing: 5), radius: 10, padding: 7)
        identified(AXID.SelectionPopup.placePopover, role: .group)
    }

    required init?(coder: NSCoder) { fatalError() }

    func endPresentation() {
        observation.stop()
        sizeDidChange = nil
    }

    func beginPresentation(onResize: @escaping () -> Void) {
        sizeDidChange = onResize
        items = []
        observation.start(refreshIfActive: true)
    }

    private func update() {
        let lang = model.language
        search.configure(SelectionPopupStrings.placeSearchPlaceholder(in: lang), id: AXID.SelectionPopup.placeSearch)
        search.reflect(model.query)
        search.isEnabled = !model.isCreating
        let current = model.rows
        let rebuild = items != current || language != lang
        if rebuild {
            language = lang
            items = current
            rows.clearRows()
            for (index, row) in items.enumerated() {
                let button: PopupButton
                let selected: Bool
                switch row {
                case .auto:
                    selected = model.currentPlace == nil
                    button = PopupButton(SelectionPopupStrings.autoMenuOption(in: lang),
                                         id: AXID.SelectionPopup.placeAuto, symbol: "sparkles") { [model] in model.selectAuto() }
                case .place(let place):
                    selected = model.currentPlace == place.ref
                    button = PopupButton(place.title, id: AXID.SelectionPopup.placeOption(place.ref.tag),
                                         symbol: "circle.fill") { [model] in model.selectPlace(place) }
                case .create(let title):
                    selected = false
                    button = PopupButton(SelectionPopupStrings.createProjectRow(title: title, in: lang),
                                         id: AXID.SelectionPopup.placeCreate, symbol: "plus.circle.fill") { [model] in
                        Task { await model.createAndSelectCurrentQuery() }
                    }
                    button.contentTintColor = .controlAccentColor
                }
                button.configureRow(selected: selected) { [model] in model.highlightRow(at: index) }
                rows.appendRow(button.sized(height: 25))
            }
        }
        for (index, row) in rows.arrangedSubviews.enumerated() {
            (row as? NSButton)?.isEnabled = !model.isCreating
            let active = index == model.highlightedIndex
            row.layer?.backgroundColor = active ? NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor : nil
            if active { row.scrollToVisible(row.bounds) }
        }
        height.constant = CGFloat(min(196, max(30, items.count * 27)))
        let previousHeight = status.fittingSize.height
        status.clearRows()
        if model.isCreating {
            status.appendRow(NSStackView.row([RewindUI.spinner(), RewindUI.caption(SelectionPopupStrings.creatingProjectStatus(in: lang))]))
        } else if let error = model.errorMessage {
            status.appendRow(RewindUI.label(error, color: .systemRed, lines: 2))
        } else if !model.trimmedQuery.isEmpty && model.filteredPlaces.isEmpty && !model.canCreatePlace {
            status.appendRow(RewindUI.caption(SelectionPopupStrings.noMatchingPlaces(in: lang)))
        }
        if rebuild || previousHeight != status.fittingSize.height { sizeDidChange?() }
    }
}

final class SelectionPopupView: PopupSurface {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.insetBy(dx: Metrics.shadowOutset, dy: Metrics.shadowOutset).contains(point) else { return nil }
        return super.hitTest(point)
    }

    func update(phase: SelectionPopupPhase, language: AppLanguage, placeBadgeTitle: String?,
                isPlacePopoverOpen: Bool, onStash: @escaping () -> Void, onTogglePlacePopover: @escaping () -> Void) {
        let label = phase.labelText(in: language)
        let row = NSStackView.row(spacing: 4)
        var title = label
        if case .ready(let hint) = phase, let hint, !hint.isEmpty { title += "  " + hint }
        if case .saving = phase { row.addArrangedSubview(RewindUI.spinner()) }
        if case .saved(let offline) = phase {
            row.addArrangedSubview(RewindUI.symbol(offline ? "clock.badge.checkmark" : "checkmark",
                                                   color: offline ? .systemOrange : .systemGreen))
        }
        let stash = PopupButton(title, id: AXID.SelectionPopup.stash, action: onStash)
        stash.font = .systemFont(ofSize: 12, weight: .medium)
        stash.setAccessibilityLabel(label)
        stash.isEnabled = phase.isInteractive
        row.addArrangedSubview(stash.sized(height: Metrics.pillHeight - 2))
        if phase.isInteractive {
            row.addArrangedSubview(RewindUI.label("│", color: .separatorColor))
            let badge = PopupButton(placeBadgeTitle ?? SelectionPopupStrings.autoBadge(in: language),
                                    id: AXID.SelectionPopup.placeBadge,
                                    symbol: isPlacePopoverOpen ? "chevron.up" : "chevron.down", action: onTogglePlacePopover)
            badge.imagePosition = .imageTrailing
            badge.contentTintColor = placeBadgeTitle == nil ? .secondaryLabelColor : .controlAccentColor
            badge.widthAnchor.constraint(lessThanOrEqualToConstant: 122).isActive = true
            badge.setAccessibilityLabel(SelectionPopupStrings.placeBadgeAccessibilityLabel(placeTitle: placeBadgeTitle, in: language))
            row.addArrangedSubview(badge.sized(height: Metrics.pillHeight - 2))
        }
        row.edgeInsets = .init(top: 0, left: 9, bottom: 0, right: 9)
        setContent(row, radius: Metrics.pillHeight / 2, padding: 0)
    }
}
