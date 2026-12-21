// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

extension CardDetailLoadState {
    var resolvedDetail: CardDetail? {
        switch self {
        case .idle: return nil
        case .loading(let partial): return partial
        case .loaded(let detail): return detail
        case .failed(let partial, _): return partial
        }
    }
}

package enum ClipProvenance {
    package static func shouldSuppressSessionOpening(_ opening: String, context: CaptureContext?) -> Bool {
        let prompt = context?.prompt ?? ""
        guard !prompt.isEmpty else { return false }
        if opening == prompt { return true }
        let userTurnCount = context?.recentTurns.filter { $0.role.lowercased() == "user" }.count ?? 0
        guard userTurnCount <= 1 else { return false }
        if opening.hasSuffix("…") {
            let stem = opening.dropLast()
            return !stem.isEmpty && prompt.hasPrefix(stem)
        }
        if let newlineIndex = opening.lastIndex(of: "\n") {
            let beforeFence = opening[..<newlineIndex]
            let trailingLine = opening[opening.index(after: newlineIndex)...]
            let isAutoClosedFence = trailingLine.count >= 3
                && (trailingLine.allSatisfy({ $0 == "`" }) || trailingLine.allSatisfy({ $0 == "~" }))
            if isAutoClosedFence, beforeFence.hasSuffix("…") {
                let stem = beforeFence.dropLast()
                return !stem.isEmpty && prompt.hasPrefix(stem)
            }
        }
        return false
    }
}

@MainActor
struct ClipHostActions {
    let copySessionID: @MainActor (String) -> Void
    let wakeAntigravity: @MainActor () -> Void
    let wakeDSH: @MainActor () -> Void

    static func live(coordinator: AppCoordinator) -> ClipHostActions {
        ClipHostActions(
            copySessionID: { coordinator.copySessionID($0) },
            wakeAntigravity: { coordinator.wakeAntigravity() },
            wakeDSH: { coordinator.wakeDSH() }
        )
    }
}

@MainActor
struct ClipProvenanceSectionView: View {
    enum PresentationStyle {
        case hudCompact
        case libraryBoxed
    }

    let detailState: CardDetailLoadState
    let sessionID: String?
    let fallbackPrompt: String?
    let fullExcerptText: String?
    @Binding var isTurnsExpanded: Bool
    let language: AppLanguage
    let namespace: AXID.ProvenanceNamespace
    let style: PresentationStyle
    let onCopySessionID: @MainActor (String) -> Void
    let onRetry: @MainActor () -> Void

    private var isCompact: Bool { style == .hudCompact }

    var body: some View {
        let context = detailState.resolvedDetail?.context
        let prompt = (context?.prompt.isEmpty == false ? context?.prompt : nil)
            ?? (fallbackPrompt?.isEmpty == false ? fallbackPrompt : nil)
        let statusFontSize: CGFloat = isCompact ? 10.5 : 11

        VStack(alignment: .leading, spacing: 8) {
            if case .loading = detailState {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(AppStrings.inspectorLoadingText(in: language))
                        .font(.system(size: statusFontSize))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(namespace.loading)
            } else if case .failed(_, let message) = detailState {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: statusFontSize))
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.system(size: statusFontSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(AppStrings.inspectorRetryButton(in: language), action: onRetry)
                        .rewindButtonRole(.secondary)
                        .controlSize(.mini)
                        .focusEffectDisabled()
                        .accessibilityIdentifier(namespace.retry)
                }
            }

            if let sessionID, !sessionID.isEmpty {
                HStack(spacing: 6) {
                    Text(AppStrings.inspectorSessionIDLabel(in: language))
                        .font(.system(size: isCompact ? 10 : 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(sessionID)
                        .font(.system(size: isCompact ? 10.5 : 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button(AppStrings.inspectorCopySessionIDButton(in: language)) {
                        onCopySessionID(sessionID)
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .font(.system(size: isCompact ? 10 : 10.5))
                    .accessibilityIdentifier(namespace.copySessionID)
                    .help(AppStrings.inspectorCopySessionIDHelp(in: language))
                }
            }

            if let lead = context?.lead {
                switch lead {
                case .sessionOpening(let opening) where !ClipProvenance.shouldSuppressSessionOpening(opening, context: context):
                    provenanceBlock(
                        heading: isCompact
                            ? AppStrings.inspectorSessionOpeningHeading(in: language)
                            : AppStrings.librarySessionOpeningLabel(in: language),
                        text: opening
                    )
                case .pageLead(let pageLead):
                    provenanceBlock(
                        heading: AppStrings.inspectorPageLeadHeading(in: language),
                        text: pageLead
                    )
                default:
                    EmptyView()
                }
            }

            if let prompt {
                provenanceBlock(
                    heading: isCompact
                        ? AppStrings.inspectorPrecedingPromptHeading(in: language)
                        : AppStrings.libraryPrecedingPromptLabel(in: language),
                    text: prompt
                )
            }

            if let fullExcerptText {
                provenanceBlock(
                    heading: AppStrings.inspectorFullExcerptHeading(in: language),
                    text: fullExcerptText
                )
            }

            if let turns = context?.recentTurns, !turns.isEmpty {
                VStack(alignment: .leading, spacing: isCompact ? 4 : 8) {
                    Button { isTurnsExpanded.toggle() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isTurnsExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: isCompact ? 9 : 9.5, weight: .semibold))
                            Text(
                                isCompact
                                    ? AppStrings.inspectorRecentTurnsHeading(count: turns.count, in: language)
                                    : AppStrings.libraryRecentTurnsLabel(turns.count, in: language)
                            )
                            .font(.system(size: isCompact ? 10 : 11, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .rewindButtonRole(.toolbar)
                    .focusEffectDisabled()
                    .accessibilityIdentifier(namespace.toggleTurns)

                    if isTurnsExpanded {
                        ForEach(Array(turns.enumerated()), id: \.offset) { _, turn in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(turn.role)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(turn.text)
                                    .font(.system(size: isCompact ? 11 : 11.5))
                                    .textSelection(.enabled)
                            }
                            .padding(isCompact ? 5 : 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .librarySurface(cornerRadius: isCompact ? 5 : 6, fillOpacity: 0.04)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func provenanceBlock(heading: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: isCompact ? 2 : 3) {
            Text(heading)
                .font(.system(size: isCompact ? 10 : 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            if isCompact {
                Text(text)
                    .font(.system(size: 11))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(text)
                    .font(.system(size: 11.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .librarySurface(cornerRadius: 7, fillOpacity: 0.04)
            }
        }
    }
}
