// SPDX-License-Identifier: MIT
// Non-blocking Accessibility timeout, one-time Electron/Chromium AX warmup, and generic Phase-1 quick probe
// aligned with MIT patterns in tisfeng/SelectedTextKit, ganeshmshetty/openclip, and p0deje/Maccy.

import AppKit
import ApplicationServices
import CodingRewindCore
import Darwin
import Foundation

public enum AppBundleID {
    public static let selfApp = "dev.codingrewind.app"
    public static let selfQAApp = "dev.codingrewind.app.qa"
    public static let antigravity = CapturedSelection.antigravityBundleIdentifier
    public static let dsh = CapturedSelection.dshBundleIdentifier
    public static let gemini = "com.google.GeminiMacOS"
    public static let chatGPTDesktop = "com.openai.codex"
    public static let chatGPTStandalone = "com.openai.chat"
    public static let safari = "com.apple.Safari"
    public static let chrome = "com.google.Chrome"
    public static let arc = "company.thebrowser.Browser"
    public static let brave = "com.brave.Browser"
    public static let supportedBrowserPrefixes = [safari, chrome, arc, brave]

    public static func isChatGPTDesktop(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier == chatGPTDesktop || bundleIdentifier == chatGPTStandalone
    }

    public static func isSelf(
        _ bundleIdentifier: String?,
        mainBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        bundleIdentifier == selfApp
            || bundleIdentifier == selfQAApp
            || bundleIdentifier == mainBundleIdentifier
    }

    public static func isSupportedBrowser(_ bundleIdentifier: String) -> Bool {
        supportedBrowserPrefixes.contains { bundleIdentifier.hasPrefix($0) }
    }
}

package enum AXSupport {
    package static let probeMessagingTimeout: Float = 0.15
    package static let captureMessagingTimeout: Float = 0.30

    package static func isTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    @discardableResult
    package static func setMessagingTimeout(_ element: AXUIElement, seconds: Float) -> AXError {
        AXUIElementSetMessagingTimeout(element, max(0, seconds))
    }

    @discardableResult
    package static func setBoolAttribute(_ element: AXUIElement, _ attribute: String, value: Bool) -> AXError {
        AXUIElementSetAttributeValue(element, attribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    package static func isAttributeSettable(_ node: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(node, attribute as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    package static func value(_ node: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    package static func parameterizedValue(
        _ node: AXUIElement,
        _ attribute: String,
        _ parameter: CFTypeRef
    ) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(node, attribute as CFString, parameter, &result) == .success else {
            return nil
        }
        return result
    }

    package static func element(_ raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(raw as AnyObject, to: AXUIElement.self)
    }

    package static func element(_ node: AXUIElement, _ attribute: String) -> AXUIElement? {
        element(value(node, attribute))
    }

    package static func string(_ node: AXUIElement, _ attribute: String) -> String? {
        value(node, attribute) as? String
    }

    package static func bool(_ node: AXUIElement, _ attribute: String) -> Bool? {
        value(node, attribute) as? Bool
    }

    package static func int(_ node: AXUIElement, _ attribute: String) -> Int? {
        value(node, attribute) as? Int
    }

    package static func children(_ node: AXUIElement) -> [AXUIElement] {
        value(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    package static func parent(_ node: AXUIElement) -> AXUIElement? {
        element(node, kAXParentAttribute)
    }

    package static func focusedWindow(_ app: AXUIElement) -> AXUIElement? {
        element(app, kAXFocusedWindowAttribute)
    }

    package static func focusedElement(_ app: AXUIElement) -> AXUIElement? {
        element(app, kAXFocusedUIElementAttribute)
    }

    package static func role(_ node: AXUIElement) -> String? {
        string(node, kAXRoleAttribute)
    }

    package static func subrole(_ node: AXUIElement) -> String? {
        string(node, kAXSubroleAttribute)
    }

    package static func identifier(_ node: AXUIElement) -> String? {
        string(node, kAXIdentifierAttribute)
    }

    package static func domIdentifier(_ node: AXUIElement) -> String? {
        string(node, "AXDOMIdentifier")
    }

    package static func domClasses(_ node: AXUIElement) -> [String] {
        value(node, "AXDOMClassList") as? [String] ?? []
    }

    package static func title(_ node: AXUIElement) -> String? {
        string(node, kAXTitleAttribute)
    }

    package static func descriptionText(_ node: AXUIElement) -> String? {
        string(node, kAXDescriptionAttribute)
    }

    package static func valueText(_ node: AXUIElement) -> String? {
        string(node, kAXValueAttribute)
    }

    package static func selectedText(_ node: AXUIElement) -> String? {
        string(node, kAXSelectedTextAttribute)
    }

    package static func url(_ node: AXUIElement) -> URL? {
        let raw = value(node, kAXURLAttribute)
        return (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
    }

    package static func urlString(_ node: AXUIElement) -> String? {
        let raw = value(node, kAXURLAttribute)
        return (raw as? URL)?.absoluteString ?? (raw as? String)
    }

    package static func cfRange(_ raw: CFTypeRef?) -> CFRange? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeDowncast(raw as AnyObject, to: AXValue.self)
        var range = CFRange()
        guard AXValueGetType(axVal) == .cfRange,
              AXValueGetValue(axVal, .cfRange, &range) else { return nil }
        return range
    }

    package static func cgRect(_ raw: CFTypeRef?) -> CGRect? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeDowncast(raw as AnyObject, to: AXValue.self)
        var rect = CGRect.zero
        guard AXValueGetType(axVal) == .cgRect,
              AXValueGetValue(axVal, .cgRect, &rect) else { return nil }
        return rect
    }

    package static func hasEditableAncestorValue(_ node: AXUIElement) -> Bool {
        guard let editable = value(node, "AXEditableAncestor"),
              CFGetTypeID(editable) != CFNullGetTypeID() else {
            return false
        }
        if let flag = editable as? Bool { return flag }
        return true
    }

    /// One-time per-PID async Electron/Chromium AX warmup.
    /// Sets `AXManualAccessibility = true` and `AXEnhancedUserInterface = true` off `@MainActor`.
    package static func enableManualAccessibility(pid: pid_t, bundleIdentifier: String? = nil) {
        AXManualAccessibilityWarmup.shared.warmUpIfNeeded(pid: pid, bundleIdentifier: bundleIdentifier)
    }

    /// Synchronous one-time warmup used only by explicit Phase-2 capture when activation warmup hasn't run yet.
    @discardableResult
    package static func ensureManualAccessibilityForCapture(pid: pid_t, bundleIdentifier: String? = nil) -> Bool {
        AXManualAccessibilityWarmup.shared.warmUpSynchronouslyIfNeeded(pid: pid, bundleIdentifier: bundleIdentifier)
    }
}

// MARK: - One-Time Per-PID Electron/Chromium AX Warmup

package final class AXManualAccessibilityWarmup: @unchecked Sendable {
    package static let shared = AXManualAccessibilityWarmup()

    package static let knownElectronOrChromiumBundles: Set<String> = [
        AppBundleID.antigravity,
        AppBundleID.chatGPTDesktop,
        AppBundleID.chatGPTStandalone,
        "com.anthropic.claudefordesktop",
        "notion.id",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "md.obsidian",
        "com.linear",
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.quora.poe.electron",
        "io.readwise.reader"
    ]

    private let lock = NSLock()
    private var warmedPIDs: Set<pid_t> = []
    private let queue: DispatchQueue
    private let isTrustedProvider: @Sendable () -> Bool
    private let isElectronProcessProvider: @Sendable (pid_t, String?) -> Bool
    private let performWarmup: @Sendable (pid_t) -> Void

    package init(
        queue: DispatchQueue = AXQuickSelectionProbe.queue,
        isTrustedProvider: @escaping @Sendable () -> Bool = { AXSupport.isTrusted(prompt: false) },
        isElectronProcessProvider: @escaping @Sendable (pid_t, String?) -> Bool = AXManualAccessibilityWarmup.defaultIsElectronOrChromiumProcess,
        performWarmup: @escaping @Sendable (pid_t) -> Void = AXManualAccessibilityWarmup.defaultPerformWarmup
    ) {
        self.queue = queue
        self.isTrustedProvider = isTrustedProvider
        self.isElectronProcessProvider = isElectronProcessProvider
        self.performWarmup = performWarmup
    }

    @discardableResult
    package func warmUpIfNeeded(pid: pid_t, bundleIdentifier: String? = nil) -> Bool {
        guard pid > 0, isTrustedProvider() else { return false }
        guard claimPIDForWarmup(pid) else { return false }
        let checkElectron = isElectronProcessProvider
        let execute = performWarmup
        queue.async {
            guard checkElectron(pid, bundleIdentifier) else { return }
            execute(pid)
        }
        return true
    }

    @discardableResult
    package func warmUpSynchronouslyIfNeeded(pid: pid_t, bundleIdentifier: String? = nil) -> Bool {
        guard pid > 0, isTrustedProvider() else { return false }
        guard claimPIDForWarmup(pid) else { return false }
        guard isElectronProcessProvider(pid, bundleIdentifier) else { return false }
        performWarmup(pid)
        return true
    }

    package func hasWarmedUp(pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return warmedPIDs.contains(pid)
    }

    package func reset() {
        lock.lock()
        warmedPIDs.removeAll()
        lock.unlock()
    }

    private func claimPIDForWarmup(_ pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if warmedPIDs.count > 96 {
            warmedPIDs = warmedPIDs.filter { existing in
                existing == pid || (kill(existing, 0) == 0 || errno != ESRCH)
            }
        }
        return warmedPIDs.insert(pid).inserted
    }

    package static func defaultIsElectronOrChromiumProcess(pid: pid_t, bundleIdentifier: String?) -> Bool {
        if let bundleIdentifier, knownElectronOrChromiumBundles.contains(bundleIdentifier) {
            return true
        }
        guard let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL else {
            return false
        }
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        let fm = FileManager.default
        return fm.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path)
            || fm.fileExists(atPath: frameworks.appendingPathComponent("Chromium Embedded Framework.framework").path)
    }

    private static func defaultPerformWarmup(pid: pid_t) {
        let appElement = AXUIElementCreateApplication(pid)
        AXSupport.setMessagingTimeout(appElement, seconds: AXSupport.probeMessagingTimeout)
        _ = AXSupport.setBoolAttribute(appElement, "AXManualAccessibility", value: true)
        _ = AXSupport.setBoolAttribute(appElement, "AXEnhancedUserInterface", value: true)
        _ = AXSupport.focusedWindow(appElement)
    }
}

// MARK: - Generic Fast Phase-1 Quick Selection Probe (Off-MainActor)

package protocol AXQuickProbeReading {
    associatedtype Node
    func nodesEqual(_ lhs: Node, _ rhs: Node) -> Bool
    func parent(of node: Node) -> Node?
    func role(of node: Node) -> String?
    func subrole(of node: Node) -> String?
    func domClasses(of node: Node) -> [String]
    func selectedText(of node: Node) -> String?
    func selectedTextRangeLength(of node: Node) -> Int?
    func markerSelectedText(of node: Node) -> String?
    func isValueSettable(of node: Node) -> Bool
    func hasEditableAncestor(of node: Node) -> Bool
    func markerSelectionBounds(of node: Node, primaryScreenHeight: CGFloat) -> CGRect?
    func rangeSelectionBounds(of node: Node, primaryScreenHeight: CGFloat) -> CGRect?
}

package struct AXQuickSelectionProbe: Sendable {
    package static let queue = DispatchQueue(
        label: "dev.codingrewind.selectionPopup.quickProbe",
        qos: .userInitiated
    )

    package struct Result: Equatable, Sendable {
        package let selectionRect: CGRect?

        package init(selectionRect: CGRect?) {
            self.selectionRect = selectionRect
        }
    }

    package enum HitTestOutcome<Node> {
        case element(Node)
        case foreignApplication
        case none
    }

    private static let alwaysDisallowedRoles: Set<String> = [
        "AXSecureTextField",
        kAXTextFieldRole,
        kAXComboBoxRole,
        kAXOutlineRole,
        kAXMenuBarRole,
        kAXMenuRole,
        kAXMenuItemRole,
        kAXScrollBarRole,
        kAXSplitterRole,
        kAXToolbarRole
    ]

    private static let alwaysDisallowedSubroles: Set<String> = [
        "AXSecureTextFieldSubrole",
        "AXSearchField",
        "AXLandmarkNavigation",
        "AXLandmarkComplementary",
        "AXLandmarkBanner"
    ]

    private static let editableComposerClasses: Set<String> = [
        "ProseMirror",
        "ql-editor",
        "public-DraftEditor-content"
    ]

    package init() {}

    /// Live off-MainActor Phase-1 probe with 0.15s AX messaging timeout.
    package func probe(
        pid: pid_t,
        mouseUpPoint: CGPoint,
        mouseDownPoint: CGPoint,
        primaryScreenHeight: CGFloat
    ) -> Result? {
        guard pid > 0, AXSupport.isTrusted(prompt: false) else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXSupport.setMessagingTimeout(appElement, seconds: AXSupport.probeMessagingTimeout)

        let isPointerSample = mouseUpPoint != .zero || mouseDownPoint != .zero
        let hitUpOutcome: HitTestOutcome<AXUIElement>
        if isPointerSample {
            let quartzUp = CGPoint(x: mouseUpPoint.x, y: primaryScreenHeight - mouseUpPoint.y)
            hitUpOutcome = Self.liveHitTestElement(at: quartzUp, expectedPID: pid, appElement: appElement)
        } else {
            hitUpOutcome = .none
        }

        let focused = AXSupport.focusedElement(appElement)
        if let focused {
            AXSupport.setMessagingTimeout(focused, seconds: AXSupport.probeMessagingTimeout)
        }
        return Self.evaluate(
            hitUpOutcome: hitUpOutcome,
            focused: focused,
            isPointerSample: isPointerSample,
            primaryScreenHeight: primaryScreenHeight,
            using: LiveQuickProbeReader()
        )
    }

    /// Pure generic Phase-1 probe logic, decoupled from host DOM class names and testable with in-memory AX trees.
    package static func evaluate<Reader: AXQuickProbeReading>(
        hitUpOutcome: HitTestOutcome<Reader.Node>,
        focused: Reader.Node?,
        isPointerSample: Bool,
        primaryScreenHeight: CGFloat,
        using reader: Reader
    ) -> Result? {
        let hitUp: Reader.Node?
        switch hitUpOutcome {
        case .foreignApplication:
            return nil
        case .element(let node):
            hitUp = node
        case .none:
            hitUp = nil
        }

        let focusedIsDisallowed = focused.map { isDisallowedElement($0, using: reader) } ?? false

        if let hitUp {
            guard !isDisallowedElement(hitUp, using: reader) else {
                return nil
            }
            // If focus is in an editable/secure control that itself holds a non-empty selection
            // (e.g. user dragged inside a ProseMirror composer and released slightly outside onto
            // a surrounding non-editable AXGroup), do not treat the composer's webArea selection
            // as selectable conversation prose. An empty caret in the composer still allows
            // selecting non-editable prose elsewhere in the window.
            if focusedIsDisallowed, hasNonEmptySelection(on: focused, using: reader) {
                return nil
            }
        } else if !isPointerSample {
            guard focused != nil, !focusedIsDisallowed else {
                return nil
            }
        } else if focusedIsDisallowed {
            return nil
        }

        let usableFocused: Reader.Node? = focusedIsDisallowed ? nil : focused

        let webArea = nearestWebArea(of: hitUp, using: reader)
            ?? nearestWebArea(of: usableFocused, using: reader)

        let hasSelection = hasNonEmptySelection(on: hitUp, using: reader)
            || hasNonEmptySelection(on: usableFocused, using: reader)
            || hasNonEmptySelection(on: webArea, using: reader)
            || hasNonEmptyMarkerSelection(on: webArea, using: reader)

        guard hasSelection else {
            return nil
        }

        let selectionRect = webArea.flatMap { reader.markerSelectionBounds(of: $0, primaryScreenHeight: primaryScreenHeight) }
            ?? hitUp.flatMap { reader.markerSelectionBounds(of: $0, primaryScreenHeight: primaryScreenHeight) }
            ?? usableFocused.flatMap { reader.markerSelectionBounds(of: $0, primaryScreenHeight: primaryScreenHeight) }
            ?? hitUp.flatMap { reader.rangeSelectionBounds(of: $0, primaryScreenHeight: primaryScreenHeight) }
            ?? usableFocused.flatMap { reader.rangeSelectionBounds(of: $0, primaryScreenHeight: primaryScreenHeight) }
            ?? webArea.flatMap { reader.rangeSelectionBounds(of: $0, primaryScreenHeight: primaryScreenHeight) }

        return Result(selectionRect: selectionRect)
    }

    package static func isDisallowedElement<Reader: AXQuickProbeReading>(
        _ element: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 32
    ) -> Bool {
        var current: Reader.Node? = element
        var depth = 0
        var sawReadOnlyCodeBlock = false
        var sawEditableHintBelowCodeBlock = false

        while let node = current, depth < maxDepth {
            depth += 1
            let role = reader.role(of: node)
            let subrole = reader.subrole(of: node)
            let classes = reader.domClasses(of: node)

            if let role, alwaysDisallowedRoles.contains(role) {
                return true
            }
            if let subrole, alwaysDisallowedSubroles.contains(subrole) {
                return true
            }
            if classes.contains(where: { editableComposerClasses.contains($0) }) {
                return true
            }

            let isCodeMirrorBlock = classes.contains("cm-content")
            if isCodeMirrorBlock {
                sawReadOnlyCodeBlock = true
            }

            if role == kAXTextAreaRole {
                if isCodeMirrorBlock {
                    sawReadOnlyCodeBlock = true
                } else if reader.isValueSettable(of: node) || reader.hasEditableAncestor(of: node) {
                    return true
                }
            } else if !sawReadOnlyCodeBlock, reader.hasEditableAncestor(of: node) {
                sawEditableHintBelowCodeBlock = true
            }

            if role == "AXWebArea" || role == kAXWindowRole {
                break
            }
            current = reader.parent(of: node)
        }

        if sawEditableHintBelowCodeBlock && !sawReadOnlyCodeBlock {
            return true
        }
        return false
    }

    private static func nearestWebArea<Reader: AXQuickProbeReading>(
        of element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 32
    ) -> Reader.Node? {
        var current = element
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            let role = reader.role(of: node)
            if role == "AXWebArea" {
                return node
            }
            if role == kAXWindowRole {
                return nil
            }
            current = reader.parent(of: node)
        }
        return nil
    }

    private static func hasNonEmptySelection<Reader: AXQuickProbeReading>(
        on node: Reader.Node?,
        using reader: Reader
    ) -> Bool {
        guard let node else { return false }
        if let text = reader.selectedText(of: node),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let length = reader.selectedTextRangeLength(of: node), length > 0 {
            return true
        }
        return false
    }

    private static func hasNonEmptyMarkerSelection<Reader: AXQuickProbeReading>(
        on node: Reader.Node?,
        using reader: Reader
    ) -> Bool {
        guard let node,
              let text = reader.markerSelectedText(of: node) else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func liveHitTestElement(
        at quartzPoint: CGPoint,
        expectedPID: pid_t,
        appElement: AXUIElement
    ) -> HitTestOutcome<AXUIElement> {
        let systemWide = AXUIElementCreateSystemWide()
        AXSupport.setMessagingTimeout(systemWide, seconds: AXSupport.probeMessagingTimeout)
        var systemHit: AXUIElement?
        if AXUIElementCopyElementAtPosition(systemWide, Float(quartzPoint.x), Float(quartzPoint.y), &systemHit) == .success,
           let systemHit {
            var hitPID: pid_t = 0
            if AXUIElementGetPid(systemHit, &hitPID) == .success {
                guard hitPID == expectedPID else { return .foreignApplication }
                AXSupport.setMessagingTimeout(systemHit, seconds: AXSupport.probeMessagingTimeout)
                return .element(systemHit)
            }
        }
        var appHit: AXUIElement?
        if AXUIElementCopyElementAtPosition(appElement, Float(quartzPoint.x), Float(quartzPoint.y), &appHit) == .success,
           let appHit {
            AXSupport.setMessagingTimeout(appHit, seconds: AXSupport.probeMessagingTimeout)
            return .element(appHit)
        }
        return .none
    }

    private struct LiveQuickProbeReader: AXQuickProbeReading {
        func nodesEqual(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool { CFEqual(lhs, rhs) }

        func parent(of node: AXUIElement) -> AXUIElement? {
            guard let parent = AXSupport.parent(node) else { return nil }
            AXSupport.setMessagingTimeout(parent, seconds: AXSupport.probeMessagingTimeout)
            return parent
        }

        func role(of node: AXUIElement) -> String? { AXSupport.role(node) }
        func subrole(of node: AXUIElement) -> String? { AXSupport.subrole(node) }
        func domClasses(of node: AXUIElement) -> [String] { AXSupport.domClasses(node) }
        func selectedText(of node: AXUIElement) -> String? { AXSupport.selectedText(node) }

        func selectedTextRangeLength(of node: AXUIElement) -> Int? {
            guard let range = AXSupport.cfRange(AXSupport.value(node, kAXSelectedTextRangeAttribute)),
                  range.location != kCFNotFound else {
                return nil
            }
            return range.length
        }

        func markerSelectedText(of node: AXUIElement) -> String? {
            guard let markerRange = AXSupport.value(node, "AXSelectedTextMarkerRange") else {
                return nil
            }
            return AXSupport.parameterizedValue(node, "AXStringForTextMarkerRange", markerRange) as? String
        }

        func isValueSettable(of node: AXUIElement) -> Bool {
            AXSupport.isAttributeSettable(node, kAXValueAttribute)
        }

        func hasEditableAncestor(of node: AXUIElement) -> Bool {
            AXSupport.hasEditableAncestorValue(node)
        }

        func markerSelectionBounds(of node: AXUIElement, primaryScreenHeight: CGFloat) -> CGRect? {
            guard let markerRange = AXSupport.value(node, "AXSelectedTextMarkerRange"),
                  let boundsRef = AXSupport.parameterizedValue(node, "AXBoundsForTextMarkerRange", markerRange) else {
                return nil
            }
            return unpackAppKitRect(from: boundsRef, primaryScreenHeight: primaryScreenHeight)
        }

        func rangeSelectionBounds(of node: AXUIElement, primaryScreenHeight: CGFloat) -> CGRect? {
            guard let rangeValue = AXSupport.value(node, kAXSelectedTextRangeAttribute),
                  let cfRange = AXSupport.cfRange(rangeValue),
                  cfRange.location != kCFNotFound,
                  cfRange.length > 0,
                  let boundsRef = AXSupport.parameterizedValue(node, kAXBoundsForRangeParameterizedAttribute, rangeValue) else {
                return nil
            }
            return unpackAppKitRect(from: boundsRef, primaryScreenHeight: primaryScreenHeight)
        }

        private func unpackAppKitRect(from ref: CFTypeRef, primaryScreenHeight: CGFloat) -> CGRect? {
            guard let quartzRect = AXSupport.cgRect(ref),
                  quartzRect.width > 0,
                  quartzRect.height > 0,
                  quartzRect.origin.x.isFinite,
                  quartzRect.origin.y.isFinite else {
                return nil
            }
            return CGRect(
                x: quartzRect.origin.x,
                y: primaryScreenHeight - quartzRect.maxY,
                width: quartzRect.width,
                height: quartzRect.height
            )
        }
    }
}
