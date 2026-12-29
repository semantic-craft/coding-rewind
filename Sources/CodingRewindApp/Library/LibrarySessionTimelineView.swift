// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibrarySessionTimelineView: RewindView {
    private typealias ID = AXID.Library
    private let sessions = NSStackView.column()
    private let rail = NSStackView.column(spacing: 12)
    private lazy var detailScroll = NSScrollView.scrolling(rail.padded(6))
    private var active: String?

    func update(_ context: LibraryContext) {
        if subviews.isEmpty {
            let sidebar = NSScrollView.scrolling(sessions.padded(4))
            install(NSStackView.panes([sidebar, detailScroll]))
            sidebar.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.33).isActive = true
            identified(ID.sessionTimeline, role: .group)
        }
        let bundles = context.projection.sessionBundles
        let lang = context.lang
        let format = Date.FormatStyle.dateTime.month().day().hour().minute().locale(lang.locale)
        let current = bundles.first { $0.clips.contains { $0.id == context.focused } } ?? bundles.first
        sessions.clearRows()
        rail.clearRows()
        guard let current else { rail.appendRow(context.emptyState()); return }
        for bundle in bundles {
            let selected = current.key == bundle.key
            let button = context.button(bundle.sessionTitle, ID.sessionRow(bundle.key.rawValue), .focusClip(bundle.clips.first?.id))
            button.alignment = .left
            button.select(selected)
            let row = NSStackView.column([button, context.source(bundle.source, bundle.sourcePlatform),
                RewindUI.caption(AppStrings.librarySessionClipsBadge(bundle.clips.count, in: lang)),
                RewindUI.caption(bundle.latestClipAt.formatted(format))], spacing: 3)
            let surface = ClipSurface()
            surface.install(row.surface(selected ? .controlAccentColor : .labelColor, opacity: selected ? 0.12 : 0.04))
            surface.clicked = button.invoke
            sessions.appendRow(surface)
        }
        if active != current.key.rawValue {
            active = current.key.rawValue
            detailScroll.contentView.scroll(to: .zero)
        }
        rail.appendRow(NSStackView.row([context.source(current.source, current.sourcePlatform), NSView.spring(),
                                        RewindUI.caption(current.latestClipAt.formatted(format))]))
        rail.appendRow(RewindUI.label(current.sessionTitle, size: 14, weight: .semibold, lines: 2))
        if !current.places.isEmpty {
            rail.appendRow(RewindUI.caption(current.places.map(context.coordinator.placeTitle(for:)).joined(separator: " · ")))
        }
        if let opening = current.sessionOpening, !opening.isEmpty {
            rail.appendRow(RewindUI.caption(AppStrings.librarySessionOpeningLabel(in: lang)))
            rail.appendRow(RewindUI.label(opening, size: 12, lines: 4))
        }
        for clip in current.clips {
            let body = NSStackView.column()
            if let prompt = clip.precedingPromptEyebrow, !prompt.isEmpty {
                body.appendRow(RewindUI.label(prompt, color: .secondaryLabelColor, lines: 2))
            }
            body.appendRow(NSStackView.row([context.check(clip, ID.sessionCheck(clip.id)),
                RewindUI.label(clip.title, size: 13, weight: .semibold), NSView.spring(), RewindUI.caption(clip.createdAt.formatted(format))]))
            if !clip.places.isEmpty { body.appendRow(context.chips(clip)) }
            body.appendRow(context.excerpt(clip, lines: clip.isCodeDominant ? 6 : 4))
            rail.appendRow(context.card(clip, id: ID.sessionCard(clip.id), content: body))
        }
    }
}
