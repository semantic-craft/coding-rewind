// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibrarySessionTimelineView: RewindView {
    private typealias ID = AXID.Library
    private let sidebar = LibraryVirtualizedScrollView<SessionGroupKey, LibrarySessionBundle>(estimate: 92)
    private let detail = LibraryVirtualizedScrollView<String, LibraryClipItem>(estimate: 138, spacing: 12, inset: 6)
    private var input: LibraryListInput?
    private var context: LibraryContext?
    private var focus: String?
    private var sessionsByKey: [SessionGroupKey: LibrarySessionBundle] = [:]
    private let sessions = NSStackView.column()
    private let rail = NSStackView.column(spacing: 12)
    private lazy var detailScroll = NSScrollView.scrolling(rail.padded(6))
    private var active: String?

    func update(_ context: LibraryContext) {
        let windowed = LibraryRendering.windowed
        let next = LibraryListInput(context)
        let changed = next != input
        let reset = next.needsReset(from: input)
        self.context = context
        if subviews.isEmpty || (input != nil) != windowed {
            let left = windowed ? sidebar : NSScrollView.scrolling(sessions.padded(4))
            install(NSStackView.panes([left, windowed ? detail : detailScroll]))
            left.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.33).isActive = true
            identified(ID.sessionTimeline, role: .group)
        }
        let bundles = context.projection.sessionBundles
        if changed {
            sessionsByKey = Dictionary(uniqueKeysWithValues: bundles.map { ($0.key, $0) })
            sessions.clearRows()
            rail.clearRows()
        }
        input = windowed ? next : nil
        let current = context.projection.inspectedItem.flatMap { sessionsByKey[$0.sessionKey] } ?? bundles.first
        let switched = active != current?.key.rawValue
        active = current?.key.rawValue
        guard windowed else {
            for bundle in bundles { sessions.appendRow(sessionRow(bundle, context)) }
            guard let current else { rail.appendRow(context.emptyState()); return }
            if switched { detailScroll.contentView.scroll(to: .zero) }
            rail.appendRow(heading(current, context))
            for clip in current.clips { rail.appendRow(card(clip, context)) }
            return
        }
        if changed {
            sidebar.setItems(bundles, key: \.key, reset: reset, sameValue: LibraryRendering.sameValue) { [weak self] bundle in
                guard let self, let context = self.context else { return NSView() }
                return self.sessionRow(bundle, context)
            }
        }
        if changed || switched {
            sidebar.updateInteractionState { view, _ in (view as? ClipSurface)?.updateInteractionState?(active) }
            if let current { sidebar.scrollToSlot(current.key) }
            detail.setHeader(current.map { heading($0, context) } ?? context.emptyState(), refreshImmediately: false)
            detail.setItems(current?.clips ?? [], key: \.id, reset: reset, sameValue: LibraryRendering.sameValue) { [weak self] clip in
                guard let self, let context = self.context else { return NSView() }
                return self.card(clip, context)
            }
        }
        detail.updateInteractionState { view, _ in (view as? ClipSurface)?.updateInteractionState?(context.focused) }
        if let id = context.focused, changed || switched || focus != id { detail.scrollToSlot(id) }
        focus = context.focused
    }

    private func sessionRow(_ bundle: LibrarySessionBundle, _ context: LibraryContext) -> NSView {
        let lang = context.lang
        let button = context.button(bundle.sessionTitle, ID.sessionRow(bundle.key.rawValue), .focusClip(bundle.clips.first?.id))
        button.alignment = .left
        let row = SlotLines.column([button, context.source(bundle.source, bundle.sourcePlatform, windowed: LibraryRendering.windowed),
            RewindUI.caption(AppStrings.librarySessionClipsBadge(bundle.clips.count, in: lang)),
            RewindUI.caption(bundle.latestClipAt.formatted(LibraryDates.timestamp(lang)))], spacing: 3, windowed: LibraryRendering.windowed)
        let surface = ClipSurface(onPress: button.invoke)
        let box = surface.installCard(row)
        var selected: Bool?
        let key = bundle.key.rawValue
        surface.updateInteractionState = { active in
            let next = key == active
            guard selected != next else { return }
            selected = next
            button.select(next)
            let tint: NSColor = next ? .controlAccentColor : .labelColor
            box.fillColor = tint.withAlphaComponent(next ? 0.12 : 0.04)
            box.borderColor = tint.withAlphaComponent(0.1)
        }
        surface.updateInteractionState?(active)
        return surface
    }

    private func heading(_ current: LibrarySessionBundle, _ context: LibraryContext) -> NSView {
        let windowed = LibraryRendering.windowed
        let lang = context.lang
        let source = context.source(current.source, current.sourcePlatform, windowed: windowed)
        let date = RewindUI.caption(current.latestClipAt.formatted(LibraryDates.timestamp(lang)))
        var lines = [SlotLines.row([source, NSView.spring(), date], windowed: windowed),
                     RewindUI.label(current.sessionTitle, size: 14, weight: .semibold, lines: 2)]
        if !current.places.isEmpty {
            lines.append(RewindUI.caption(current.places.map(context.coordinator.placeTitle(for:)).joined(separator: " · ")))
        }
        if let opening = current.sessionOpening, !opening.isEmpty {
            lines.append(RewindUI.caption(AppStrings.librarySessionOpeningLabel(in: lang)))
            lines.append(RewindUI.label(opening, size: 12, lines: 4))
        }
        return SlotLines.column(lines, spacing: 12, windowed: windowed)
    }

    private func card(_ clip: LibraryClipItem, _ context: LibraryContext) -> NSView {
        let check = context.check(clip, ID.sessionCheck(clip.id))
        let windowed = LibraryRendering.windowed
        var body: [NSView] = []
        if let prompt = clip.precedingPromptEyebrow, !prompt.isEmpty {
            body.append(RewindUI.label(prompt, color: .secondaryLabelColor, lines: 2))
        }
        body.append(SlotLines.row([check, RewindUI.label(clip.title, size: 13, weight: .semibold), NSView.spring(),
                                        RewindUI.caption(clip.createdAt.formatted(LibraryDates.timestamp(context.lang)))], windowed: windowed))
        if !clip.places.isEmpty { body.append(context.chips(clip, windowed: windowed)) }
        body.append(context.excerpt(clip, lines: clip.isCodeDominant ? 6 : 4))
        return context.interactiveCard(clip, id: ID.sessionCard(clip.id), content: SlotLines.column(body, windowed: windowed), check: check)
    }
}
