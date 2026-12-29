// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

@MainActor
struct LibraryReadingStripView: View {
    let projection: LibraryWorkspaceProjection
    let scope: LibraryScope
    let checkedIDs: Set<String>
    let focusedID: String?
    let lockedIDs: Set<String>
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    @State private var expandedClipIDs: Set<String> = []

    var body: some View {
        Group {
            if projection.visibleItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: scope == .tensions ? "checkmark.circle" : "text.alignleft")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(scope == .tensions ? AppStrings.libraryEmptyTensionsHint(in: language) : AppStrings.libraryEmptyScopeTitle(in: language))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    controlBar
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if scope == .tensions && !projection.tensions.isEmpty {
                                tensionGroupedRows
                            } else {
                                ForEach(projection.visibleItems) { item in
                                    stripRow(for: item)
                                }
                            }
                        }
                        .padding(14)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.readingStrip)
    }

    private var controlBar: some View {
        let countSummary = (scope == .tensions && !projection.tensions.isEmpty)
            ? AppStrings.libraryReadingStripTensionSummary(
                tensions: projection.tensions.count,
                clips: projection.visibleItems.count,
                in: language
            )
            : AppStrings.libraryReadingStripItemCount(projection.visibleItems.count, in: language)
        return HStack(spacing: 8) {
            Text(countSummary)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button(AppStrings.libraryReadingStripExpandAll(in: language)) {
                expandedClipIDs = Set(projection.visibleItems.map(\.id))
            }
            .rewindButtonRole(.secondary)
            .controlSize(.mini)
            .accessibilityIdentifier(AXID.Library.readingStripExpandAll)

            Button(AppStrings.libraryReadingStripCollapseAll(in: language)) {
                expandedClipIDs.removeAll()
            }
            .rewindButtonRole(.secondary)
            .controlSize(.mini)
            .disabled(expandedClipIDs.isEmpty)
            .accessibilityIdentifier(AXID.Library.readingStripCollapseAll)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    @ViewBuilder
    private var tensionGroupedRows: some View {
        let itemsByID = Dictionary(uniqueKeysWithValues: projection.visibleItems.map { ($0.id, $0) })
        let groupedIDs = Set(projection.tensions.flatMap(\.involvedClipIDs))
        let remainingItems = projection.visibleItems.filter { !groupedIDs.contains($0.id) }

        ForEach(projection.tensions) { tension in
            let involvedItems = tension.involvedClipIDs.compactMap { itemsByID[$0] }
            if !involvedItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: tension.kind.symbolName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(tension.kind.displayColor)
                        Text(AppStrings.libraryTensionKindTitle(tension.kind, in: language))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(tension.kind.displayColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(tension.kind.displayColor.opacity(0.14)))
                        Text(tensionHeadline(tension))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if tension.involvedClipIDs.count >= 2 {
                            Button(AppStrings.libraryCompareButton(in: language)) {
                                onIntent(.openCompareBench(tension.involvedClipIDs))
                            }
                            .rewindButtonRole(.secondary)
                            .controlSize(.mini)
                            .accessibilityIdentifier(AXID.Library.readingStripTensionCompare(tension.id))
                        }
                        if tension.kind == .supersededActive || tension.kind == .answeredOpenQuestion {
                            Button(AppStrings.libraryArchiveButton(in: language)) {
                                onIntent(.archiveClips([tension.primaryClipID]))
                            }
                            .rewindButtonRole(.secondary)
                            .controlSize(.mini)
                            .disabled(lockedIDs.contains(tension.primaryClipID))
                            .accessibilityIdentifier(AXID.Library.readingStripTensionArchive(tension.id))
                        }
                        Button(AppStrings.libraryTensionSendToChatButton(in: language)) {
                            onIntent(.stageAndOpenHandoff(clipIDs: tension.involvedClipIDs))
                        }
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .accessibilityIdentifier(AXID.Library.readingStripTensionChat(tension.id))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(involvedItems) { item in
                            stripRow(for: item, scopeID: tension.id)
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(tension.kind.displayColor.opacity(0.06))
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(tension.kind.displayColor.opacity(0.22), lineWidth: 1)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(AXID.Library.readingStripTension(tension.id))
            }
        }

        if !remainingItems.isEmpty {
            Text(AppStrings.libraryReadingStripOtherClipsHeading(in: language))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            ForEach(remainingItems) { item in
                stripRow(for: item)
            }
        }
    }

    private func stripRow(for item: LibraryClipItem, scopeID: String? = nil) -> some View {
        let isExpanded = expandedClipIDs.contains(item.id)
        return LibraryReadingStripRowView(
            item: item,
            scopeID: scopeID,
            isExpanded: isExpanded,
            isChecked: checkedIDs.contains(item.id),
            isFocused: focusedID == item.id || (focusedID == nil && projection.inspectedItem?.id == item.id),
            isLocked: lockedIDs.contains(item.id),
            placeTitle: placeTitle,
            language: language,
            onToggleExpanded: {
                if expandedClipIDs.contains(item.id) {
                    expandedClipIDs.remove(item.id)
                } else {
                    expandedClipIDs.insert(item.id)
                }
            },
            onIntent: onIntent
        )
    }

    private func tensionHeadline(_ tension: KnowledgeTension) -> String {
        if let firstRelated = tension.relatedTitles.first, !firstRelated.isEmpty {
            return "\(tension.primaryTitle) ↔ \(firstRelated)"
        }
        return tension.primaryTitle
    }
}

@MainActor
private struct LibraryReadingStripRowView: View {
    let item: LibraryClipItem
    let scopeID: String?
    let isExpanded: Bool
    let isChecked: Bool
    let isFocused: Bool
    let isLocked: Bool
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let onToggleExpanded: @MainActor () -> Void
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        let previewText = item.codePreviewLines.isEmpty ? item.verbatimMarkdown : item.codePreviewLines
        let firstLinkedPeer = item.resolvedLinks.first(where: { !$0.isDangling })

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Button { onIntent(.toggleChecked(item.id)) } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 12.5))
                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                }
                .rewindButtonRole(.toolbar)
                .focusEffectDisabled()
                .disabled(isLocked)
                .accessibilityIdentifier(AXID.Library.readingStripCheck(item.id, scopeID: scopeID))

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
                    .background(Capsule().fill(role.displayColor.opacity(0.13)))
                    .fixedSize()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(AXID.Library.readingStripRole(item.id, scopeID: scopeID))
                }

                Text(item.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(isExpanded ? 2 : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if isFocused {
                            onToggleExpanded()
                        } else {
                            onIntent(.focusClip(item.id))
                        }
                    }

                LibraryClipSourceBadge(source: item.source, platform: item.sourcePlatform, language: language)

                Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                Button(action: onToggleExpanded) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .rewindButtonRole(.toolbar)
                .focusEffectDisabled()
                .accessibilityLabel(
                    isExpanded
                        ? AppStrings.libraryReadingStripCollapseExcerpt(in: language)
                        : AppStrings.libraryReadingStripExpandExcerpt(in: language)
                )
                .accessibilityIdentifier(AXID.Library.readingStripToggle(item.id, scopeID: scopeID))
            }

            if isExpanded {
                if let prompt = item.precedingPromptEyebrow, !prompt.isEmpty {
                    Label(prompt, systemImage: "text.bubble")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }

                Text(item.verbatimMarkdown)
                    .font(item.isCodeDominant ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .librarySurface(cornerRadius: 7, fillOpacity: 0.045, borderOpacity: 0.08)
                    .accessibilityIdentifier(AXID.Library.readingStripExpanded(item.id, scopeID: scopeID))

                if !item.places.isEmpty {
                    Pass1Bridge(HUDPlaceChipStrip()) {
                        $0.update(
                            snippetID: item.id,
                            refs: item.places,
                            namespace: .libraryCard,
                            scopeID: scopeID,
                            title: placeTitle,
                            language: language
                        ) { ref in
                            onIntent(.removePlace(clipID: item.id, ref: ref))
                        }
                    }
                }

                if !item.resolvedLinks.isEmpty {
                    linkBadgeStrip
                }

                HStack(spacing: 8) {
                    if !isFocused {
                        Button(AppStrings.libraryReadingStripFocusInspector(in: language)) {
                            onIntent(.focusClip(item.id))
                        }
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .accessibilityIdentifier(AXID.Library.readingStripFocus(item.id, scopeID: scopeID))
                    }

                    if let peer = firstLinkedPeer {
                        Button(AppStrings.libraryCompareButton(in: language)) {
                            onIntent(.openCompareBench([item.id, peer.peerID]))
                        }
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .accessibilityIdentifier(AXID.Library.readingStripCompare(item.id, scopeID: scopeID))
                    } else if !isFocused {
                        Button(AppStrings.libraryCompareWithFocusedButton(in: language)) {
                            onIntent(.addToCompareBench(item.id))
                        }
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .accessibilityIdentifier(AXID.Library.readingStripCompareWithFocused(item.id, scopeID: scopeID))
                    }

                    if item.sourceLocator != nil {
                        Button(AppStrings.libraryReadingStripOpenSource(in: language)) {
                            onIntent(.triggerSourceAction(item))
                        }
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .accessibilityIdentifier(AXID.Library.readingStripSource(item.id, scopeID: scopeID))
                    }
                    Spacer(minLength: 4)
                }
            } else {
                Text(previewText)
                    .font(item.isCodeDominant ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if isFocused {
                            onToggleExpanded()
                        } else {
                            onIntent(.focusClip(item.id))
                        }
                    }

                if !item.resolvedLinks.isEmpty {
                    linkBadgeStrip
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(isChecked ? Color.accentColor.opacity(0.08) : Color(nsColor: .textBackgroundColor))
        )
        .overlay(alignment: .leading) {
            if let color = item.color {
                Rectangle()
                    .fill(color.displayColor)
                    .frame(width: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(
                    isFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09),
                    lineWidth: isFocused ? 1.5 : 1
                )
        }
        .contentShape(Rectangle())
        .onTapGesture { onIntent(.focusClip(item.id)) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.readingStripRow(item.id, scopeID: scopeID))
    }

    private var linkBadgeStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(item.resolvedLinks.prefix(6)) { link in
                    Button {
                        guard !link.isDangling else { return }
                        onIntent(.openCompareBench([item.id, link.peerID]))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: link.kind.symbolName)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(link.kind.displayColor)
                            Text(AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: link.direction, in: language))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(link.kind.displayColor)
                            Text(link.peerTitle ?? AppStrings.libraryDanglingLinkTitle(link.peerID, in: language))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(link.isDangling ? .secondary : .primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(link.kind.displayColor.opacity(0.09)))
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .disabled(link.isDangling)
                    .accessibilityIdentifier(AXID.Library.readingStripLink(item.id, linkID: link.id, scopeID: scopeID))
                }
            }
        }
    }
}
