// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class HUDSectionBar: RewindView {
    private let scopes = NSStackView.row()
    private let create = RewindButton("", id: AXID.HUD.createPlace, role: .chip) {}
    private var buttons: [HUDSection: RewindButton] = [:]
    private weak var coordinator: AppCoordinator?

    func update(coordinator: AppCoordinator, language: AppLanguage, isCreatingPlace: Bool,
                onToggleCreatePlace: @escaping () -> Void) {
        self.coordinator = coordinator
        if subviews.isEmpty {
            create.setContentHuggingPriority(.required, for: .horizontal)
            install(NSStackView.row([NSScrollView.scrolling(scopes, horizontal: true), create]))
        }
        let projects = coordinator.activePlaces.filter { $0.ref.kind == .project }.prefix(8)
        let sections: [HUDSection] = [.allHistory, .hot, .unplaced, .map] + projects.map { .place($0.ref) }
        let count = coordinator.unplacedCount
        var selected = coordinator.hudSection
        if case .place = selected { selected = .map }
        for (index, section) in sections.enumerated() {
            let button: RewindButton
            if let existing = buttons[section] {
                button = existing
            } else {
                button = RewindButton("", role: .chip) { [weak self] in self?.choose(section) }
                buttons[section] = button
            }
            if case .place(let ref) = section {
                button.title = coordinator.placeTitle(for: ref)
                button.identified(AXID.HUD.scopePlace(ref.tag), label: button.title)
            } else {
                button.title = AppStrings.hudSectionTitle(section, unplacedCount: count, in: language)
                button.identified(AXID.HUD.section(section))
            }
            button.select(!coordinator.isHUDSearching && (section == selected || section == coordinator.hudSection))
            if index >= scopes.arrangedSubviews.count || scopes.arrangedSubviews[index] !== button {
                button.removeFromSuperview()
                scopes.insertArrangedSubview(button, at: index)
                button.widthAnchor.constraint(lessThanOrEqualToConstant: 156).isActive = true
            }
        }
        for section in buttons.keys where !sections.contains(section) {
            buttons.removeValue(forKey: section)?.removeFromSuperview()
        }
        create.title = AppStrings.createProjectChipTitle(in: language)
        create.select(isCreatingPlace)
        create.invoke = onToggleCreatePlace
    }

    private func choose(_ section: HUDSection) {
        guard let coordinator else { return }
        if case .place(let ref) = section {
            if coordinator.hudSection == section {
                coordinator.hudSection = .allHistory
            } else {
                Task { await coordinator.showPlace(ref) }
            }
        } else {
            coordinator.hudSection = section
            if section == .allHistory || section == .unplaced {
                coordinator.hydrateLibraryCacheIfNeeded()
            }
        }
    }
}

final class HUDPlaceChipStrip: RewindView {
    private var names: [String] = []
    private var identifiers: [String] = []
    private var language: AppLanguage?
    private var remove: ((PlaceRef) -> Void)?

    func update(snippetID: String, refs: [PlaceRef], namespace: AXID.PlaceChipNamespace,
                scopeID: String? = nil, title: (PlaceRef) -> String, language: AppLanguage,
                onRemove: @escaping (PlaceRef) -> Void) {
        remove = onRemove
        let names = refs.map(title)
        let ids = refs.map { namespace.chip(snippetID: snippetID, tag: $0.tag, scopeID: scopeID) }
        guard self.names != names || identifiers != ids || self.language != language else { return }
        self.names = names
        self.language = language
        identifiers = ids
        let row = NSStackView.row(spacing: 4)
        for (index, ref) in refs.enumerated() {
            let name = names[index]
            let button = RewindButton("", symbol: "xmark") { [weak self] in self?.remove?(ref) }
            button.identified(namespace.remove(snippetID: snippetID, tag: ref.tag, scopeID: scopeID),
                              label: AppStrings.removePlaceLabel(title: name, in: language))
            button.controlSize = .mini
            button.imagePosition = .imageOnly
            let chip = NSStackView.row([RewindUI.label(name, size: 10.5, weight: .medium), button], spacing: 2)
                .surface(.controlAccentColor, opacity: 0.12, radius: 10, inset: 2)
            row.addArrangedSubview(chip.identified(ids[index], role: .group))
        }
        row.addArrangedSubview(NSView.spring())
        install(row)
    }
}

final class HUDRecordRowView: RewindView {
    private var onFocus: (() -> Void)?

    func update(record: SnippetRecord, isFocused: Bool, placeTitle: (PlaceRef) -> String,
                language: AppLanguage, onFocus: @escaping () -> Void, onRemovePlace: @escaping (PlaceRef) -> Void) {
        self.onFocus = onFocus
        identified(AXID.HUD.record(record.id), role: .group)
        setAccessibilitySelected(isFocused)
        let content = NSStackView.column(spacing: 4)
        content.appendRow(NSStackView.row([
            RewindUI.caption(AppStrings.snippetStatusBadge(record.status, in: language)),
            RewindUI.caption("#\(record.sourcePlatform)"), NSView.spring(),
            RewindUI.caption(record.createdAt.formatted(.dateTime.year().month().day().locale(language.locale)))
        ]))
        if let title = record.title { content.appendRow(RewindUI.label(title, size: 12, weight: .semibold)) }
        if !record.places.isEmpty {
            let chips = HUDPlaceChipStrip()
            chips.update(snippetID: record.id, refs: record.places, namespace: .hud,
                         title: placeTitle, language: language, onRemove: onRemovePlace)
            content.appendRow(chips)
        }
        content.appendRow(RewindUI.label(record.verbatimText, color: .secondaryLabelColor, lines: 2))
        let box = content.surface(isFocused ? .controlAccentColor : .controlBackgroundColor, opacity: isFocused ? 0.1 : 1)
        if isFocused { box.borderColor = .controlAccentColor }
        install(box)
        if let color = record.color {
            let bar = NSBox()
            bar.boxType = .custom
            bar.fillColor = color.tint
            bar.borderWidth = 0
            bar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.widthAnchor.constraint(equalToConstant: 3),
                bar.topAnchor.constraint(equalTo: topAnchor, constant: 6), bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
            ])
        }
    }

    override func mouseDown(with event: NSEvent) { onFocus?() }
    override func accessibilityPerformPress() -> Bool { onFocus?(); return true }
}

final class HUDPlaceMapView: RewindView {
    func update(coordinator: AppCoordinator, language: AppLanguage) {
        let places = coordinator.activePlaces
        guard !places.isEmpty else {
            let message = RewindUI.label(AppStrings.placeMapEmpty(in: language), color: .secondaryLabelColor)
            message.alignment = .center
            install(NSStackView.column([NSView.spring(), message, NSView.spring()]))
            return
        }
        let counts = coordinator.placeClipCounts
        let columns = NSStackView.row(spacing: 10)
        columns.alignment = .top
        columns.distribution = .fillEqually
        for kind in PlaceKind.allCases {
            let heading = AppStrings.placeKindColumnTitle(kind, in: language)
            let column = NSStackView.column([RewindUI.caption(heading)], spacing: 4)
                .identified(AXID.HUD.mapColumn(kind), label: heading, role: .group)
            for place in places where place.ref.kind == kind {
                let title = "\(place.title)    \(counts[place.ref] ?? 0)"
                let option = RewindButton(title, id: AXID.HUD.mapPlace(place.ref.tag)) {
                    Task { await coordinator.showPlace(place.ref) }
                }
                option.alignment = .left
                column.appendRow(option)
            }
            columns.addArrangedSubview(column)
        }
        let document = RewindView()
        document.install(columns, inset: 4)
        install(NSScrollView.scrolling(document))
    }
}

class PlaceForm: RewindView {
    fileprivate let title = RewindField()
    fileprivate let aliases = RewindField()
    fileprivate let external = RewindField()
    fileprivate let error = RewindUI.label("", size: 10.5, color: .systemRed, lines: 0)
    fileprivate let options = NSStackView.row()
    fileprivate let form = NSStackView.column(spacing: 6)
    fileprivate let titleRow = NSStackView.row()
    fileprivate weak var coordinator: AppCoordinator?
    fileprivate var language: AppLanguage = .zhHans
    fileprivate var submitting = false

    fileprivate func configure(_ coordinator: AppCoordinator, _ language: AppLanguage, picker: Bool) {
        self.coordinator = coordinator
        self.language = language
        typealias Quick = AXID.HUD.CreatePlace
        typealias Picker = AXID.PlacePicker
        if subviews.isEmpty {
            identified(picker ? Picker.container : Quick.container, role: .group)
            titleRow.addArrangedSubview(RewindUI.symbol(picker ? "mappin.and.ellipse" : "folder.badge.plus"))
            titleRow.addArrangedSubview(title)
            form.appendRow(titleRow)
            options.distribution = .fillEqually
            options.addArrangedSubview(aliases)
            options.addArrangedSubview(external)
            error.identified(picker ? Picker.error : Quick.error)
            error.isHidden = true
            install(form.surface(.controlAccentColor, opacity: 0.07))
        }
        title.configure(picker ? AppStrings.placePickerPlaceholder(in: language) : AppStrings.placeCreateTitlePlaceholder(in: language),
                        id: picker ? Picker.field : Quick.title)
        aliases.configure(AppStrings.placePickerAliasesPlaceholder(in: language), id: picker ? Picker.aliases : Quick.aliases)
        external.configure(AppStrings.placePickerRefPlaceholder(in: language), id: picker ? Picker.externalRef : Quick.externalRef)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(title)
    }

    fileprivate var query: String { title.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    fileprivate func create(refresh: @escaping () -> Void, success: @escaping (AppCoordinator, PlaceRecord) async -> Void) {
        guard !submitting, let coordinator, PlaceSlug.derive(from: query) != nil else { return }
        let name = query
        let names = aliases.stringValue.split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let ref = external.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        submitting = true
        error.isHidden = true
        refresh()
        Task { [weak self] in
            defer { self?.submitting = false; refresh() }
            do {
                let place = try await coordinator.createPlace(kind: .project, title: name, aliases: names,
                                                              externalRef: ref.isEmpty ? nil : ref)
                await success(coordinator, place)
            } catch {
                guard let self else { return }
                self.error.stringValue = (error as? RewindError)?.localizedDescription(in: self.language) ?? error.localizedDescription
                self.error.isHidden = false
            }
        }
    }
}

final class HUDQuickCreatePlaceView: PlaceForm {
    private typealias IDs = AXID.HUD.CreatePlace
    private let slug = RewindUI.caption("")
    private let cancel = RewindButton("", id: IDs.cancel, role: .secondary) {}
    private let submit = RewindButton("", id: IDs.submit, role: .primary) {}

    func update(coordinator: AppCoordinator, language: AppLanguage, onDismiss: @escaping () -> Void) {
        configure(coordinator, language, picker: false)
        if title.change == nil {
            titleRow.addArrangedSubview(slug)
            slug.widthAnchor.constraint(lessThanOrEqualTo: titleRow.widthAnchor, multiplier: 0.45).isActive = true
            form.appendRow(options)
            form.appendRow(error)
            form.appendRow(NSStackView.row([NSView.spring(), cancel, submit]))
            title.change = { [weak self] _ in
                self?.error.isHidden = true
                self?.refresh()
            }
            submit.invoke = { [weak self] in
                self?.create(refresh: { [weak self] in self?.refresh() }) { [weak self] coordinator, place in
                    guard let self, window != nil else { return }
                    cancel.invoke()
                    await coordinator.showPlace(place.ref)
                }
            }
            title.submit = submit.invoke
        }
        cancel.title = AppStrings.cancelButton(in: language)
        cancel.invoke = onDismiss
        refresh()
    }

    private func refresh() {
        let derived = PlaceSlug.derive(from: query)
        slug.stringValue = derived.map { "#project/\($0.rawValue)" } ?? ""
        submit.title = submitting ? AppStrings.placeCreatingButton(in: language) : AppStrings.placeCreateSubmitButton(in: language)
        submit.isEnabled = !submitting && derived != nil
    }
}

final class HUDPlacePickerView: PlaceForm {
    private typealias IDs = AXID.PlacePicker
    private let results = NSStackView.column(spacing: 3)
    private let createRow = NSStackView.row()
    private let add = RewindButton("", id: IDs.create) {}
    private let toggle = RewindButton("", id: IDs.toggleOptions) {}
    private var expanded = false
    private var matches: [PlaceRecord] = []
    private var renderedLanguage: AppLanguage?
    private var canCreate = false

    func update(coordinator: AppCoordinator, language: AppLanguage) {
        configure(coordinator, language, picker: true)
        if title.change == nil {
            form.appendRow(results)
            add.alignment = .left
            add.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            createRow.addArrangedSubview(add)
            createRow.addArrangedSubview(toggle)
            form.appendRow(createRow)
            form.appendRow(options)
            form.appendRow(error)
            title.change = { [weak self] text in
                self?.error.isHidden = true
                self?.coordinator?.updatePlacePickerQuery(text)
                self?.refresh()
            }
            title.submit = { [weak self] in
                guard let self else { return }
                if let first = matches.first { choose(first) } else { createAndAssign() }
            }
            toggle.invoke = { [weak self] in
                self?.expanded.toggle()
                self?.refresh()
            }
            add.invoke = { [weak self] in self?.createAndAssign() }
        }
        let value = coordinator.placePicker?.query ?? ""
        if title.stringValue != value, (title.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            title.stringValue = value
        }
        refresh()
    }

    private func refresh() {
        guard let coordinator else { return }
        let slug = PlaceSlug.derive(from: query)
        let lower = query.lowercased()
        let exact = coordinator.activePlaces.contains {
            [$0.title.lowercased(), $0.ref.slug.rawValue, $0.ref.tag, "#\($0.ref.tag)"].contains(lower)
        }
        canCreate = !lower.isEmpty && !exact && slug != nil
        let candidates = Array(coordinator.placePickerMatches.prefix(8))
        if matches != candidates || renderedLanguage != language || candidates.isEmpty {
            matches = candidates
            renderedLanguage = language
            results.clearRows()
            for place in candidates {
                let button = RewindButton("\(place.title)    #\(place.ref.tag)", id: IDs.option(place.ref.tag)) { [weak self] in
                    self?.choose(place)
                }
                button.alignment = .left
                results.appendRow(button)
            }
            if matches.isEmpty && !canCreate {
                results.appendRow(RewindUI.caption(AppStrings.placePickerNoMatch(in: language)))
            }
        }
        results.isHidden = matches.isEmpty && canCreate
        createRow.isHidden = !canCreate
        options.isHidden = !canCreate || !expanded
        let actionTitle = submitting ? AppStrings.placeCreatingButton(in: language)
            : AppStrings.placePickerCreateRow(query: query, in: language)
        add.title = actionTitle + (slug.map { "    #project/\($0.rawValue)" } ?? "")
        add.setAccessibilityLabel(actionTitle)
        add.isEnabled = !submitting
        toggle.title = AppStrings.placePickerOptionsToggle(in: language)
        toggle.image = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        toggle.imagePosition = .imageLeading
        toggle.setAccessibilityExpanded(expanded)
        invalidateIntrinsicContentSize()
    }

    private func choose(_ place: PlaceRecord) {
        guard !submitting, let coordinator, let picker = coordinator.placePicker else { return }
        Task {
            guard coordinator.placePicker?.sessionID == picker.sessionID else { return }
            await coordinator.commitPlacePicker(place)
        }
    }

    private func createAndAssign() {
        guard canCreate, let picker = coordinator?.placePicker else { return }
        create(refresh: { [weak self] in self?.refresh() }) { coordinator, place in
            guard coordinator.placePicker?.sessionID == picker.sessionID else { return }
            await coordinator.commitPlacePicker(place)
        }
    }
}
