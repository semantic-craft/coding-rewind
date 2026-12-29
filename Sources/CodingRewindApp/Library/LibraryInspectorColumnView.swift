// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

@MainActor
struct LibraryInspectorActions {
    let host: ClipHostActions
    let copyExcerpt: @MainActor (String) -> Void
    let retryDetail: @MainActor (String) -> Void
    let dispatchIntent: @MainActor (LibraryUserIntent) -> Void
}

@MainActor
struct LibraryInspectorColumnView: View {
    let item: LibraryClipItem?
    let detailState: CardDetailLoadState
    let relatedItems: [LibraryClipItem]
    let checkedIDs: Set<String>
    let isLocked: Bool
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let actions: LibraryInspectorActions

    @State private var draftNoteText = ""
    @State private var isTurnsExpanded = true
    @State private var isEditingMetadata = false

    var body: some View {
        let resolvedDetail = detailState.resolvedDetail
        Group {
            if let item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        LibraryInspectorHeaderSection(
                            item: item,
                            isLocked: isLocked,
                            isEditingMetadata: $isEditingMetadata,
                            placeTitle: placeTitle,
                            language: language,
                            actions: actions
                        )
                        if let supersededBy = item.supersededBy, let peerTitle = supersededBy.peerTitle {
                            LibraryInspectorSupersededBanner(
                                itemID: item.id,
                                peerID: supersededBy.peerID,
                                peerTitle: peerTitle,
                                rationale: supersededBy.rationale,
                                isArchived: item.status == .synthesized,
                                isLocked: isLocked,
                                language: language,
                                onIntent: actions.dispatchIntent
                            )
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(AppStrings.libraryVerbatimExcerptLabel(in: language)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                Spacer()
                                Button(AppStrings.libraryCopyExcerptButton(in: language)) { actions.copyExcerpt(item.verbatimMarkdown) }
                                    .rewindButtonRole(.toolbar).focusEffectDisabled().font(.system(size: 11))
                                    .accessibilityIdentifier(AXID.Library.Inspector.copyExcerpt)
                            }
                            Text(item.verbatimMarkdown)
                                .font(item.isCodeDominant ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                                .lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10).librarySurface(borderOpacity: 0.08)
                        }
                        Pass1Bridge(ClipProvenanceSectionView()) {
                            $0.update(
                                detailState: detailState,
                                sessionID: item.sourceLocator?.sessionID ?? resolvedDetail?.context?.sessionID,
                                fallbackPrompt: item.precedingPromptEyebrow,
                                fullExcerptText: nil,
                                isTurnsExpanded: isTurnsExpanded,
                                onExpansionChange: { isTurnsExpanded = $0 },
                                language: language,
                                namespace: .libraryInspector,
                                style: .libraryBoxed,
                                onCopySessionID: actions.host.copySessionID,
                                onRetry: { actions.retryDetail(item.id) }
                            )
                        }
                        LibraryInspectorNotesSection(itemID: item.id, notes: resolvedDetail?.notes ?? [], isLocked: isLocked, draftNoteText: $draftNoteText, language: language, onIntent: actions.dispatchIntent)
                        if !item.resolvedLinks.isEmpty {
                            LibraryInspectorKnowledgeLinksSection(
                                itemID: item.id,
                                links: item.resolvedLinks,
                                isLocked: isLocked,
                                language: language,
                                onIntent: actions.dispatchIntent
                            )
                        }
                        if !relatedItems.isEmpty {
                            LibraryInspectorRelatedSection(itemID: item.id, relatedItems: relatedItems, checkedIDs: checkedIDs, language: language, onIntent: actions.dispatchIntent)
                        }
                        Divider()
                        HStack(spacing: 8) {
                            Button(item.status == .synthesized ? AppStrings.libraryUnarchiveButton(in: language) : AppStrings.libraryArchiveButton(in: language)) {
                                actions.dispatchIntent(item.status == .synthesized ? .unarchiveClips([item.id]) : .archiveClips([item.id]))
                            }
                            .rewindButtonRole(.secondary).disabled(isLocked)
                            .accessibilityIdentifier(AXID.Library.Inspector.archive)
                            Spacer()
                            Button(AppStrings.libraryDeleteButton(in: language), role: .destructive) { actions.dispatchIntent(.requestDelete([item.id], immediate: false)) }
                                .rewindButtonRole(.secondary).disabled(isLocked)
                                .accessibilityIdentifier(AXID.Library.Inspector.delete)
                        }
                    }.padding(18)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sidebar.right").font(.system(size: 26)).foregroundStyle(.secondary)
                    Text(AppStrings.libraryEmptyInspectorHint(in: language)).font(.system(size: 12.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: item?.id) { _, _ in
            draftNoteText = ""
            isEditingMetadata = false
        }
        .onChange(of: isLocked) { _, locked in
            if locked {
                isEditingMetadata = false
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.Inspector.container)
    }
}

@MainActor
private struct LibraryInspectorHeaderSection: View {
    let item: LibraryClipItem
    let isLocked: Bool
    @Binding var isEditingMetadata: Bool
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let actions: LibraryInspectorActions

    private var hasMetadataLines: Bool {
        (item.sessionTopic?.isEmpty == false)
            || (item.contextSummary?.isEmpty == false)
            || !item.keywords.isEmpty
            || !item.customTags.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.title).font(.title3.weight(.semibold)).textSelection(.enabled)
                Spacer(minLength: 4)
                Button(AppStrings.inspectorEditMetadataButton(in: language)) {
                    isEditingMetadata.toggle()
                }
                .rewindButtonRole(.toolbar)
                .focusEffectDisabled()
                .font(.system(size: 11, weight: isEditingMetadata ? .semibold : .medium))
                .foregroundStyle(isEditingMetadata ? Color.accentColor : Color.secondary)
                .disabled(isLocked)
                .accessibilityIdentifier(AXID.Library.Inspector.editMetadata)
                .help(AppStrings.libraryEditMetadataHelp(in: language))
            }
            if isEditingMetadata {
                Pass1Bridge(SnippetMetadataEditorView()) {
                    $0.update(
                        initialDraft: SnippetMetadataDraft(item: item),
                        isDisabled: isLocked,
                        language: language,
                        namespace: .libraryInspector,
                        onSave: { patch in
                            actions.dispatchIntent(.updateMetadata(clipID: item.id, patch: patch))
                            isEditingMetadata = false
                        },
                        onCancel: {
                            isEditingMetadata = false
                        }
                    )
                }
            } else if hasMetadataLines {
                VStack(alignment: .leading, spacing: 4) {
                    if let sessionTopic = item.sessionTopic, !sessionTopic.isEmpty {
                        metadataLine(label: AppStrings.metadataSessionLabel(in: language), value: sessionTopic)
                    }
                    if let contextSummary = item.contextSummary, !contextSummary.isEmpty {
                        metadataLine(label: AppStrings.metadataContextLabel(in: language), value: contextSummary)
                    }
                    if !item.keywords.isEmpty {
                        metadataLine(
                            label: AppStrings.metadataKeywordsLabel(in: language),
                            value: item.keywords.joined(separator: ", ")
                        )
                    }
                    if !item.customTags.isEmpty {
                        metadataLine(
                            label: AppStrings.metadataCustomTagsLabel(in: language),
                            value: item.customTags.map { "#\($0)" }.joined(separator: " ")
                        )
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .librarySurface(cornerRadius: 7, fillOpacity: 0.04)
            }
            HStack(spacing: 6) {
                LibraryClipSourceBadge(source: item.source, platform: item.sourcePlatform, language: language)
                Text(item.sourceTitle).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Spacer(minLength: 4)
                if let role = item.role {
                    HStack(spacing: 4) {
                        Image(systemName: role.symbolName)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(AppStrings.snippetRoleName(role, in: language))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(role.displayColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(role.displayColor.opacity(0.14)))
                    .fixedSize()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(AXID.Library.Inspector.rolePill)
                }
                if let color = item.color {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(color.displayColor)
                            .frame(width: 7, height: 7)
                        Text(AppStrings.snippetColorName(color, in: language))
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(color.displayColor.opacity(0.14)))
                    .fixedSize()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(AXID.Library.Inspector.colorPill)
                }
                Text(AppStrings.snippetStatusBadge(item.status, in: language)).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Pass1Bridge(HUDPlaceChipStrip()) {
                    $0.update(
                        snippetID: item.id,
                        refs: item.places,
                        namespace: .libraryInspector,
                        title: placeTitle,
                        language: language
                    ) { ref in
                        actions.dispatchIntent(.removePlace(clipID: item.id, ref: ref))
                    }
                }
                Spacer(minLength: 4)
                Button(AppStrings.libraryChoosePlaceButton(in: language)) { actions.dispatchIntent(.openPlacePicker(clipIDs: [item.id])) }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Library.Inspector.choosePlace)
            }
            if item.hasOriginal {
                Button(AppStrings.exportOriginal(in: language)) { actions.dispatchIntent(.exportOriginal(clipID: item.id)) }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Library.Inspector.exportOriginal)
            }
            if let locator = item.sourceLocator {
                HStack(spacing: 6) {
                    Button(AppStrings.sourceActionButton(for: locator, in: language)) { actions.dispatchIntent(.triggerSourceAction(item)) }
                        .rewindButtonRole(.secondary).accessibilityIdentifier(AXID.Library.Inspector.sourceAction)
                    if case .antigravitySession = locator {
                        Button(AppStrings.wakeAntigravityButton(in: language), action: actions.host.wakeAntigravity)
                            .rewindButtonRole(.secondary)
                            .accessibilityIdentifier(AXID.Library.Inspector.wakeAntigravity)
                    } else if case .dshSession(let sid) = locator {
                        Button(AppStrings.wakeDSHButton(in: language), action: actions.host.wakeDSH)
                            .rewindButtonRole(.secondary)
                            .accessibilityIdentifier(AXID.Library.Inspector.wakeDSH)
                        Button(AppStrings.copySessionIDButton(in: language)) { actions.host.copySessionID(sid) }
                            .rewindButtonRole(.toolbar).focusEffectDisabled()
                            .accessibilityIdentifier(AXID.Library.Inspector.copySessionID)
                    }
                }
            }
        }
    }

    private func metadataLine(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor
private struct LibraryInspectorNotesSection: View {
    let itemID: String
    let notes: [SnippetNote]
    let isLocked: Bool
    @Binding var draftNoteText: String
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(AppStrings.libraryNotesSectionLabel(notes.count, in: language)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(notes) { note in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(note.author).font(.system(size: 10, weight: .semibold))
                        Spacer()
                        Text(note.createdAt, format: .dateTime.month().day().hour().minute()).font(.system(size: 10))
                    }.foregroundStyle(.secondary)
                    Text(note.content).font(.system(size: 11.5)).textSelection(.enabled)
                }.padding(7).frame(maxWidth: .infinity, alignment: .leading).librarySurface(cornerRadius: 6, fillOpacity: 0.04)
            }
            HStack(spacing: 6) {
                TextField(AppStrings.libraryNotePlaceholder(in: language), text: $draftNoteText).textFieldStyle(.roundedBorder).font(.system(size: 11.5)).onSubmit(submitNote).accessibilityIdentifier(AXID.Library.Inspector.noteField)
                Button(AppStrings.libraryAddNoteButton(in: language), action: submitNote).rewindButtonRole(.secondary).disabled(isLocked || draftNoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier(AXID.Library.Inspector.addNote)
            }
        }
    }

    private func submitNote() {
        let trimmed = draftNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isLocked, !trimmed.isEmpty else { return }
        onIntent(.appendNote(clipID: itemID, text: trimmed))
        draftNoteText = ""
    }
}

@MainActor
private struct LibraryInspectorSupersededBanner: View {
    let itemID: String
    let peerID: String
    let peerTitle: String
    let rationale: String?
    let isArchived: Bool
    let isLocked: Bool
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0xB4 / 255.0, green: 0x53 / 255.0, blue: 0x09 / 255.0))
                Text(AppStrings.librarySupersededBannerText(peerTitle, in: language))
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(2)
            }
            if let rationale, !rationale.isEmpty {
                Text(rationale)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Button(AppStrings.libraryViewSupersedingClipButton(in: language)) {
                    onIntent(.focusClip(peerID))
                }
                .rewindButtonRole(.secondary)
                .controlSize(.mini)
                .accessibilityIdentifier(AXID.Library.Inspector.supersededView)
                if !isArchived {
                    Button(AppStrings.libraryArchiveButton(in: language)) {
                        onIntent(.archiveClips([itemID]))
                    }
                    .rewindButtonRole(.secondary)
                    .controlSize(.mini)
                    .disabled(isLocked)
                    .accessibilityIdentifier(AXID.Library.Inspector.supersededArchive)
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0).opacity(0.10)))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0).opacity(0.28), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.Inspector.supersededBanner)
    }
}

@MainActor
private struct LibraryInspectorKnowledgeLinksSection: View {
    let itemID: String
    let links: [ResolvedSnippetLink]
    let isLocked: Bool
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(AppStrings.libraryKnowledgeLinksLabel(links.count, in: language))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                let linkedExistingIDs = links.filter { !$0.isDangling }.map(\.peerID)
                if !linkedExistingIDs.isEmpty {
                    Button(AppStrings.libraryMergeStartChatButton(in: language)) {
                        onIntent(.stageAndOpenHandoff(clipIDs: [itemID] + linkedExistingIDs))
                    }
                    .rewindButtonRole(.secondary)
                    .controlSize(.mini)
                    .accessibilityIdentifier(AXID.Library.Inspector.linksStartChat)
                }
            }
            ForEach(links) { link in
                HStack(alignment: .top, spacing: 6) {
                    Button {
                        guard !link.isDangling else { return }
                        onIntent(.focusClip(link.peerID))
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Image(systemName: link.kind.symbolName)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(link.kind.displayColor)
                                Text(AppStrings.libraryLinkDirectionLabel(kind: link.kind, direction: link.direction, in: language))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(link.kind.displayColor)
                                Text(link.peerTitle ?? AppStrings.libraryDanglingLinkTitle(link.peerID, in: language))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(link.isDangling ? .secondary : .primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            if let rationale = link.rationale, !rationale.isEmpty {
                                Text(rationale)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .disabled(link.isDangling)
                    .accessibilityIdentifier(AXID.Library.Inspector.linkFocus(link.id))

                    if !link.isDangling {
                        Button {
                            onIntent(.openCompareBench([itemID, link.peerID]))
                        } label: {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                        }
                        .rewindButtonRole(.toolbar)
                        .focusEffectDisabled()
                        .help(AppStrings.libraryCompareWithPeerHelp(in: language))
                        .accessibilityLabel(AppStrings.libraryCompareWithPeerHelp(in: language))
                        .accessibilityIdentifier(AXID.Library.Inspector.linkCompare(link.id))
                    }

                    Button {
                        let sourceID = link.direction == .outgoing ? itemID : link.peerID
                        let targetID = link.direction == .outgoing ? link.peerID : itemID
                        onIntent(.removeLink(sourceID: sourceID, targetID: targetID, kind: link.kind))
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .disabled(isLocked)
                    .help(AppStrings.libraryRemoveLinkHelp(in: language))
                    .accessibilityLabel(AppStrings.libraryRemoveLinkHelp(in: language))
                    .accessibilityIdentifier(AXID.Library.Inspector.linkRemove(link.id))
                }
                .padding(7)
                .librarySurface(cornerRadius: 6, fillOpacity: 0.04)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.Inspector.knowledgeLinks)
    }
}

@MainActor
private struct LibraryInspectorRelatedSection: View {
    let itemID: String
    let relatedItems: [LibraryClipItem]
    let checkedIDs: Set<String>
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(AppStrings.libraryRelatedClipsLabel(relatedItems.count, in: language)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(AppStrings.libraryMergeStartChatButton(in: language)) { onIntent(.stageAndOpenHandoff(clipIDs: [itemID] + relatedItems.map(\.id))) }.rewindButtonRole(.secondary).accessibilityIdentifier(AXID.Library.Inspector.mergeStartChat)
            }
            ForEach(relatedItems) { rel in
                Button { onIntent(.focusClip(rel.id)) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: checkedIDs.contains(rel.id) ? "checkmark.circle.fill" : "doc.text").font(.system(size: 11)).foregroundStyle(checkedIDs.contains(rel.id) ? Color.accentColor : Color.secondary)
                        Text(rel.title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.primary).lineLimit(1)
                        Spacer()
                        Text(rel.createdAt, format: .dateTime.month().day()).font(.system(size: 10)).foregroundStyle(.secondary)
                    }.padding(7).librarySurface(cornerRadius: 6, fillOpacity: 0.035).contentShape(Rectangle())
                }
                .rewindButtonRole(.toolbar).focusEffectDisabled()
                .accessibilityIdentifier(AXID.Library.Inspector.related(rel.id))
            }
        }
    }
}
