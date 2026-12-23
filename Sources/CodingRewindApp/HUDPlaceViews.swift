// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

@MainActor
struct HUDSectionBar: View {
    @Bindable var coordinator: AppCoordinator
    let language: AppLanguage
    var isCreatingPlace: Bool = false
    var onToggleCreatePlace: @MainActor () -> Void = {}

    var body: some View {
        let projectPlaces = coordinator.activePlaces.filter { $0.ref.kind == .project }
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach([HUDSection.allHistory, .hot, .unplaced, .map], id: \.self) { section in
                        let selected = !coordinator.isHUDSearching && isSelected(section)
                        Button(AppStrings.hudSectionTitle(section, unplacedCount: coordinator.unplacedCount, in: language)) {
                            coordinator.hudSection = section
                            if section == .allHistory || section == .unplaced {
                                coordinator.hydrateLibraryCacheIfNeeded()
                            }
                        }
                        .rewindButtonRole(.toolbar)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05))
                        )
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier(AXID.HUD.section(section))
                    }

                    if !projectPlaces.isEmpty {
                        Divider()
                            .frame(height: 14)
                            .padding(.horizontal, 2)

                        ForEach(projectPlaces.prefix(8), id: \.ref) { place in
                            let selected = !coordinator.isHUDSearching && coordinator.hudSection == .place(place.ref)
                            Button {
                                Task { @MainActor in
                                    if coordinator.hudSection == .place(place.ref) {
                                        coordinator.hudSection = .allHistory
                                    } else {
                                        await coordinator.showPlace(place.ref)
                                    }
                                }
                            } label: {
                                Text(place.title)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 140, alignment: .leading)
                            }
                            .rewindButtonRole(.toolbar)
                            .font(.system(size: 11, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.8))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                            )
                            .help(place.title)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier(AXID.HUD.scopePlace(place.ref.tag))
                        }
                    }
                }
                .padding(.vertical, 1)
            }

            Button(AppStrings.createProjectChipTitle(in: language), action: onToggleCreatePlace)
                .rewindButtonRole(.toolbar)
                .font(.system(size: 11, weight: isCreatingPlace ? .semibold : .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .strokeBorder(Color.accentColor.opacity(isCreatingPlace ? 0.65 : 0.32), lineWidth: 1)
                        .background(Capsule().fill(Color.accentColor.opacity(isCreatingPlace ? 0.14 : 0.05)))
                )
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier(AXID.HUD.createPlace)
        }
    }

    private func isSelected(_ section: HUDSection) -> Bool {
        if case .place = coordinator.hudSection {
            return section == .map
        }
        return coordinator.hudSection == section
    }
}

@MainActor
struct HUDQuickCreatePlaceView: View {
    @Bindable var coordinator: AppCoordinator
    let language: AppLanguage
    let onDismiss: @MainActor () -> Void

    @State private var title = ""
    @State private var aliasesText = ""
    @State private var externalRefText = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @FocusState private var isTitleFocused: Bool

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var derivedSlug: PlaceSlug? {
        PlaceSlug.derive(from: trimmedTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "folder.badge.plus")
                    .foregroundStyle(Color.accentColor)
                TextField(AppStrings.placeCreateTitlePlaceholder(in: language), text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isTitleFocused)
                    .onSubmit { submit() }
                    .accessibilityIdentifier(AXID.HUD.CreatePlace.title)
                if let slug = derivedSlug {
                    Text("#project/\(slug.rawValue)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 7))

            HStack(spacing: 6) {
                TextField(AppStrings.placePickerAliasesPlaceholder(in: language), text: $aliasesText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier(AXID.HUD.CreatePlace.aliases)

                TextField(AppStrings.placePickerRefPlaceholder(in: language), text: $externalRefText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier(AXID.HUD.CreatePlace.externalRef)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.red)
                    .accessibilityIdentifier(AXID.HUD.CreatePlace.error)
            }

            HStack(spacing: 6) {
                Spacer()
                Button(AppStrings.cancelButton(in: language), action: onDismiss)
                    .rewindButtonRole(.secondary)
                    .controlSize(.small)
                    .accessibilityIdentifier(AXID.HUD.CreatePlace.cancel)
                Button(isSubmitting ? AppStrings.placeCreatingButton(in: language) : AppStrings.placeCreateSubmitButton(in: language)) {
                    submit()
                }
                .rewindButtonRole(.primary)
                .controlSize(.small)
                .disabled(isSubmitting || derivedSlug == nil)
                .accessibilityIdentifier(AXID.HUD.CreatePlace.submit)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.HUD.CreatePlace.container)
        .onAppear { isTitleFocused = true }
    }

    private func submit() {
        guard !isSubmitting, derivedSlug != nil else { return }
        let aliases = aliasesText
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let ref = externalRefText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSubmitting = false }
            do {
                let created = try await coordinator.createPlace(
                    kind: .project,
                    title: trimmedTitle,
                    aliases: aliases,
                    externalRef: ref.isEmpty ? nil : ref
                )
                onDismiss()
                await coordinator.showPlace(created.ref)
            } catch {
                errorMessage = (error as? RewindError)?.localizedDescription(in: language) ?? error.localizedDescription
            }
        }
    }
}

@MainActor
struct HUDPlaceChipStrip: View {
    let snippetID: String
    let refs: [PlaceRef]
    let namespace: AXID.PlaceChipNamespace
    var scopeID: String? = nil
    let title: (PlaceRef) -> String
    let language: AppLanguage
    let onRemove: (PlaceRef) -> Void

    var body: some View {
        if !refs.isEmpty {
            HStack(spacing: 4) {
                ForEach(refs, id: \.self) { ref in
                    let chipTitle = title(ref)
                    HStack(spacing: 3) {
                        Text(chipTitle)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                        Button {
                            onRemove(ref)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .contentShape(Rectangle())
                        }
                        .rewindButtonRole(.toolbar)
                        .focusEffectDisabled()
                        .accessibilityLabel(AppStrings.removePlaceLabel(title: chipTitle, in: language))
                        .accessibilityIdentifier(namespace.remove(snippetID: snippetID, tag: ref.tag, scopeID: scopeID))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(namespace.chip(snippetID: snippetID, tag: ref.tag, scopeID: scopeID))
                }
            }
        }
    }
}

@MainActor
struct HUDRecordRowView: View {
    let record: SnippetRecord
    let isFocused: Bool
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let onFocus: () -> Void
    let onRemovePlace: (PlaceRef) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(AppStrings.snippetStatusBadge(record.status, in: language))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("#\(record.sourcePlatform)").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Text(record.createdAt, format: .dateTime.year().month().day())
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            if let title = record.title {
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            }
            HUDPlaceChipStrip(
                snippetID: record.id,
                refs: record.places,
                namespace: .hud,
                title: placeTitle,
                language: language,
                onRemove: onRemovePlace
            )
            Text(record.verbatimText).font(.system(size: 11.5)).lineLimit(2).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isFocused ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(alignment: .leading) {
            if let color = record.color {
                Rectangle()
                    .fill(color.displayColor)
                    .frame(width: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.HUD.record(record.id))
        .onTapGesture(perform: onFocus)
    }
}

@MainActor
struct HUDPlaceMapView: View {
    @Bindable var coordinator: AppCoordinator
    let language: AppLanguage

    var body: some View {
        let places = coordinator.activePlaces
        let counts = coordinator.placeClipCounts
        if places.isEmpty {
            Text(AppStrings.placeMapEmpty(in: language))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(PlaceKind.allCases, id: \.self) { kind in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(AppStrings.placeKindColumnTitle(kind, in: language))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(places.filter { $0.ref.kind == kind }, id: \.ref) { place in
                                Button {
                                    Task { @MainActor in await coordinator.showPlace(place.ref) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(place.title).lineLimit(1)
                                        Spacer(minLength: 2)
                                        Text("\(counts[place.ref] ?? 0)").foregroundStyle(.secondary)
                                    }
                                    .font(.system(size: 11.5))
                                    .contentShape(Rectangle())
                                }
                                .rewindButtonRole(.toolbar)
                                .accessibilityIdentifier(AXID.HUD.mapPlace(place.ref.tag))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier(AXID.HUD.mapColumn(kind))
                    }
                }
            }
        }
    }
}

@MainActor
struct HUDPlacePickerView: View {
    @Bindable var coordinator: AppCoordinator
    let language: AppLanguage

    @FocusState private var isFocused: Bool
    @State private var showCreateOptions = false
    @State private var aliasesText = ""
    @State private var externalRefText = ""
    @State private var isCreating = false
    @State private var createError: String?

    private var trimmedQuery: String {
        (coordinator.placePicker?.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var derivedSlug: PlaceSlug? {
        PlaceSlug.derive(from: trimmedQuery)
    }

    private var hasExactMatch: Bool {
        guard !trimmedQuery.isEmpty else { return true }
        let lowered = trimmedQuery.lowercased()
        return coordinator.activePlaces.contains { place in
            place.title.lowercased() == lowered
                || place.ref.slug.rawValue == lowered
                || place.ref.tag == lowered
                || "#\(place.ref.tag)" == lowered
        }
    }

    private var canCreateInline: Bool {
        !trimmedQuery.isEmpty && !hasExactMatch && derivedSlug != nil
    }

    var body: some View {
        let matches = coordinator.placePickerMatches
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "mappin.and.ellipse").foregroundStyle(Color.accentColor)
                TextField(
                    AppStrings.placePickerPlaceholder(in: language),
                    text: Binding(
                        get: { coordinator.placePicker?.query ?? "" },
                        set: {
                            createError = nil
                            coordinator.updatePlacePickerQuery($0)
                        }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFocused)
                .onSubmit {
                    if !matches.isEmpty {
                        Task { @MainActor in await coordinator.commitPlacePicker() }
                    } else if canCreateInline {
                        createAndAssign()
                    }
                }
                .accessibilityIdentifier(AXID.PlacePicker.field)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if matches.isEmpty && !canCreateInline {
                Text(AppStrings.placePickerNoMatch(in: language))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(matches.prefix(8).enumerated()), id: \.element.ref) { index, place in
                    Button {
                        Task { @MainActor in await coordinator.commitPlacePicker(place) }
                    } label: {
                        HStack(spacing: 6) {
                            Text(place.title).font(.system(size: 11.5, weight: index == 0 ? .semibold : .regular))
                            Text("#\(place.ref.tag)").font(.system(size: 10)).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .rewindButtonRole(.toolbar)
                    .accessibilityIdentifier(AXID.PlacePicker.option(place.ref.tag))
                }
            }

            if canCreateInline, let slug = derivedSlug {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Button {
                            createAndAssign()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                                Text(
                                    isCreating
                                        ? AppStrings.placeCreatingButton(in: language)
                                        : AppStrings.placePickerCreateRow(query: trimmedQuery, in: language)
                                )
                                .font(.system(size: 11.5, weight: .semibold))
                                Text("#project/\(slug.rawValue)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .rewindButtonRole(.toolbar)
                        .disabled(isCreating)
                        .accessibilityIdentifier(AXID.PlacePicker.create)

                        Button {
                            showCreateOptions.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: showCreateOptions ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                Text(AppStrings.placePickerOptionsToggle(in: language))
                                    .font(.system(size: 10))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .rewindButtonRole(.toolbar)
                        .focusEffectDisabled()
                        .accessibilityIdentifier(AXID.PlacePicker.toggleOptions)
                    }

                    if showCreateOptions {
                        HStack(spacing: 6) {
                            TextField(AppStrings.placePickerAliasesPlaceholder(in: language), text: $aliasesText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .accessibilityIdentifier(AXID.PlacePicker.aliases)

                            TextField(AppStrings.placePickerRefPlaceholder(in: language), text: $externalRefText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .accessibilityIdentifier(AXID.PlacePicker.externalRef)
                        }
                    }

                    if let createError {
                        Text(createError)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.red)
                            .accessibilityIdentifier(AXID.PlacePicker.error)
                    }
                }
                .padding(.top, matches.isEmpty ? 0 : 2)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.PlacePicker.container)
        .onAppear { isFocused = true }
    }

    private func createAndAssign() {
        guard !isCreating, canCreateInline else { return }
        let title = trimmedQuery
        let aliases = aliasesText
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let ref = externalRefText.trimmingCharacters(in: .whitespacesAndNewlines)
        isCreating = true
        createError = nil
        Task { @MainActor in
            defer { isCreating = false }
            do {
                let created = try await coordinator.createPlace(
                    kind: .project,
                    title: title,
                    aliases: aliases,
                    externalRef: ref.isEmpty ? nil : ref
                )
                await coordinator.commitPlacePicker(created)
            } catch {
                createError = (error as? RewindError)?.localizedDescription(in: language) ?? error.localizedDescription
            }
        }
    }
}
