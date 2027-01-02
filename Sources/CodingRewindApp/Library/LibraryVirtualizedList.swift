// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

enum LibraryRendering {
    static var windowed: Bool {
        guard let value = getenv("CODING_REWIND_NO_LIBRARY_VIRTUALIZATION") else { return true }
        return strcmp(value, "1") != 0
    }

    // Swift String equality permits different UTF-8 bytes in labels and captured copy actions.
    static func sameValue(_ lhs: RewindCard, _ rhs: RewindCard) -> Bool {
        lhs == rhs && lhs.verbatimText.utf8.elementsEqual(rhs.verbatimText.utf8)
            && lhs.rawContent.utf8.elementsEqual(rhs.rawContent.utf8)
    }

    static func sameValue(_ lhs: SnippetRecord, _ rhs: SnippetRecord) -> Bool {
        lhs == rhs && lhs.verbatimText.utf8.elementsEqual(rhs.verbatimText.utf8)
    }

    static func sameValue(_ lhs: LibraryClipItem, _ rhs: LibraryClipItem) -> Bool {
        lhs == rhs && lhs.verbatimMarkdown.utf8.elementsEqual(rhs.verbatimMarkdown.utf8)
    }

    static func sameValue(_ lhs: LibrarySessionBundle, _ rhs: LibrarySessionBundle) -> Bool {
        lhs == rhs && lhs.clips.count == rhs.clips.count && zip(lhs.clips, rhs.clips).allSatisfy {
            $0.verbatimMarkdown.utf8.elementsEqual($1.verbatimMarkdown.utf8)
        }
    }

    static func sameItems<Value>(_ previous: [Value]?, _ current: [Value], by sameValue: (Value, Value) -> Bool) -> Bool {
        guard let previous, previous.count == current.count else { return false }
        // Keep the shared-storage shortcut for HUD focus and selection changes.
        return previous.withUnsafeBufferPointer { old in
            current.withUnsafeBufferPointer { new in
                old.baseAddress == new.baseAddress || old.elementsEqual(new, by: sameValue)
            }
        }
    }
}

private final class VirtualizedCanvasView: NSView {
    override var isFlipped: Bool { true }
    var viewportChanged: (() -> Void)?

    @objc func refreshViewport(_ notification: Notification) { viewportChanged?() }
}

/// Only mounted views participate in AppKit layout. Positions and estimated heights
/// belong to the document, never to a chain of constraints between adjacent cards.
final class LibraryVirtualizedScrollView<Key: Hashable, Value: Equatable>: NSScrollView {
    private let canvas = VirtualizedCanvasView()
    private let estimate: CGFloat
    private let spacing: CGFloat
    private let inset: CGFloat
    private let grid: Bool
    private var keys: [Key] = []
    private var indices: [Key: Int] = [:]
    private var values: [Value] = []
    private var mounted: [Key: NSView] = [:]
    private var heights: [Key: CGFloat] = [:]
    private var offsets: [CGFloat] = []
    private var columns = 1
    private var slotWidth: CGFloat = 0
    private var header: NSView?
    private var headerHeight: CGFloat = 0
    private var pendingFocus: Key?
    private var updating = false
    private var makeView: ((Value) -> NSView)?

    init(estimate: CGFloat, spacing: CGFloat = 8, inset: CGFloat = 4, grid: Bool = false) {
        // At the default pane widths a Bento row takes its tallest card
        // (202–219 pt), and a two-line HUD card with chips takes 115 pt.
        self.estimate = grid ? 219 : (Value.self == RewindCard.self ? 115 : estimate)
        self.spacing = spacing
        self.inset = inset
        self.grid = grid
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        canvas.translatesAutoresizingMaskIntoConstraints = true
        documentView = canvas
        contentView.postsBoundsChangedNotifications = true
        contentView.postsFrameChangedNotifications = true
        canvas.viewportChanged = { [weak self] in self?.refresh() }
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(canvas, selector: #selector(VirtualizedCanvasView.refreshViewport),
                                                   name: name, object: contentView)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        refresh()
    }

    func setItems(_ items: [Value], key: (Value) -> Key, reset: Bool = false,
                  sameValue: (Value, Value) -> Bool = (==), make: @escaping (Value) -> NSView) {
        makeView = make
        let newKeys = items.map(key)
        let newIndices = Dictionary(uniqueKeysWithValues: newKeys.enumerated().map { ($1, $0) })
        for id in heights.keys {
            if !reset, let old = indices[id], let new = newIndices[id], sameValue(values[old], items[new]) { continue }
            heights[id] = nil
            mounted.removeValue(forKey: id)?.removeFromSuperview()
        }
        keys = newKeys
        indices = newIndices
        values = items
        offsets.removeAll(keepingCapacity: true)
        refresh()
    }

    func setHeader(_ view: NSView?, refreshImmediately: Bool = true) {
        guard header !== view else { return }
        header?.removeFromSuperview()
        header = view
        headerHeight = 0
        offsets.removeAll(keepingCapacity: true)
        if refreshImmediately { refresh() }
    }

    func reload(where matches: (Key) -> Bool) {
        var first = keys.count
        for id in heights.keys where matches(id) {
            heights[id] = nil
            mounted.removeValue(forKey: id)?.removeFromSuperview()
            first = min(first, indices[id] ?? first)
        }
        if first < keys.count, !offsets.isEmpty {
            reflow(from: first / columns)
            refresh()
        }
    }

    func updateInteractionState(_ update: (NSView, Value) -> Void) {
        for (id, view) in mounted {
            if let i = indices[id] { update(view, values[i]) }
        }
    }

    func scrollToSlot(_ key: Key) {
        guard indices[key] != nil else { return }
        pendingFocus = key
        refresh()
    }

    private func measure(_ view: NSView, width: CGFloat) -> CGFloat {
        if let measure = (view as? ClipSurface)?.measureContent { return measure(width) }
        if let lines = view as? SlotLines { return lines.arrange(width) }
        // Constrain just this detached subtree, then hand its frame back to the canvas.
        view.removeFromSuperview()
        view.frame = NSRect(x: 0, y: 0, width: width, height: estimate)
        view.translatesAutoresizingMaskIntoConstraints = false
        let fixed = view.widthAnchor.constraint(equalToConstant: width)
        fixed.isActive = true
        view.layoutSubtreeIfNeeded()
        let height = max(1, ceil(view.fittingSize.height))
        fixed.isActive = false
        view.translatesAutoresizingMaskIntoConstraints = true
        return height
    }

    private func rowHeight(_ row: Int) -> CGFloat {
        var height: CGFloat = 0
        for i in (row * columns)..<min(keys.count, (row + 1) * columns) {
            height = max(height, heights[keys[i]] ?? estimate)
        }
        return height
    }

    private func reflow(from first: Int) {
        let count = (keys.count + columns - 1) / columns
        if first == 0 {
            offsets = [inset + (header == nil ? 0 : headerHeight + spacing)]
        } else {
            offsets.removeSubrange((first + 1)...)
        }
        for row in first..<count {
            offsets.append(offsets[row] + rowHeight(row) + spacing)
        }
        let height = max(contentView.bounds.height, offsets[count] + inset - spacing)
        canvas.setFrameSize(NSSize(width: contentView.bounds.width, height: height))
        if contentView.bounds.maxY > height {
            contentView.scroll(to: NSPoint(x: 0, y: height - contentView.bounds.height))
        }
    }

    private func refresh() {
        autoreleasepool { settleViewport() }
    }

    private func settleViewport() {
        let size = contentView.bounds.size
        guard !updating, size.width > 2 * inset, size.height > 0 else { return }
        updating = true
        defer { updating = false }
        let count = grid ? max(1, Int((size.width + 8) / 292)) : 1
        let width = floor((size.width - 2 * inset - CGFloat(count - 1) * spacing) / CGFloat(count))
        if width != slotWidth || columns != count || offsets.isEmpty || canvas.frame.width != size.width {
            if width != slotWidth || columns != count {
                slotWidth = width
                columns = count
                heights.removeAll(keepingCapacity: true)
                headerHeight = 0
            }
            if let header, headerHeight == 0 {
                headerHeight = measure(header, width: size.width - 2 * inset)
                canvas.addSubview(header)
            }
            header?.frame = NSRect(x: inset, y: inset, width: size.width - 2 * inset, height: headerHeight)
            reflow(from: 0)
        }
        // Measurements can expose another row. Settle the viewport synchronously,
        // including the destination of an off-screen keyboard jump.
        while true {
            if let pendingFocus, let i = indices[pendingFocus] {
                let row = i / columns
                let rect = NSRect(x: inset, y: offsets[row], width: slotWidth,
                                  height: min(size.height, heights[pendingFocus] ?? estimate))
                if !contentView.bounds.contains(rect) { canvas.scrollToVisible(rect) }
            }
            let overscan = max(220, floor(size.height * 0.35))
            let rect = keys.count <= 24 ? canvas.bounds : contentView.bounds.insetBy(dx: 0, dy: -overscan)
            var low = 0
            var high = offsets.count - 1
            while low < high {
                let mid = (low + high) / 2
                if offsets[mid + 1] <= rect.minY { low = mid + 1 } else { high = mid }
            }
            var end = low
            while end < offsets.count - 1 && offsets[end] < rect.maxY { end += 1 }
            let range = min(keys.count, low * columns)..<min(keys.count, end * columns)
            for id in mounted.keys where !range.contains(indices[id] ?? -1) {
                mounted.removeValue(forKey: id)?.removeFromSuperview()
            }
            var changed: Int?
            var rowMeasuredDifferently = false
            for i in range {
                let id = keys[i]
                guard let view = mounted[id] ?? makeView?(values[i]) else { continue }
                mounted[id] = view
                let needsFrames = view.superview == nil && (view is SlotLines || (view as? ClipSurface)?.measureContent != nil)
                if heights[id] == nil || needsFrames {
                    let previous = heights[id] ?? estimate
                    let measured = measure(view, width: width)
                    heights[id] = measured
                    if abs(measured - previous) > 0.5 { rowMeasuredDifferently = true }
                }
                // A shorter card beside an unchanged taller one cannot shift later rows.
                if rowMeasuredDifferently, changed == nil, (i + 1) % columns == 0 || i + 1 == range.upperBound {
                    let row = i / columns
                    let oldHeight = offsets[row + 1] - offsets[row] - spacing
                    if abs(rowHeight(row) - oldHeight) > 0.5 { changed = row }
                    rowMeasuredDifferently = false
                }
                let frame = NSRect(x: inset + CGFloat(i % columns) * (width + spacing), y: offsets[i / columns],
                                   width: width, height: heights[id] ?? estimate)
                if view.frame != frame { view.frame = frame }
                if view.superview == nil {
                    view.translatesAutoresizingMaskIntoConstraints = true
                    canvas.addSubview(view)
                }
            }
            guard let changed else { break }
            reflow(from: changed)
        }
        pendingFocus = nil
    }
}

/// Static rows use native control sizes at the actual column width. Only complex
/// content (expanded excerpts, horizontal scrollers) needs a constraint solver.
final class SlotLines: RewindView {
    private let gap: CGFloat
    private let horizontal: Bool

    private init(_ views: [NSView], horizontal: Bool, spacing: CGFloat) {
        gap = spacing
        self.horizontal = horizontal
        super.init(frame: .zero)
        views.forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    static func row(_ views: [NSView], spacing: CGFloat = 6, windowed: Bool) -> NSView {
        windowed ? SlotLines(views, horizontal: true, spacing: spacing) : NSStackView.row(views, spacing: spacing)
    }

    static func column(_ views: [NSView], spacing: CGFloat = 8, windowed: Bool) -> NSView {
        windowed ? SlotLines(views, horizontal: false, spacing: spacing) : NSStackView.column(views, spacing: spacing)
    }

    static func chips(_ id: String, refs: [PlaceRef], namespace: AXID.PlaceChipNamespace,
                      title: (PlaceRef) -> String, language: AppLanguage, remove: @escaping (PlaceRef) -> Void) -> NSView {
        let chips = refs.map { ref in
            let name = title(ref)
            let button = RewindUI.icon("xmark", AppStrings.removePlaceLabel(title: name, in: language),
                                       namespace.remove(snippetID: id, tag: ref.tag)) { remove(ref) }
            button.controlSize = .mini
            let box = NSBox()
            box.boxType = .custom
            box.titlePosition = .noTitle
            box.borderWidth = 1
            box.cornerRadius = 10
            box.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.12)
            box.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.1)
            box.contentViewMargins = NSSize(width: 2, height: 1)
            box.contentView = SlotLines([RewindUI.label(name, size: 10.5, weight: .medium), button],
                                        horizontal: true, spacing: 2)
            return box.identified(namespace.chip(snippetID: id, tag: ref.tag), role: .group)
        }
        return SlotLines(chips + [NSView.spring()], horizontal: true, spacing: 4)
    }

    // Keep child measurements only for this pass. Wrapping cells need their
    // final allocated width, so defer their one cellSize call until placement.
    private struct Metrics {
        var size: NSSize
        var children: [Metrics] = []
    }

    private func metrics(_ view: NSView, width: CGFloat) -> Metrics {
        if type(of: view) == NSView.self { return Metrics(size: .zero) }
        if let line = view as? SlotLines ?? (view as? NSBox)?.contentView as? SlotLines {
            let children = line.subviews.map { line.metrics($0, width: width) }
            let gaps = line.gap * CGFloat(max(0, children.count - 1))
            let natural = children.reduce(gaps) { $0 + $1.size.width } + (view is NSBox ? 6 : 0)
            return Metrics(size: NSSize(width: natural, height: 0), children: children)
        }
        if let label = view as? NSTextField, label.maximumNumberOfLines != 1 {
            return Metrics(size: NSSize(width: width, height: 0))
        }
        let size = view.intrinsicContentSize
        if size.height < 0 { return Metrics(size: view.fittingSize) }
        return Metrics(size: NSSize(width: ceil(size.width) + (view is NSTextField ? 5 : 0), height: ceil(size.height)))
    }

    private func height(_ view: NSView, _ metrics: Metrics) -> CGFloat {
        let width = max(1, metrics.size.width)
        if let line = view as? SlotLines { return line.arrangeRow(width, metrics.children) }
        if let chip = (view as? NSBox)?.contentView as? SlotLines {
            return chip.arrangeRow(max(1, width - 6), metrics.children) + 4
        }
        if let label = view as? NSTextField, label.maximumNumberOfLines != 1, let cell = label.cell {
            let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
            return ceil(cell.cellSize(forBounds: bounds).height)
        }
        return metrics.size.height
    }

    func arrange(_ width: CGFloat) -> CGFloat {
        if horizontal { return arrangeRow(width, subviews.map { metrics($0, width: width) }) }
        var y: CGFloat = 0
        for view in subviews {
            let h = (view as? SlotLines)?.arrange(width) ?? height(view, metrics(view, width: width))
            view.frame = NSRect(x: 0, y: y, width: width, height: h)
            y += h + gap
        }
        return max(0, y - gap)
    }

    private func arrangeRow(_ width: CGFloat, _ measured: [Metrics]) -> CGFloat {
        let views = subviews
        let spring = views.firstIndex { type(of: $0) == NSView.self }
        var sizes = measured.map(\.size)
        var extra = width - gap * CGFloat(max(0, views.count - 1)) - sizes.reduce(0) { $0 + $1.width }
        if extra < 0 {
            for i in views.indices.sorted(by: { sizes[$0].width > sizes[$1].width }) where extra < 0 {
                let shrink = min(-extra, max(0, sizes[i].width - 18))
                sizes[i].width -= shrink
                extra += shrink
            }
        }
        if let spring { sizes[spring].width = max(0, extra) }
        var rowHeight: CGFloat = 20
        for i in views.indices {
            sizes[i].height = height(views[i], Metrics(size: sizes[i], children: measured[i].children))
            rowHeight = max(rowHeight, sizes[i].height)
        }
        var x: CGFloat = 0
        for (view, size) in zip(views, sizes) {
            view.frame = NSRect(x: x, y: floor((rowHeight - size.height) / 2), width: size.width, height: size.height)
            x += size.width + gap
        }
        return rowHeight
    }
}

extension ClipSurface {
    func installCard(_ content: NSView, inset: CGFloat = 8, radius: CGFloat = 8) -> NSBox {
        guard let lines = content as? SlotLines else {
            let box = content.surface(radius: radius, inset: inset)
            install(box)
            return box
        }
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = radius
        box.borderWidth = 1
        addSubview(box)
        addSubview(lines)
        measureContent = { width in
            let inner = max(1, width - inset * 2)
            let height = lines.arrange(inner)
            lines.frame = NSRect(x: inset, y: inset, width: inner, height: height)
            box.frame = NSRect(x: 0, y: 0, width: width, height: height + 2 * inset)
            return box.frame.height
        }
        return box
    }
}
