// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

extension View {
    func librarySurface(cornerRadius: CGFloat = 8, fillOpacity: Double = 0.045, borderOpacity: Double = 0) -> some View {
        background(RoundedRectangle(cornerRadius: cornerRadius).fill(Color.primary.opacity(fillOpacity)))
            .overlay {
                if borderOpacity > 0 {
                    RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Color.primary.opacity(borderOpacity), lineWidth: 1)
                }
            }
    }
}

@MainActor
struct LibraryClipSourceBadge: View {
    let source: CaptureSourceKind?
    let platform: String
    let language: AppLanguage

    private var symbolName: String {
        switch source {
        case .geminiWeb: return "sparkles"
        case .antigravity: return "bolt.horizontal.circle"
        case .chatGPTApp: return "bubble.left.and.bubble.right"
        case .x: return "at"
        case nil: return "doc.text"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbolName).font(.system(size: 10, weight: .semibold))
            Text(AppStrings.librarySourceDisplayName(source: source, platform: platform, in: language))
                .font(.system(size: 10.5, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(.secondary)

    }
}

@MainActor
struct LibraryBentoGridView: View {
    let projection: LibraryWorkspaceProjection
    let scope: LibraryScope
    let checkedIDs: Set<String>
    let focusedID: String?
    let lockedIDs: Set<String>
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    private let columns = [GridItem(.adaptive(minimum: 278, maximum: 540), spacing: 14)]

    var body: some View {
        if projection.visibleItems.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: scope == .tensions ? "checkmark.circle" : "tray").font(.system(size: 28)).foregroundStyle(.secondary)
                Text(scope == .tensions ? AppStrings.libraryEmptyTensionsHint(in: language) : AppStrings.libraryEmptyScopeTitle(in: language))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if scope == .unplacedInbox {
                        LibraryTriageBannerView(
                            progress: projection.triageProgress,
                            inspectedItem: projection.inspectedItem,
                            language: language,
                            onIntent: onIntent
                        )
                    } else if scope == .tensions && !projection.tensions.isEmpty {
                        LibraryTensionsBannerView(
                            tensions: projection.tensions,
                            focusedID: focusedID,
                            language: language,
                            onIntent: onIntent
                        )
                    }
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(projection.visibleItems) { item in
                            LibraryBentoCardView(
                                item: item,
                                isInbox: scope == .unplacedInbox,
                                isChecked: checkedIDs.contains(item.id),
                                isFocused: focusedID == item.id || (focusedID == nil && projection.inspectedItem?.id == item.id),
                                isLocked: lockedIDs.contains(item.id),
                                placeTitle: placeTitle,
                                language: language,
                                onIntent: onIntent
                            )
                        }
                    }
                }
                .padding(16)
            }
        }
    }
}

@MainActor
private struct LibraryTriageBannerView: View {
    let progress: TriageProgressSnapshot
    let inspectedItem: LibraryClipItem?
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        let total = max(progress.remainingUnplacedCount + progress.triagedInSessionCount, 1)
        let ratio = min(max(Double(progress.triagedInSessionCount) / Double(total), 0), 1)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(AppStrings.libraryTriageHeadline(remaining: progress.remainingUnplacedCount, triaged: progress.triagedInSessionCount, in: language))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 8)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10)).frame(width: 110, height: 6)
                    Capsule().fill(Color.accentColor).frame(width: max(6, 110 * ratio), height: 6)
                }
            }
            if let item = inspectedItem {
                HStack(spacing: 6) {
                    ForEach(Array(item.suggestedPlaces.prefix(3).enumerated()), id: \.element) { index, candidate in
                        Button {
                            onIntent(.acceptSuggestedPlaces(clipID: item.id, refs: [candidate.place.ref], advanceFocus: false))
                        } label: {
                            Text("[\(index + 1)] \(candidate.place.title) · \(AppStrings.librarySuggestionReason(candidate.reason, in: language))")
                                .font(.system(size: 11, weight: .medium)).lineLimit(1)
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Library.triageSuggest(index))
                    }
                    Spacer(minLength: 4)
                    if let first = item.suggestedPlaces.first {
                        Button(AppStrings.libraryAcceptAndNextButton(in: language)) {
                            onIntent(.acceptSuggestedPlaces(clipID: item.id, refs: [first.place.ref], advanceFocus: true))
                        }
                        .rewindButtonRole(.primary).controlSize(.small)
                        .accessibilityIdentifier(AXID.Library.triageAcceptNext)
                    }
                    Button(AppStrings.libraryChoosePlaceButton(in: language)) {
                        onIntent(.openPlacePicker(clipIDs: [item.id]))
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Library.triageOpenPicker)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08)))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.triageBanner)
    }
}

@MainActor
private struct LibraryTensionsBannerView: View {
    let tensions: [KnowledgeTension]
    let focusedID: String?
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x06 / 255.0))
                Text(AppStrings.libraryTensionsBannerHeadline(tensions.count, in: language))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 4)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(tensions.prefix(8)) { tension in
                    let isSelected = focusedID == tension.primaryClipID
                    HStack(alignment: .center, spacing: 8) {
                        Button {
                            onIntent(.focusClip(tension.primaryClipID))
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: tension.kind.symbolName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(tension.kind.displayColor)
                                Text(AppStrings.libraryTensionKindTitle(tension.kind, in: language))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(tension.kind.displayColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(tension.kind.displayColor.opacity(0.14)))
                                Text(tensionTitle(tension))
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .rewindButtonRole(.toolbar)
                        .focusEffectDisabled()
                        .accessibilityIdentifier(AXID.Library.tensionFocus(tension.id))

                        if tension.involvedClipIDs.count >= 2 {
                            Button(AppStrings.libraryCompareButton(in: language)) {
                                onIntent(.openCompareBench(tension.involvedClipIDs))
                            }
                            .rewindButtonRole(.secondary)
                            .controlSize(.mini)
                            .accessibilityIdentifier(AXID.Library.tensionCompare(tension.id))
                        }
                        if tension.kind == .supersededActive || tension.kind == .answeredOpenQuestion {
                            Button(AppStrings.libraryArchiveButton(in: language)) {
                                onIntent(.archiveClips([tension.primaryClipID]))
                            }
                            .rewindButtonRole(.secondary)
                            .controlSize(.mini)
                            .accessibilityIdentifier(AXID.Library.tensionArchive(tension.id))
                        }
                        Button(AppStrings.libraryTensionSendToChatButton(in: language)) {
                            onIntent(.stageAndOpenHandoff(clipIDs: tension.involvedClipIDs))
                        }
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .accessibilityIdentifier(AXID.Library.tensionChat(tension.id))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .textBackgroundColor).opacity(0.75))
                    )
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0).opacity(0.08)))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0).opacity(0.24), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.tensionsBanner)
    }

    private func tensionTitle(_ tension: KnowledgeTension) -> String {
        if let firstRelated = tension.relatedTitles.first, !firstRelated.isEmpty {
            return "\(tension.primaryTitle) ↔ \(firstRelated)"
        }
        return tension.primaryTitle
    }
}

@MainActor
private struct LibraryBentoCardView: View {
    let item: LibraryClipItem
    let isInbox: Bool
    let isChecked: Bool
    let isFocused: Bool
    let isLocked: Bool
    let placeTitle: (PlaceRef) -> String
    let language: AppLanguage
    let onIntent: @MainActor (LibraryUserIntent) -> Void

    var body: some View {
        let previewText = item.codePreviewLines.isEmpty ? item.verbatimMarkdown : item.codePreviewLines
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button { onIntent(.toggleChecked(item.id)) } label: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13)).foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                }
                .rewindButtonRole(.toolbar).focusEffectDisabled().disabled(isLocked)
                .accessibilityIdentifier(AXID.Library.cardCheck(item.id))

                Text(item.title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let eyebrow = item.precedingPromptEyebrow, !eyebrow.isEmpty {
                Label(eyebrow, systemImage: "text.bubble")
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            }
            if item.isCodeDominant {
                Text(previewText).font(.system(size: 12, design: .monospaced)).lineSpacing(2).lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).librarySurface()
            } else {
                Text(previewText).font(.system(size: 12)).lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            HStack(spacing: 6) {
                LibraryClipSourceBadge(source: item.source, platform: item.sourcePlatform, language: language)
                if let role = item.role {
                    HStack(spacing: 3) {
                        Image(systemName: role.symbolName).font(.system(size: 9, weight: .semibold))
                        Text(AppStrings.snippetRoleName(role, in: language)).font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(role.displayColor)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(role.displayColor.opacity(0.13)))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(AXID.Library.cardRole(item.id))
                }
                if !item.resolvedLinks.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "link").font(.system(size: 9, weight: .semibold))
                        Text("\(item.resolvedLinks.count)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                if let slot = item.hitSlot {
                    Text(AppStrings.libraryHitSlotBadge(slot, in: language))
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                }
                if item.isQueuedOffline {
                    Text(AppStrings.pendingSyncBadge(in: language)).font(.system(size: 10, weight: .medium)).foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                if !item.places.isEmpty {
                    Pass1Bridge(HUDPlaceChipStrip()) {
                        $0.update(
                            snippetID: item.id,
                            refs: item.places,
                            namespace: .libraryCard,
                            title: placeTitle,
                            language: language
                        ) { ref in
                            onIntent(.removePlace(clipID: item.id, ref: ref))
                        }
                    }
                } else if isInbox && !item.suggestedPlaces.isEmpty {
                    ForEach(item.suggestedPlaces.prefix(2), id: \.self) { candidate in
                        Button("+ \(candidate.place.title)") {
                            onIntent(.acceptSuggestedPlaces(clipID: item.id, refs: [candidate.place.ref], advanceFocus: false))
                        }
                        .rewindButtonRole(.toolbar).focusEffectDisabled()
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.10)))
                        .accessibilityIdentifier(AXID.Library.cardSuggest(item.id, tag: candidate.place.ref.tag))
                    }
                }
                Spacer(minLength: 4)
                Button(AppStrings.libraryChoosePlaceButton(in: language)) {
                    onIntent(.openPlacePicker(clipIDs: [item.id]))
                }
                .rewindButtonRole(.toolbar).focusEffectDisabled().font(.system(size: 11)).foregroundStyle(.secondary)
                .accessibilityIdentifier(AXID.Library.cardChoosePlace(item.id))

                Button(item.status == .synthesized ? AppStrings.libraryUnarchiveButton(in: language) : AppStrings.libraryArchiveButton(in: language)) {
                    onIntent(item.status == .synthesized ? .unarchiveClips([item.id]) : .archiveClips([item.id]))
                }
                .rewindButtonRole(.toolbar).focusEffectDisabled().font(.system(size: 11)).foregroundStyle(.secondary).disabled(isLocked)
                .accessibilityIdentifier(AXID.Library.cardArchive(item.id))
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11).fill(isChecked ? Color.accentColor.opacity(0.08) : Color(nsColor: .textBackgroundColor)))
        .overlay(alignment: .leading) {
            if let color = item.color {
                Rectangle()
                    .fill(color.displayColor)
                    .frame(width: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(isFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: isFocused ? 1.5 : 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { onIntent(.focusClip(item.id)) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Library.card(item.id))
    }
}
