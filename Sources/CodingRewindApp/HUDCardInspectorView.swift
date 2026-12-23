// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import SwiftUI

@MainActor
struct HUDCardInspectorActions {
    let host: ClipHostActions
    let copyText: @MainActor () -> Void
    let sourceAction: @MainActor () -> Void
    let exportOriginal: @MainActor () -> Void
    let retry: @MainActor () -> Void
    let close: @MainActor () -> Void
    var updateMetadata: (@MainActor (SnippetMetadataPatch) -> Void)? = nil
    var editingMetadataChanged: (@MainActor (Bool) -> Void)? = nil
}

@MainActor
struct HUDCardInspectorView: View {
    let card: RewindCard
    let detailState: CardDetailLoadState
    let language: AppLanguage
    var isLocked: Bool = false
    var showsCloseButton: Bool = false
    var placeTitle: (PlaceRef) -> String = { $0.slug.rawValue }
    let actions: HUDCardInspectorActions

    @State private var isTurnsExpanded = true
    @State private var isNotesExpanded = true
    @State private var isEditingMetadata = false

    private var hasContextSummaryHeader: Bool {
        (card.title?.isEmpty == false)
            || (card.sessionTopic?.isEmpty == false)
            || (card.contextSummary?.isEmpty == false)
            || !card.places.isEmpty
            || !card.keywords.isEmpty
    }

    var body: some View {
        let detail = detailState.resolvedDetail
        let notes = detail?.notes ?? []
        let effectiveSessionID = card.effectiveSessionID(context: detail?.context)
        let dateStyle = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale)
        let formattedDate = card.createdAt.formatted(dateStyle)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("\(card.sourceTitle) · \(formattedDate)")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if actions.updateMetadata != nil {
                    Button(AppStrings.inspectorEditMetadataButton(in: language)) {
                        let nextState = !isEditingMetadata
                        if nextState {
                            actions.editingMetadataChanged?(true)
                        }
                        isEditingMetadata = nextState
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .font(.system(size: 10.5, weight: isEditingMetadata ? .semibold : .regular))
                    .foregroundStyle(isEditingMetadata ? Color.accentColor : Color.primary)
                    .disabled(isLocked)
                    .accessibilityIdentifier(AXID.HUD.Inspector.editMetadata)
                    .help(AppStrings.inspectorEditMetadataHelp(in: language))
                }
                Button(AppStrings.copyClipTextMenu(in: language), action: actions.copyText)
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .font(.system(size: 10.5))
                    .accessibilityIdentifier(AXID.HUD.Inspector.copyText)
                    .help(AppStrings.inspectorCopyTextHelp(in: language))

                if card.hasOriginal {
                    Button(AppStrings.exportOriginal(in: language), action: actions.exportOriginal)
                        .rewindButtonRole(.toolbar)
                        .accessibilityIdentifier(AXID.HUD.Inspector.exportOriginal)
                }

                if let locator = card.sourceLocator {
                    Button(AppStrings.sourceActionButton(for: locator, in: language), action: actions.sourceAction)
                        .rewindButtonRole(.toolbar)
                        .focusEffectDisabled()
                        .font(.system(size: 10.5))
                        .accessibilityIdentifier(AXID.HUD.Inspector.sourceAction)

                    if case .antigravitySession = locator {
                        Button(AppStrings.wakeAntigravityButton(in: language), action: actions.host.wakeAntigravity)
                            .rewindButtonRole(.toolbar)
                            .focusEffectDisabled()
                            .font(.system(size: 10.5))
                            .accessibilityIdentifier(AXID.HUD.Inspector.wakeAntigravity)
                    } else if case .dshSession = locator {
                        Button(AppStrings.wakeDSHButton(in: language), action: actions.host.wakeDSH)
                            .rewindButtonRole(.toolbar)
                            .focusEffectDisabled()
                            .font(.system(size: 10.5))
                            .accessibilityIdentifier(AXID.HUD.Inspector.wakeDSH)
                    }
                }

                if showsCloseButton {
                    Button(action: actions.close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .accessibilityLabel(AppStrings.inspectorCloseLabel(in: language))
                    .accessibilityIdentifier(AXID.HUD.Inspector.close)
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if isEditingMetadata, let onUpdateMetadata = actions.updateMetadata {
                        SnippetMetadataEditorView(
                            initialDraft: SnippetMetadataDraft(card: card),
                            isDisabled: isLocked,
                            language: language,
                            namespace: .hudInspector,
                            onSave: { patch in
                                onUpdateMetadata(patch)
                                isEditingMetadata = false
                            },
                            onCancel: {
                                isEditingMetadata = false
                            }
                        )
                    }

                    // Prominent "当时在讨论什么" provenance summary card
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Image(systemName: "text.bubble.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.accentColor)
                            Text(AppStrings.paletteContextCardHeading(in: language))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Spacer(minLength: 4)
                            Text("#\(card.sourcePlatform)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        if let title = card.title, !title.isEmpty {
                            Text(title)
                                .font(.system(size: 13, weight: .semibold))
                                .textSelection(.enabled)
                        }

                        if let session = card.sessionTopic, !session.isEmpty {
                            HStack(alignment: .top, spacing: 4) {
                                Text("\(AppStrings.metadataSessionLabel(in: language)):")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(session)
                                    .font(.system(size: 11))
                                    .textSelection(.enabled)
                            }
                        }

                        if let summary = card.contextSummary, !summary.isEmpty {
                            Text(summary)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary.opacity(0.88))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                        }

                        if !card.places.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(card.places, id: \.self) { ref in
                                        Text(placeTitle(ref))
                                            .font(.system(size: 10, weight: .medium))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .frame(maxWidth: 200, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                    }
                                }
                            }
                        }

                        let formattedKeywords = card.keywords.prefix(5).compactMap { keyword -> String? in
                            let normalized = keyword.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "#" })
                            return normalized.isEmpty ? nil : "#\(normalized)"
                        }.joined(separator: "  ")
                        if !formattedKeywords.isEmpty {
                            Text(formattedKeywords)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if !hasContextSummaryHeader {
                            Text(card.sourceTitle)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.accentColor.opacity(0.07))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1)
                            }
                    )

                    ClipProvenanceSectionView(
                        detailState: detailState,
                        sessionID: effectiveSessionID,
                        fallbackPrompt: nil,
                        fullExcerptText: card.verbatimText,
                        isTurnsExpanded: $isTurnsExpanded,
                        language: language,
                        namespace: .hudInspector,
                        style: .hudCompact,
                        onCopySessionID: actions.host.copySessionID,
                        onRetry: actions.retry
                    )

                    if !notes.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Button {
                                isNotesExpanded.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isNotesExpanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                    Text(AppStrings.inspectorNotesHeading(count: notes.count, in: language))
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(.secondary)
                            }
                            .rewindButtonRole(.toolbar)
                            .focusEffectDisabled()
                            .accessibilityIdentifier(AXID.HUD.Inspector.toggleNotes)

                            if isNotesExpanded {
                                ForEach(notes) { note in
                                    let noteDate = note.createdAt.formatted(dateStyle)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(note.author) · \(noteDate)")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                        Text(note.content)
                                            .font(.system(size: 11))
                                            .textSelection(.enabled)
                                    }
                                    .padding(6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.04)))
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.95))
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                }
        )
        .onChange(of: card.id) { _, _ in
            isEditingMetadata = false
        }
        .onChange(of: isLocked) { _, locked in
            if locked {
                isEditingMetadata = false
            }
        }
        .onChange(of: isEditingMetadata) { _, editing in
            actions.editingMetadataChanged?(editing)
        }
        .onDisappear {
            if isEditingMetadata {
                isEditingMetadata = false
                actions.editingMetadataChanged?(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.HUD.Inspector.container)
    }
}
