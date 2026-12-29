// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

extension SnippetColor {
    var tint: NSColor {
        switch self {
        case .amber:
            return NSColor(srgbRed: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255, alpha: 1)
        case .blue:
            return NSColor(srgbRed: 0x3B / 255, green: 0x82 / 255, blue: 0xF6 / 255, alpha: 1)
        case .green:
            return NSColor(srgbRed: 0x10 / 255, green: 0xB9 / 255, blue: 0x81 / 255, alpha: 1)
        case .purple:
            return NSColor(srgbRed: 0x8B / 255, green: 0x5C / 255, blue: 0xF6 / 255, alpha: 1)
        case .rose:
            return NSColor(srgbRed: 0xF4 / 255, green: 0x3F / 255, blue: 0x5E / 255, alpha: 1)
        }
    }
}

extension SnippetRole {
    var tint: NSColor {
        switch self {
        case .question:
            return NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x06 / 255, alpha: 1)
        case .claim:
            return NSColor(srgbRed: 0x25 / 255, green: 0x63 / 255, blue: 0xEB / 255, alpha: 1)
        case .evidence:
            return NSColor(srgbRed: 0x05 / 255, green: 0x96 / 255, blue: 0x69 / 255, alpha: 1)
        case .decision:
            return NSColor(srgbRed: 0x7C / 255, green: 0x3A / 255, blue: 0xED / 255, alpha: 1)
        }
    }

    var symbolName: String {
        switch self {
        case .question: return "questionmark.circle"
        case .claim: return "text.quote"
        case .evidence: return "checkmark.seal"
        case .decision: return "flag.checkered"
        }
    }
}

extension SnippetLinkKind {
    var tint: NSColor {
        switch self {
        case .supports:
            return NSColor(srgbRed: 0x05 / 255, green: 0x96 / 255, blue: 0x69 / 255, alpha: 1)
        case .contradicts:
            return NSColor(srgbRed: 0xDC / 255, green: 0x26 / 255, blue: 0x26 / 255, alpha: 1)
        case .answers:
            return NSColor(srgbRed: 0x25 / 255, green: 0x63 / 255, blue: 0xEB / 255, alpha: 1)
        case .supersedes:
            return NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x06 / 255, alpha: 1)
        case .derivesFrom:
            return NSColor(srgbRed: 0x7C / 255, green: 0x3A / 255, blue: 0xED / 255, alpha: 1)
        }
    }

    var symbolName: String {
        switch self {
        case .supports: return "hand.thumbsup"
        case .contradicts: return "bolt.fill"
        case .answers: return "checkmark.bubble"
        case .supersedes: return "arrow.triangle.2.circlepath"
        case .derivesFrom: return "arrow.turn.down.right"
        }
    }
}

extension KnowledgeTensionKind {
    var tint: NSColor {
        switch self {
        case .contradiction:
            return NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x06 / 255, alpha: 1)
        case .answeredOpenQuestion:
            return NSColor(srgbRed: 0x05 / 255, green: 0x96 / 255, blue: 0x69 / 255, alpha: 1)
        case .openQuestion:
            return NSColor(srgbRed: 0x25 / 255, green: 0x63 / 255, blue: 0xEB / 255, alpha: 1)
        case .unsupportedClaim:
            return NSColor(srgbRed: 0x7C / 255, green: 0x3A / 255, blue: 0xED / 255, alpha: 1)
        case .supersededActive, .expiringHot:
            return NSColor.secondaryLabelColor
        }
    }

    var symbolName: String {
        switch self {
        case .contradiction: return "bolt.circle.fill"
        case .answeredOpenQuestion: return "checkmark.circle"
        case .openQuestion: return "questionmark.circle"
        case .unsupportedClaim: return "exclamationmark.magnifyingglass"
        case .supersededActive: return "arrow.triangle.2.circlepath"
        case .expiringHot: return "clock.badge.exclamationmark"
        }
    }
}

enum RewindButtonRole {
    case primary
    case secondary
    case toolbar
    case chip
}

extension NSView {
    func pin(_ child: NSView, inset: CGFloat = 0) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            child.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset)
        ])
    }

    @discardableResult
    func identified(_ id: String, label: String? = nil, role: NSAccessibility.Role? = nil) -> Self {
        setAccessibilityIdentifier(id)
        // The native field must receive AX focus through the field editor. Expose a
        // single element for our controls and keep system controls cell-backed.
        let cell = (self as? NSControl)?.cell
        if !(self is RewindField || self is RewindButton) { cell?.setAccessibilityIdentifier(id) }
        if let label {
            setAccessibilityLabel(label)
            cell?.setAccessibilityLabel(label)
        }
        if let role {
            setAccessibilityElement(true)
            setAccessibilityRole(role)
        }
        return self
    }

    func surface(_ color: NSColor = .labelColor, opacity: CGFloat = 0.045,
                 radius: CGFloat = 8, inset: CGFloat = 8) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.borderWidth = 1
        box.cornerRadius = radius
        box.borderColor = color.withAlphaComponent(0.1)
        box.fillColor = color.withAlphaComponent(opacity)
        box.contentViewMargins = .init(width: inset, height: inset)
        box.contentView?.pin(self)
        return box
    }

    static func spring() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentHuggingPriority(.init(1), for: .vertical)
        return view
    }
}

class RewindView: NSView {
    override var isFlipped: Bool { true }

    func install(_ content: NSView, inset: CGFloat = 0) {
        subviews.forEach { $0.removeFromSuperview() }
        pin(content, inset: inset)
        invalidateIntrinsicContentSize()
    }
}

extension NSStackView {
    static func row(_ views: [NSView] = [], spacing: CGFloat = 6) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        return stack
    }

    static func column(_ views: [NSView] = [], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        views.forEach { stack.appendRow($0) }
        return stack
    }

    func appendRow(_ view: NSView) {
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    func clearRows() {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
    }
}

extension NSVisualEffectView {
    static func backdrop(_ content: NSView, material: Material = .hudWindow) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.material = material
        effect.blendingMode = .behindWindow
        effect.pin(content)
        return effect
    }
}

extension NSScrollView {
    static func scrolling(_ document: NSView, horizontal: Bool = false) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = !horizontal
        scroll.autohidesScrollers = true
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            horizontal ? document.heightAnchor.constraint(equalTo: clip.heightAnchor)
                : document.widthAnchor.constraint(equalTo: clip.widthAnchor)
        ])
        if horizontal {
            scroll.heightAnchor.constraint(equalToConstant: 28).isActive = true
        }
        return scroll
    }
}

extension NSCollectionView {
    func register<Item: NSCollectionViewItem>(_ item: Item.Type) {
        register(item, forItemWithIdentifier: .init(String(describing: item)))
    }

    func dequeue<Item: NSCollectionViewItem>(_ item: Item.Type, at index: IndexPath) -> Item {
        let id = NSUserInterfaceItemIdentifier(String(describing: item))
        guard let view = makeItem(withIdentifier: id, for: index) as? Item else {
            preconditionFailure("Unexpected collection item for \(id)")
        }
        return view
    }
}

extension NSTableView {
    func dequeue<Cell: NSTableCellView>(_ type: Cell.Type, make: () -> Cell) -> Cell {
        let id = NSUserInterfaceItemIdentifier(String(describing: type))
        if let cell = makeView(withIdentifier: id, owner: nil) as? Cell { return cell }
        let cell = make()
        cell.identifier = id
        return cell
    }
}

@MainActor enum RewindUI {
    static func label(_ text: String, size: CGFloat = 11.5, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor, lines: Int = 1, selectable: Bool = false) -> NSTextField {
        let label = lines == 1 ? NSTextField(labelWithString: text) : NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.maximumNumberOfLines = lines
        if lines == 1 { label.lineBreakMode = .byTruncatingTail }
        label.isSelectable = selectable
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }

    static func caption(_ title: String) -> NSTextField {
        label(title, size: 10.5, weight: .semibold, color: .secondaryLabelColor)
    }

    static func symbol(_ name: String, size: CGFloat = 12, color: NSColor = .controlAccentColor) -> NSImageView {
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image.symbolConfiguration = .init(pointSize: size, weight: .medium)
        image.contentTintColor = color
        image.setAccessibilityElement(false)
        return image
    }

    static func divider() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }
}

final class RewindField: NSTextField, NSTextFieldDelegate {
    var change: ((String) -> Void)?
    var submit: (() -> Void)?

    convenience init(_ placeholder: String, id: String, label: String? = nil) {
        self.init(frame: .zero)
        configure(placeholder, id: id, label: label)
    }

    func configure(_ placeholder: String, id: String, label: String? = nil) {
        placeholderString = placeholder
        bezelStyle = .roundedBezel
        controlSize = .small
        font = .systemFont(ofSize: 11.5)
        focusRingType = .exterior
        delegate = self
        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
        cell?.setAccessibilityElement(false)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.init(200), for: .horizontal)
        identified(id, label: label ?? placeholder)
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard isEnabled, isEditable, let text = value as? String else { return }
        if let editor = currentEditor() as? NSTextView {
            guard !editor.hasMarkedText() else { return }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.textStorage?.length ?? 0))
        } else {
            stringValue = text
            change?(text)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        change?(stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(insertNewline(_:)), !textView.hasMarkedText(), let submit else { return false }
        submit()
        return true
    }
}

class RewindButton: NSButton {
    var invoke: () -> Void = {}
    var accent: NSColor = .controlAccentColor
    private var role: RewindButtonRole = .secondary

    convenience init(_ title: String, id: String? = nil, role: RewindButtonRole = .toolbar,
                     symbol: String? = nil, help: String? = nil, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        cell?.setAccessibilityElement(false)
        self.role = role
        invoke = action
        target = self
        self.action = #selector(performAction)
        controlSize = .small
        bezelStyle = .rounded
        isBordered = role == .secondary
        font = .systemFont(ofSize: role == .primary ? 12 : 11, weight: role == .primary ? .semibold : .regular)
        focusRingType = .exterior
        lineBreakMode = .byTruncatingTail
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            imagePosition = .imageLeading
        }
        if let id { identified(id) }
        if let help {
            setAccessibilityHelp(help)
        }
    }

    func configureAction(id: String, title: String, label: String, help: String,
                         enabled: Bool, action: @escaping () -> Void) {
        identified(id, label: label)
        self.title = title
        setAccessibilityHelp(help)
        isEnabled = enabled
        invoke = action
    }

    @objc private func performAction() { invoke() }

    override func accessibilityLabel() -> String? {
        super.accessibilityLabel() ?? title
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return false }
        return sendAction(action, to: target)
    }

    func select(_ selected: Bool, tint: NSColor = .controlAccentColor) {
        accent = tint
        state = selected ? .on : .off
        setAccessibilitySelected(selected)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if role == .primary || role == .chip {
            size.width += 14
            size.height = max(size.height, role == .primary ? 25 : 21)
        }
        return size
    }

    private var outline: NSBezierPath {
        let radius: CGFloat = role == .chip ? bounds.height / 2 : 6
        return NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { outline.fill() }

    override func draw(_ dirtyRect: NSRect) {
        guard role == .primary || role == .chip else { return super.draw(dirtyRect) }
        let selected = state == .on
        let fill: NSColor = role == .primary
            ? (isEnabled ? accent : .disabledControlTextColor.withAlphaComponent(0.15))
            : (selected ? accent.withAlphaComponent(0.17) : .labelColor.withAlphaComponent(0.06))
        fill.setFill()
        outline.fill()
        if isHighlighted {
            NSColor.black.withAlphaComponent(0.12).setFill()
            outline.fill()
        }
        let color: NSColor = !isEnabled ? .disabledControlTextColor :
            (role == .primary ? .white : (selected ? accent : .labelColor))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: title, attributes: [
            .foregroundColor: color, .font: font ?? NSFont.systemFont(ofSize: 11), .paragraphStyle: style
        ])
        text.draw(in: bounds.insetBy(dx: 4, dy: floor((bounds.height - text.size().height) / 2)))
    }
}

extension RewindUI {
    static func message(_ author: String, text: String) -> NSView {
        NSStackView.column([caption(author), label(text, lines: 0, selectable: true)], spacing: 2)
            .surface(radius: 6, inset: 6)
    }

    static func disclosure(_ title: String, id: String, expanded: Bool, changed: @escaping (Bool) -> Void,
                           rows: @escaping () -> [NSView]) -> NSStackView {
        let column = NSStackView.column(spacing: 4)
        let toggle = RewindButton(title, id: id) {}
        toggle.alignment = .left
        toggle.imagePosition = .imageLeading
        column.appendRow(toggle)
        func display(_ open: Bool, _ toggle: RewindButton, _ column: NSStackView) {
            toggle.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
            toggle.setAccessibilityExpanded(open)
            if open {
                rows().forEach { column.appendRow($0) }
            } else {
                column.arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
            }
        }
        display(expanded, toggle, column)
        toggle.invoke = { [weak toggle, weak column] in
            guard let toggle, let column else { return }
            let open = !toggle.isAccessibilityExpanded()
            display(open, toggle, column)
            changed(open)
        }
        return column
    }
}

extension NSTextView {
    func configurePlainEditor() {
        isSelectable = true
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        drawsBackground = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = NSSize(width: 0, height: 0)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 6, height: 6)
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        font = .systemFont(ofSize: 12)
        textColor = .labelColor
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        focusRingType = .exterior
    }
}
