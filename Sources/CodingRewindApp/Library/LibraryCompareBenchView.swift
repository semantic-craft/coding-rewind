// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

@MainActor
struct LibraryCompareBenchView: View {
    private enum DrawerTab: String {
        case synthesis
        case links
    }

    private enum DrawerField: Hashable {
        case synthesisTitle
        case synthesisBody
        case linkRationale
    }

    private static let synthesisRoles: [SnippetRole] = [.claim, .decision, .question, .evidence]

    let bench: LibraryCompareBenchProjection
    let focusedID: String?
    let lockedIDs: Set<String>
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    @State private var activeTab: DrawerTab = .synthesis
    @State private var synthesisRole: SnippetRole = .claim
    @State private var synthesisTitle: String = ""
    @State private var synthesisBody: String = ""
    @State private var linkSourceID: String = ""
    @State private var linkTargetID: String = ""
    @State private var linkKind: SnippetLinkKind = .supports
    @State private var linkRationale: String = ""
    @FocusState private var focusedField: DrawerField?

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

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            columnsArea
            Divider()
            bottomWorkbenchDrawer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear { syncLinkEndpoints() }
        .onChange(of: benchItemIDs) { _, _ in syncLinkEndpoints() }
        .onChange(of: linkSourceID) { _, newSource in
            if newSource == linkTargetID {
                linkTargetID = bench.items.first(where: { $0.id != newSource })?.id ?? ""
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.CompareBench.container)
        .accessibilityValue(
            AXID.SemanticValue.libraryCompareBench(
                itemCount: bench.items.count,
                tab: activeTab.rawValue
            )
        )
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text(AppStrings.libraryCompareBenchTitle(count: bench.items.count, in: language))
                .font(.system(size: 13.5, weight: .semibold))
            if !bench.sharedPlaces.isEmpty {
                HStack(spacing: 5) {
                    ForEach(bench.sharedPlaces, id: \.self) { ref in
                        Text(placeTitle(ref))
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    }
                }
            }
            Spacer(minLength: 8)
            Button(AppStrings.libraryCompareSendToChatButton(in: language)) {
                onIntent(.stageAndOpenHandoff(clipIDs: benchItemIDs))
            }
            .rewindButtonRole(.secondary)
            .controlSize(.small)
            .accessibilityIdentifier(AXID.Library.CompareBench.handoff)

            Button(AppStrings.libraryCompareCloseButton(in: language)) {
                onIntent(.closeCompareBench)
            }
            .rewindButtonRole(.secondary)
            .controlSize(.small)
            .accessibilityIdentifier(AXID.Library.CompareBench.close)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.8))
    }

    @ViewBuilder
    private var columnsArea: some View {
        if bench.items.count > 3 {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(bench.items) { item in
                        columnView(for: item)
                            .frame(minWidth: 260, maxWidth: 340, maxHeight: .infinity)
                    }
                }
                .padding(14)
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                ForEach(bench.items) { item in
                    columnView(for: item)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(14)
        }
    }

    private func columnView(for item: LibraryClipItem) -> some View {
        let isFocused = focusedID == item.id
        let itemLinks = bench.internalLinks.filter { $0.sourceID == item.id || $0.targetID == item.id }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let role = item.role {
                    HStack(spacing: 3) {
                        Image(systemName: role.symbolName)
                            .font(.system(size: 9, weight: .semibold))
                        Text(AppStrings.snippetRoleName(role, in: language))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(role.displayColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(role.displayColor.opacity(0.14)))
                    .fixedSize()
                }
                Button {
                    onIntent(.focusClip(item.id))
                } label: {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .rewindButtonRole(.toolbar)
                .focusEffectDisabled()
                .accessibilityIdentifier(AXID.Library.CompareBench.focus(item.id))

                if item.sourceLocator != nil {
                    Button {
                        onIntent(.triggerSourceAction(item))
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .accessibilityLabel(AppStrings.libraryReadingStripOpenSource(in: language))
                    .accessibilityIdentifier(AXID.Library.CompareBench.source(item.id))
                    .help(AppStrings.libraryReadingStripOpenSource(in: language))
                }

                Button {
                    onIntent(.removeFromCompareBench(item.id))
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .rewindButtonRole(.toolbar)
                .focusEffectDisabled()
                .accessibilityLabel(AppStrings.libraryCompareRemoveClipHelp(in: language))
                .help(AppStrings.libraryCompareRemoveClipHelp(in: language))
                .accessibilityIdentifier(AXID.Library.CompareBench.remove(item.id))
            }

            HStack(spacing: 6) {
                LibraryClipSourceBadge(source: item.source, platform: item.sourcePlatform, language: language)
                Spacer(minLength: 4)
                Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let prompt = item.precedingPromptEyebrow, !prompt.isEmpty {
                        Label(prompt, systemImage: "text.bubble")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .librarySurface(cornerRadius: 6, fillOpacity: 0.04)
                    }

                    Text(item.verbatimMarkdown)
                        .font(item.isCodeDominant ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !itemLinks.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(itemLinks) { link in
                                let isOutgoing = link.sourceID == item.id
                                let peerID = isOutgoing ? link.targetID : link.sourceID
                                let peerTitle = itemsByID[peerID]?.title ?? peerID
                                let direction: SnippetLinkDirection = isOutgoing ? .outgoing : .incoming
                                HStack(alignment: .top, spacing: 5) {
                                    Image(systemName: link.kind.symbolName)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(link.kind.displayColor)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: direction, in: language))
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(link.kind.displayColor)
                                            Text(peerTitle)
                                                .font(.system(size: 10.5, weight: .medium))
                                                .lineLimit(1)
                                        }
                                        if let rationale = link.rationale, !rationale.isEmpty {
                                            Text(rationale)
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    Button {
                                        onIntent(.removeLink(sourceID: link.sourceID, targetID: link.targetID, kind: link.kind))
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 16, height: 16)
                                    }
                                    .rewindButtonRole(.toolbar)
                                    .focusEffectDisabled()
                                    .disabled(lockedIDs.contains(link.sourceID))
                                    .accessibilityLabel(AppStrings.libraryRemoveLinkHelp(in: language))
                                    .accessibilityIdentifier(
                                        AXID.Library.CompareBench.linkRemove(id: link.id, isOutgoing: isOutgoing)
                                    )
                                }
                                .padding(6)
                                .librarySurface(cornerRadius: 6, fillOpacity: 0.04)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor).opacity(0.65)))
        .overlay(alignment: .leading) {
            if let color = item.color {
                Rectangle()
                    .fill(color.displayColor)
                    .frame(width: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.10),
                    lineWidth: isFocused ? 1.5 : 1
                )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.CompareBench.column(item.id))
    }

    private var bottomWorkbenchDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                drawerTabButton(
                    tab: .synthesis,
                    title: AppStrings.libraryCompareTabSynthesis(in: language),
                    identifier: AXID.Library.CompareBench.tabSynthesis
                )
                drawerTabButton(
                    tab: .links,
                    title: AppStrings.libraryCompareTabLinks(in: language),
                    identifier: AXID.Library.CompareBench.tabLinks
                )
                Spacer(minLength: 4)
            }

            switch activeTab {
            case .synthesis:
                synthesisDrawerContent
            case .links:
                linksDrawerContent
            }
        }
        .padding(12)
        .background(.bar)
    }

    private func drawerTabButton(tab: DrawerTab, title: String, identifier: String) -> some View {
        let selected = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                )
        }
        .rewindButtonRole(.toolbar)
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private var synthesisDrawerContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(Self.synthesisRoles, id: \.self) { role in
                    let selected = synthesisRole == role
                    Button {
                        synthesisRole = role
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: role.symbolName)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(AppStrings.snippetRoleName(role, in: language))
                                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? role.displayColor : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(selected ? role.displayColor.opacity(0.16) : Color.primary.opacity(0.05))
                        )
                        .overlay {
                            if selected {
                                Capsule().strokeBorder(role.displayColor.opacity(0.45), lineWidth: 1)
                            }
                        }
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier(AXID.Library.CompareBench.synthRole(role))
                }
                Spacer(minLength: 4)
                Button(AppStrings.libraryCompareSynthCreateButton(in: language)) {
                    submitSynthesis()
                }
                .rewindButtonRole(.primary)
                .controlSize(.small)
                .disabled(isSynthesisDisabled)
                .accessibilityIdentifier(AXID.Library.CompareBench.synthCreate)
            }

            TextField(AppStrings.libraryCompareSynthTitlePlaceholder(in: language), text: $synthesisTitle)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .focused($focusedField, equals: .synthesisTitle)
                .onSubmit { focusedField = .synthesisBody }
                .accessibilityLabel(AppStrings.libraryCompareSynthTitlePlaceholder(in: language))
                .accessibilityIdentifier(AXID.Library.CompareBench.synthTitle)

            TextField(
                AppStrings.libraryCompareSynthBodyPlaceholder(in: language),
                text: $synthesisBody,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .lineLimit(2...4)
            .focused($focusedField, equals: .synthesisBody)
            .accessibilityLabel(AppStrings.libraryCompareSynthBodyPlaceholder(in: language))
            .accessibilityIdentifier(AXID.Library.CompareBench.synthBody)
        }
    }

    private var linksDrawerContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker(
                    "",
                    selection: Binding(
                        get: { effectiveSourceID },
                        set: { linkSourceID = $0 }
                    )
                ) {
                    ForEach(bench.items) { item in
                        Text(item.title).tag(item.id)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 120, maxWidth: 180)
                .accessibilityLabel(AppStrings.libraryCompareLinkSourceLabel(in: language))
                .accessibilityIdentifier(AXID.Library.CompareBench.linkSource)

                Picker(
                    "",
                    selection: $linkKind
                ) {
                    ForEach(SnippetLinkKind.allCases, id: \.self) { kind in
                        Text(AppStrings.libraryLinkDirectionLabel(kind: kind, direction: .outgoing, in: language))
                            .tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
                .accessibilityLabel(AppStrings.libraryCompareLinkKindLabel(in: language))
                .accessibilityIdentifier(AXID.Library.CompareBench.linkKind)

                Picker(
                    "",
                    selection: Binding(
                        get: { effectiveTargetID },
                        set: { linkTargetID = $0 }
                    )
                ) {
                    ForEach(bench.items.filter { $0.id != effectiveSourceID }) { item in
                        Text(item.title).tag(item.id)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 120, maxWidth: 180)
                .accessibilityLabel(AppStrings.libraryCompareLinkTargetLabel(in: language))
                .accessibilityIdentifier(AXID.Library.CompareBench.linkTarget)

                TextField(
                    AppStrings.libraryCompareLinkRationalePlaceholder(in: language),
                    text: $linkRationale
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
                .focused($focusedField, equals: .linkRationale)
                .onSubmit { submitLink() }
                .accessibilityLabel(AppStrings.libraryCompareLinkRationalePlaceholder(in: language))
                .accessibilityIdentifier(AXID.Library.CompareBench.linkRationale)

                Button(AppStrings.libraryCompareLinkAddButton(in: language)) {
                    submitLink()
                }
                .rewindButtonRole(.primary)
                .controlSize(.small)
                .disabled(isAddLinkDisabled)
                .accessibilityIdentifier(AXID.Library.CompareBench.linkAdd)
            }

            if !bench.internalLinks.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AppStrings.libraryCompareExistingLinksLabel(bench.internalLinks.count, in: language))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(bench.internalLinks) { link in
                                let sourceTitle = itemsByID[link.sourceID]?.title ?? link.sourceID
                                let targetTitle = itemsByID[link.targetID]?.title ?? link.targetID
                                HStack(spacing: 5) {
                                    Text(sourceTitle)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .lineLimit(1)
                                    Text(AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: .outgoing, in: language))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(link.kind.displayColor)
                                    Text(targetTitle)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .lineLimit(1)
                                    Button {
                                        onIntent(.removeLink(sourceID: link.sourceID, targetID: link.targetID, kind: link.kind))
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .rewindButtonRole(.toolbar)
                                    .focusEffectDisabled()
                                    .disabled(lockedIDs.contains(link.sourceID))
                                    .accessibilityLabel(AppStrings.libraryRemoveLinkHelp(in: language))
                                    .accessibilityIdentifier(AXID.Library.CompareBench.drawerLinkRemove(link.id))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                            }
                        }
                    }
                }
            }
        }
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
        onIntent(.createSynthesisClip(
            title: cleanedTitle,
            text: trimmedBody,
            role: synthesisRole,
            sourceClipIDs: benchItemIDs
        ))
        synthesisTitle = ""
        synthesisBody = ""
    }

    private func submitLink() {
        let source = effectiveSourceID
        let target = effectiveTargetID
        guard !source.isEmpty, !target.isEmpty, source != target else { return }
        let cleanedRationale = SnippetLink.sanitizeRationale(linkRationale)
        onIntent(.addLink(sourceID: source, targetID: target, kind: linkKind, rationale: cleanedRationale))
        linkRationale = ""
    }
}
