// SPDX-License-Identifier: MIT

import AppKit
import Observation

/// Observation fires before a mutation. Coalesce the writes and read the final
/// values on the next main-loop turn. The model never owns the window.
@MainActor
final class ViewObservation {
    static var keepObservingOffscreen: Bool {
        ProcessInfo.processInfo.environment["CODING_REWIND_NO_OFFSCREEN_OBSERVATION_STOP"] == "1"
    }

    private var isActive = false
    private var generation = 0
    private let render: () -> Void

    init(_ render: @escaping () -> Void) { self.render = render }

    func start(refreshIfActive: Bool = false) {
        guard !isActive || refreshIfActive else { return }
        isActive = true
        refresh()
    }

    func stop() {
        guard isActive, !Self.keepObservingOffscreen else { return }
        isActive = false
        // Invalidate both pending deliveries and one-shot observers still awaiting a write.
        generation += 1
    }

    func refresh() {
        guard isActive else { return }
        generation += 1
        withObservationTracking(render) { [weak self, generation] in
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.refresh()
                }
            }
        }
    }
}

extension NSStackView {
    /// Keep live editors in the hierarchy, including their field editors and IME sessions.
    func display(_ views: [NSView]) {
        for old in arrangedSubviews where !views.contains(old) { old.removeFromSuperview() }
        for (index, view) in views.enumerated() {
            if arrangedSubviews.indices.contains(index), arrangedSubviews[index] === view { continue }
            if view.superview != nil { view.removeFromSuperview() }
            insertArrangedSubview(view, at: index)
            if orientation == .vertical {
                view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            }
        }
    }

    static func panes(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let stack = row(views, spacing: spacing)
        stack.alignment = .top
        stack.distribution = .fill
        for view in views { view.heightAnchor.constraint(equalTo: stack.heightAnchor).isActive = true }
        return stack
    }
}

extension NSView {
    @discardableResult
    func sized(width: CGFloat? = nil, height: CGFloat? = nil) -> Self {
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let height { heightAnchor.constraint(equalToConstant: height).isActive = true }
        return self
    }

    func padded(_ inset: CGFloat) -> NSView {
        let wrapper = RewindView()
        wrapper.install(self, inset: inset)
        return wrapper
    }

    @discardableResult
    func semantic(_ value: String) -> Self {
        setAccessibilityValue(value)
        return self
    }
}

extension NSControl {
    @discardableResult
    func enabled(_ enabled: Bool) -> Self {
        isEnabled = enabled
        return self
    }
}

extension RewindField {
    func reflect(_ value: String) {
        guard stringValue != value, (currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        stringValue = value
    }
}

extension RewindUI {
    static func icon(_ symbol: String, _ label: String, _ id: String, help: String? = nil,
                     action: @escaping () -> Void) -> RewindButton {
        let button = RewindButton("", id: id, symbol: symbol, help: help, action: action)
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(label)
        return button
    }

    static func spinner() -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.startAnimation(nil)
        return indicator
    }
}

final class RewindToggle: NSButton {
    private var change: (Bool) -> Void = { _ in }

    convenience init(_ title: String, _ value: Bool, id: String? = nil,
                     change: @escaping (Bool) -> Void) {
        self.init(checkboxWithTitle: title, target: nil, action: nil)
        state = value ? .on : .off
        self.change = change
        target = self
        action = #selector(changed)
        controlSize = .small
        if let id { identified(id, label: title) }
    }

    @objc private func changed() { change(state == .on) }
}

final class RewindPicker: NSPopUpButton {
    private var change: (Int) -> Void = { _ in }

    convenience init<T: Equatable>(_ items: [T], selected: T, id: String? = nil, label: String,
                                   title: (T) -> String, change: @escaping (T) -> Void) {
        self.init(frame: .zero, pullsDown: false)
        for item in items {
            menu?.addItem(NSMenuItem(title: title(item), action: nil, keyEquivalent: ""))
        }
        if let index = items.firstIndex(of: selected) { selectItem(at: index) }
        self.change = { if items.indices.contains($0) { change(items[$0]) } }
        controlSize = .small
        target = self
        action = #selector(changed)
        setAccessibilityLabel(label)
        if let id { identified(id, label: label) }
    }

    @objc private func changed() { change(indexOfSelectedItem) }
}

final class RewindMenuItem: NSMenuItem {
    private var invoke: () -> Void = {}

    convenience init(_ title: String, enabled: Bool = true, action: @escaping () -> Void) {
        self.init(title: title, action: #selector(performAction), keyEquivalent: "")
        target = self
        isEnabled = enabled
        invoke = action
    }

    @objc private func performAction() { invoke() }
}

final class ClipSurface: RewindView {
    var onPress: () -> Void

    init(onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    var measureContent: ((CGFloat) -> CGFloat)?
    var updateInteractionState: ((String?) -> Void)?
    private(set) var hovering = false
    var hover: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    func addStripe(_ tint: NSColor) {
        let stripe = NSBox()
        stripe.boxType = .custom
        stripe.fillColor = tint
        stripe.borderWidth = 0
        if let measure = measureContent {
            measureContent = { width in
                let height = measure(width)
                stripe.frame = NSRect(x: 0, y: 4, width: 3, height: max(0, height - 8))
                return height
            }
            addSubview(stripe)
            return
        }
        stripe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stripe)
        NSLayoutConstraint.activate([stripe.leadingAnchor.constraint(equalTo: leadingAnchor),
            stripe.widthAnchor.constraint(equalToConstant: 3), stripe.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stripe.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)])
    }

    override func accessibilityPerformPress() -> Bool { onPress(); return true }
    override func mouseDown(with event: NSEvent) { onPress() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard hover != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; hover?(true) }
    override func mouseExited(with event: NSEvent) { hovering = false; hover?(false) }
}
