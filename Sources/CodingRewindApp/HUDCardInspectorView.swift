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
    let actions: HUDCardInspectorActions

    @State private var isTurnsExpanded = true
    @State private var isNotesExpanded = true
    @State private var isEditingMetadata = false

    var body: some View {
        let detail = detailState.resolvedDetail
        let notes = detail?.notes ?? []
        let effectiveSessionID = card.effectiveSessionID(context: detail?.context)
        let dateStyle = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale)
        let formattedDate = card.createdAt.formatted(dateStyle)

        VStack(alignment: .leading, spacing: 6) {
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

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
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
                                    .padding(5)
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
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: isEditingMetadata ? 304 : 220, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.95))
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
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
