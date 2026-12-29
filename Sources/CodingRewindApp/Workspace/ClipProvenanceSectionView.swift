// SPDX-License-Identifier: MIT

import CodingRewindCore
import AppKit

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
final class ClipProvenanceSectionView: RewindView {
    enum PresentationStyle { case hudCompact, libraryBoxed }

    func update(detailState: CardDetailLoadState, sessionID: String?, fallbackPrompt: String?,
                fullExcerptText: String?, isTurnsExpanded: Bool, onExpansionChange: @escaping (Bool) -> Void,
                language: AppLanguage, namespace: AXID.ProvenanceNamespace, style: PresentationStyle,
                onCopySessionID: @escaping (String) -> Void, onRetry: @escaping () -> Void) {
        let compact = style == .hudCompact
        let context = detailState.resolvedDetail?.context
        let content = NSStackView.column()
        if case .loading = detailState {
            let progress = NSProgressIndicator()
            progress.style = .spinning
            progress.controlSize = .small
            progress.startAnimation(nil)
            let status = RewindUI.caption(AppStrings.inspectorLoadingText(in: language))
            content.appendRow(NSStackView.row([progress, status, NSView.spring()]).identified(namespace.loading, role: .group))
        } else if case .failed(_, let message) = detailState {
            let retry = RewindButton(AppStrings.inspectorRetryButton(in: language), id: namespace.retry, role: .secondary, action: onRetry)
            content.appendRow(NSStackView.row([
                RewindUI.symbol("exclamationmark.triangle.fill", color: .systemOrange),
                RewindUI.label(message, size: 11, color: .secondaryLabelColor, lines: 2), retry
            ]))
        }

        if let sessionID, !sessionID.isEmpty {
            let value = RewindUI.label(sessionID, selectable: true)
            value.lineBreakMode = .byTruncatingMiddle
            value.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            let copy = RewindButton(AppStrings.inspectorCopySessionIDButton(in: language), id: namespace.copySessionID,
                                    help: AppStrings.inspectorCopySessionIDHelp(in: language)) { onCopySessionID(sessionID) }
            content.appendRow(NSStackView.row([RewindUI.caption(AppStrings.inspectorSessionIDLabel(in: language)), value, copy]))
        }

        func block(_ title: String, _ text: String) {
            let body = RewindUI.label(text, size: compact ? 11 : 11.5, lines: 0, selectable: true)
            content.appendRow(NSStackView.column([RewindUI.caption(title), compact ? body : body.surface()], spacing: 3))
        }
        switch context?.lead {
        case .sessionOpening(let opening) where !ClipProvenance.shouldSuppressSessionOpening(opening, context: context):
            block(compact ? AppStrings.inspectorSessionOpeningHeading(in: language)
                          : AppStrings.librarySessionOpeningLabel(in: language), opening)
        case .pageLead(let lead):
            block(AppStrings.inspectorPageLeadHeading(in: language), lead)
        default: break
        }
        if let prompt = [context?.prompt, fallbackPrompt].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            block(compact ? AppStrings.inspectorPrecedingPromptHeading(in: language)
                          : AppStrings.libraryPrecedingPromptLabel(in: language), prompt)
        }
        if let fullExcerptText {
            block(AppStrings.inspectorFullExcerptHeading(in: language), fullExcerptText)
        }
        if let turns = context?.recentTurns, !turns.isEmpty {
            let title = compact ? AppStrings.inspectorRecentTurnsHeading(count: turns.count, in: language)
                                : AppStrings.libraryRecentTurnsLabel(turns.count, in: language)
            content.appendRow(RewindUI.disclosure(title, id: namespace.toggleTurns, expanded: isTurnsExpanded,
                                                  changed: onExpansionChange) {
                turns.map { RewindUI.message($0.role, text: $0.text) }
            })
        }
        install(content)
    }
}
