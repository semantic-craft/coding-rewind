// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class LibrarySidebarView: RewindView {
    private struct Input: Equatable {
        let language: AppLanguage
        let scope: LibraryScope
        let counts: [LibraryScope: Int]
        let warnings: Int
        let places: [PlaceRecord]
    }
    private var previous: Input?
    private let rows = NSStackView.column(spacing: 5)

    func update(_ context: LibraryContext) {
        if subviews.isEmpty {
            install(NSVisualEffectView.backdrop(NSScrollView.scrolling(rows.padded(10)), material: .sidebar))
            identified(AXID.Library.sidebar, role: .group)
        }
        let c = context.coordinator
        let lang = c.language
        let input = Input(language: lang, scope: c.libraryScope, counts: context.projection.scopeCounts,
                          warnings: context.projection.highSeverityTensionCount, places: c.places)
        guard !LibraryRendering.windowed || input != previous else { return }
        previous = input
        rows.clearRows()
        func add(_ scope: LibraryScope, id: String) {
            let title = AppStrings.libraryScopeTitle(scope, placeTitle: c.placeTitle(for:), in: lang)
            let count = context.projection.scopeCounts[scope] ?? 0
            let button = context.button(title, id, .selectScope(scope), symbol: iconName(for: scope))
            button.alignment = .left
            button.font = .systemFont(ofSize: 12, weight: scope == c.libraryScope ? .semibold : .regular)
            button.setAccessibilitySelected(scope == c.libraryScope)
            let row = NSStackView.row([button, NSView.spring()])
            if count > 0 {
                let warning = scope == .tensions && context.projection.highSeverityTensionCount > 0
                let color: NSColor = warning ? .systemOrange : scope == .unplacedInbox ? .controlAccentColor : .secondaryLabelColor
                row.addArrangedSubview(RewindUI.label(String(count), size: 10, weight: .semibold, color: color))
            }
            let selected = scope == c.libraryScope
            let background = row.surface(.controlAccentColor, opacity: selected ? 0.14 : 0, inset: 4)
            if !selected { background.borderColor = .clear }
            rows.appendRow(background)
        }
        rows.appendRow(RewindUI.caption(AppStrings.librarySidebarSectionViews(in: lang)))
        for scope in [LibraryScope.all, .unplacedInbox, .tensions, .hot72Hours, .archived] {
            add(scope, id: AXID.Library.scope(scope))
        }
        rows.appendRow(RewindUI.caption(AppStrings.librarySidebarSectionSources(in: lang)))
        for kind in CaptureSourceKind.allCases { add(.source(kind), id: AXID.Library.scopeSource(kind)) }
        if c.activePlaces.isEmpty {
            rows.appendRow(RewindUI.caption(AppStrings.librarySidebarSectionPlaces(.project, in: lang)))
            rows.appendRow(RewindUI.label(AppStrings.placeMapEmpty(in: lang), color: .secondaryLabelColor, lines: 0))
        }
        for kind in PlaceKind.allCases {
            let places = c.activePlaces.filter { $0.ref.kind == kind }
            if places.isEmpty { continue }
            rows.appendRow(RewindUI.caption(AppStrings.librarySidebarSectionPlaces(kind, in: lang)))
            for place in places { add(.place(place.ref), id: AXID.Library.scopePlace(place.ref.tag)) }
        }
    }

    private func iconName(for scope: LibraryScope) -> String {
        switch scope {
        case .all: return "square.grid.2x2"
        case .unplacedInbox: return "tray"
        case .tensions: return "bolt.circle"
        case .hot72Hours: return "clock"
        case .archived: return "archivebox"
        case .source(let kind): return iconName(for: kind)
        case .place(let ref): return iconName(for: ref.kind)
        }
    }

    private func iconName(for source: CaptureSourceKind) -> String {
        switch source {
        case .geminiWeb: return "sparkles"
        case .antigravity: return "terminal"
        case .chatGPTApp: return "bubble.left.and.text.bubble.right"
        case .x: return "at"
        }
    }

    private func iconName(for kind: PlaceKind) -> String {
        switch kind {
        case .project: return "folder"
        case .topic: return "tag"
        case .person: return "person"
        }
    }
}
