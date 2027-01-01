// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Observation

package enum AccessibilityGuideLayout {
    package static let panelSize = CGSize(width: 368, height: 500)
    package static let gapFromSystemSettings: CGFloat = 16
    package static let screenEdgeInset: CGFloat = 16

    package static func panelOrigin(
        panelSize: CGSize = Self.panelSize,
        systemSettingsFrame: CGRect?,
        visibleFrame: CGRect
    ) -> CGPoint {
        let minX = visibleFrame.minX + screenEdgeInset
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - screenEdgeInset)
        let minY = visibleFrame.minY + screenEdgeInset
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - screenEdgeInset)

        guard let target = systemSettingsFrame,
              target.width > 0,
              target.height > 0 else {
            let x = visibleFrame.midX + 40
            let y = visibleFrame.midY - panelSize.height / 2
            return CGPoint(
                x: round(min(max(x, minX), maxX)),
                y: round(min(max(y, minY), maxY))
            )
        }

        let rightCandidateX = target.maxX + gapFromSystemSettings
        let leftCandidateX = target.minX - panelSize.width - gapFromSystemSettings
        let chosenX: CGFloat
        if rightCandidateX <= maxX {
            chosenX = rightCandidateX
        } else if leftCandidateX >= minX {
            chosenX = leftCandidateX
        } else {
            chosenX = maxX
        }

        let alignedTopY = target.maxY - panelSize.height
        return CGPoint(
            x: round(min(max(chosenX, minX), maxX)),
            y: round(min(max(alignedTopY, minY), maxY))
        )
    }

    @MainActor
    package static func systemSettingsWindowFrame(
        screens: [NSScreen] = NSScreen.screens
    ) -> CGRect? {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        let primaryHeight = SelectionPopupLayout.primaryScreenHeight(screens: screens)
        let ownerPIDs = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
                .map(\.processIdentifier)
        )
        for info in windowList {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }
            let ownerPID = (info[kCGWindowOwnerPID as String] as? pid_t) ?? -1
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard ownerPIDs.contains(ownerPID) || ownerName == "System Settings" || ownerName == "系统设置" else {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let quartzRect = CGRect(dictionaryRepresentation: boundsDict),
                  quartzRect.width >= 300,
                  quartzRect.height >= 300 else {
                continue
            }
            return SelectionPopupLayout.appKitRect(fromQuartz: quartzRect, primaryScreenHeight: primaryHeight)
        }
        return nil
    }
}

package enum AccessibilityGuideStrings {
    static func windowTitle(in language: AppLanguage) -> String {
        language == .zhHans ? "权限授权导引" : "Permission Setup Guide"
    }

    static func badgeTitle(isOverridePane: Bool, in language: AppLanguage) -> String {
        switch (language, isOverridePane) {
        case (.zhHans, true): "macOS 27.3+ 权限导引"
        case (.zhHans, false): "辅助功能导引"
        case (.en, true): "macOS 27.3+ Setup"
        case (.en, false): "Accessibility Setup"
        }
    }

    static func waitingStatus(in language: AppLanguage) -> String {
        language == .zhHans ? "等待授权…" : "Waiting…"
    }

    static func grantedStatus(in language: AppLanguage) -> String {
        language == .zhHans ? "已授权" : "Granted"
    }

    static func headerTitle(isOverridePane: Bool, in language: AppLanguage) -> String {
        switch (language, isOverridePane) {
        case (.zhHans, true): "允许 Coding Rewind 读取划选文本"
        case (.zhHans, false): "将 Coding Rewind 拖入辅助功能"
        case (.en, true): "Allow Coding Rewind to Read Selection"
        case (.en, false): "Drag Coding Rewind into Accessibility"
        }
    }

    static func headerSubtitle(isOverridePane: Bool, in language: AppLanguage) -> String {
        switch (language, isOverridePane) {
        case (.zhHans, true):
            "macOS 27.3 已将此项更名为「系统与App保护覆盖」（System & App Protection Override），按下面 3 步完成，本窗口会自动变绿关闭。"
        case (.zhHans, false):
            "直接按住下方图标拖入左侧「辅助功能」列表并开启开关，授权后本窗口会自动变绿关闭。"
        case (.en, true):
            "macOS 27.3 moved this from Accessibility to System & App Protection Override. Follow the 3 steps below—this guide updates automatically."
        case (.en, false):
            "Drag the app tile below into the Accessibility list in System Settings, then toggle it on."
        }
    }

    static func grantedHeadline(in language: AppLanguage) -> String {
        language == .zhHans ? "授权成功！" : "You're All Set!"
    }

    static func grantedDetail(in language: AppLanguage) -> String {
        language == .zhHans
            ? "现在无需重启，直接在 ChatGPT、Antigravity 或 Gemini 中划选文字就会弹出暂存胶囊。"
            : "No restart needed. Select text in ChatGPT, Antigravity, or Gemini to see the floating stash capsule."
    }

    static func dragTileHint(isOverridePane: Bool, in language: AppLanguage) -> String {
        if isOverridePane {
            return language == .zhHans
                ? "点「选取 App…」后，将图标拖进文件选择框"
                : "Click Choose App…, then drag this icon into the file picker"
        }
        return language == .zhHans ? "按住拖动图标，放进系统设置列表" : "Drag this icon into the Accessibility list"
    }

    static func dragBadge(in language: AppLanguage) -> String {
        language == .zhHans ? "可拖动" : "Drag Me"
    }

    static func step1Title(in language: AppLanguage) -> String {
        language == .zhHans ? "点击左侧设置左下角的 +" : "Click + at bottom-left of System Settings"
    }

    static func step1Detail(in language: AppLanguage) -> String {
        language == .zhHans
            ? "在「最近请求」中选 Coding Rewind。未列出时，点「选取 App…」，按 ⌘⇧G 输入应用路径。"
            : "Select Coding Rewind in Recently Requested. If missing, use Choose App… and press ⌘⇧G to enter the app path."
    }

    static func step2Title(in language: AppLanguage) -> String {
        language == .zhHans ? "选择权限范围" : "Choose Control Scope"
    }

    static func step2Detail(in language: AppLanguage) -> String {
        language == .zhHans
            ? "点 Override System Protections（覆盖系统保护）即可覆盖所有支持应用；也可点 Choose Apps 仅勾选 ChatGPT、Antigravity 等。"
            : "Pick Override System Protections for all apps, or Choose Apps to limit access to ChatGPT, Antigravity, etc."
    }

    static func step3Title(in language: AppLanguage) -> String {
        language == .zhHans ? "逐项确认并授权" : "Review and Authorize"
    }

    static func step3Detail(in language: AppLanguage) -> String {
        language == .zhHans
            ? "向下滚动，逐行点「好」，再点「允许系统与 App 保护覆盖」，用触控 ID 或密码确认。"
            : "Scroll down and click OK for each warning. Click Allow and confirm with Touch ID or your password."
    }

    static func openSettingsButton(in language: AppLanguage) -> String {
        language == .zhHans ? "重新打开设置" : "Reopen Settings"
    }

    static func revealInFinderButton(in language: AppLanguage) -> String {
        language == .zhHans ? "Finder 中显示" : "Show in Finder"
    }

    static func resetApprovalButton(in language: AppLanguage) -> String {
        language == .zhHans ? "重置失效授权" : "Reset Stale"
    }

    static func doneButton(in language: AppLanguage) -> String {
        language == .zhHans ? "完成" : "Done"
    }
}

@MainActor
@Observable
public final class AccessibilityGuideModel {
    public var isTrusted: Bool
    public var language: AppLanguage
    public let isOverridePane: Bool
    public let appBundleURL: URL

    public init(
        isTrusted: Bool,
        language: AppLanguage,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        appBundleURL: URL = Bundle.main.bundleURL
    ) {
        self.isTrusted = isTrusted
        self.language = language
        self.isOverridePane = AppStrings.usesSystemProtectionOverridePane(osVersion: osVersion)
        self.appBundleURL = appBundleURL
    }
}

@MainActor
public final class AccessibilityGuidePanelController: NSObject, NSWindowDelegate {
    private let model: AccessibilityGuideModel
    private let checkTrusted: @MainActor () -> Bool
    private let onOpenSettings: @MainActor () -> Void
    private let onResetApproval: @MainActor () -> Void
    private let onRevealInFinder: @MainActor (URL) -> Void
    private let onPermissionGranted: @MainActor () -> Void

    private var panel: NSPanel?
    private var pollTask: Task<Void, Never>?
    private var autoCloseTask: Task<Void, Never>?

    public var isVisible: Bool {
        panel?.isVisible == true
    }

    public init(
        language: AppLanguage = .zhHans,
        appBundleURL: URL = Bundle.main.bundleURL,
        checkTrusted: (@MainActor () -> Bool)? = nil,
        onOpenSettings: @escaping @MainActor () -> Void,
        onResetApproval: @escaping @MainActor () -> Void,
        onRevealInFinder: @escaping @MainActor (URL) -> Void = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        onPermissionGranted: @escaping @MainActor () -> Void
    ) {
        let resolvedCheck = checkTrusted ?? { AXSupport.isTrusted(prompt: false) }
        self.model = AccessibilityGuideModel(
            isTrusted: resolvedCheck(),
            language: language,
            appBundleURL: appBundleURL
        )
        self.checkTrusted = resolvedCheck
        self.onOpenSettings = onOpenSettings
        self.onResetApproval = onResetApproval
        self.onRevealInFinder = onRevealInFinder
        self.onPermissionGranted = onPermissionGranted
        super.init()
    }

    isolated deinit {
        pollTask?.cancel()
        autoCloseTask?.cancel()
    }

    public func updateLanguage(_ language: AppLanguage) {
        model.language = language
        panel?.title = AccessibilityGuideStrings.windowTitle(in: language)
    }

    public func presentBesideSystemSettings() {
        model.isTrusted = checkTrusted()
        let panel = ensurePanel()
        positionPanel(panel)
        panel.orderFrontRegardless()
        startPollingIfNeeded()
        // Re-snap once after System Settings finishes opening its window.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            guard let self, let panel = self.panel, panel.isVisible else { return }
            self.positionPanel(panel)
        }
    }

    public func close() {
        panel?.orderOut(nil)
        releasePanel()
    }

    public func windowWillClose(_ notification: Notification) {
        releasePanel()
    }

    private func releasePanel() {
        pollTask?.cancel()
        pollTask = nil
        autoCloseTask?.cancel()
        autoCloseTask = nil
        panel?.contentView = NSView()
        panel = nil
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let size = AccessibilityGuideLayout.panelSize
        let created = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        created.title = AccessibilityGuideStrings.windowTitle(in: model.language)
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isFloatingPanel = true
        created.level = .floating
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isMovableByWindowBackground = true
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.delegate = self

        let view = AccessibilityGuideView(
            model: model,
            onOpenSettings: { [weak self] in self?.onOpenSettings() },
            onResetApproval: { [weak self] in self?.onResetApproval() },
            onRevealInFinder: { [weak self] in
                guard let self else { return }
                self.onRevealInFinder(self.model.appBundleURL)
            },
            onClose: { [weak self] in self?.close() }
        )
        view.frame = NSRect(origin: .zero, size: size)
        created.contentView = view
        panel = created
        return created
    }

    private func positionPanel(_ panel: NSPanel) {
        let settingsFrame = AccessibilityGuideLayout.systemSettingsWindowFrame()
        let targetScreen: NSScreen? = {
            if let settingsFrame {
                let mid = CGPoint(x: settingsFrame.midX, y: settingsFrame.midY)
                return NSScreen.screens.first(where: { $0.frame.contains(mid) || $0.frame.intersects(settingsFrame) })
            }
            let mouse = NSEvent.mouseLocation
            return NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
        }()
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = AccessibilityGuideLayout.panelOrigin(
            panelSize: panel.frame.size,
            systemSettingsFrame: settingsFrame,
            visibleFrame: visible
        )
        panel.setFrameOrigin(origin)
    }

    private func startPollingIfNeeded() {
        pollTask?.cancel()
        guard !model.isTrusted else {
            scheduleAutoClose()
            return
        }
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.panel?.isVisible == true {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, self.panel?.isVisible == true else { break }
                if self.checkTrusted() {
                    self.model.isTrusted = true
                    self.onPermissionGranted()
                    self.scheduleAutoClose()
                    break
                }
            }
        }
    }

    private func scheduleAutoClose() {
        autoCloseTask?.cancel()
        autoCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled else { return }
            self.close()
        }
    }
}

@MainActor
public final class AccessibilityGuideView: NSView {
    private typealias Strings = AccessibilityGuideStrings
    public let model: AccessibilityGuideModel
    public let onOpenSettings: @MainActor () -> Void
    public let onResetApproval: @MainActor () -> Void
    public let onRevealInFinder: @MainActor () -> Void
    public let onClose: @MainActor () -> Void

    public init(model: AccessibilityGuideModel,
                onOpenSettings: @escaping @MainActor () -> Void,
                onResetApproval: @escaping @MainActor () -> Void,
                onRevealInFinder: @escaping @MainActor () -> Void,
                onClose: @escaping @MainActor () -> Void) {
        self.model = model
        self.onOpenSettings = onOpenSettings
        self.onResetApproval = onResetApproval
        self.onRevealInFinder = onRevealInFinder
        self.onClose = onClose
        super.init(frame: .init(origin: .zero, size: AccessibilityGuideLayout.panelSize))
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        let (lang, trusted) = withObservationTracking {
            (model.language, model.isTrusted)
        } onChange: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        let modern = model.isOverridePane
        let badge = RewindUI.label(Strings.badgeTitle(isOverridePane: modern, in: lang),
                                   size: 11, weight: .semibold, color: .controlAccentColor)
        let status = trusted ? Strings.grantedStatus(in: lang) : Strings.waitingStatus(in: lang)
        let top = NSStackView.row([badge, NSView.spring(),
                                   RewindUI.symbol("circle.fill", size: 7, color: trusted ? .systemGreen : .systemOrange),
                                   RewindUI.caption(status)])
        let stack = NSStackView.column([top], spacing: modern && !trusted ? 7 : 10)
        if trusted {
            let headline = RewindUI.label(Strings.grantedHeadline(in: lang), size: 18, weight: .semibold)
            headline.alignment = .center
            let detail = RewindUI.label(Strings.grantedDetail(in: lang), size: 12.5, color: .secondaryLabelColor, lines: 0)
            detail.alignment = .center
            let done = RewindButton(Strings.doneButton(in: lang), role: .primary, action: onClose)
            let above = NSView.spring()
            let below = NSView.spring()
            let left = NSView.spring()
            let right = NSView.spring()
            stack.appendRow(above)
            stack.appendRow(RewindUI.symbol("checkmark.seal.fill", size: 46, color: .systemGreen))
            stack.appendRow(headline)
            stack.appendRow(detail)
            stack.appendRow(NSStackView.row([left, done, right]))
            stack.appendRow(below)
            above.heightAnchor.constraint(equalTo: below.heightAnchor).isActive = true
            left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        } else {
            stack.appendRow(RewindUI.label(Strings.headerTitle(isOverridePane: modern, in: lang),
                                          size: 15, weight: .semibold, lines: 0))
            stack.appendRow(RewindUI.label(Strings.headerSubtitle(isOverridePane: modern, in: lang),
                                          color: .secondaryLabelColor, lines: 0))
            if modern {
                let steps = [(Strings.step1Title(in: lang), Strings.step1Detail(in: lang)),
                             (Strings.step2Title(in: lang), Strings.step2Detail(in: lang)),
                             (Strings.step3Title(in: lang), Strings.step3Detail(in: lang))]
                for (index, step) in steps.enumerated() {
                    let number = RewindUI.symbol("\(index + 1).circle.fill", size: 17)
                    let description = NSStackView.column([
                        RewindUI.label(step.0, size: 12, weight: .semibold, lines: 0),
                        RewindUI.label(step.1, size: 11, color: .secondaryLabelColor, lines: 0)
                    ], spacing: 3)
                    let row = NSStackView.row([number, description], spacing: 8)
                    row.alignment = .top
                    stack.appendRow(row.surface(.controlBackgroundColor, opacity: 0.85, inset: 6))
                }
            }
            let hint = Strings.dragTileHint(isOverridePane: modern, in: lang)
            stack.appendRow(GuideDragTile(url: model.appBundleURL, language: lang, hint: hint))
            stack.appendRow(NSView.spring())
            stack.appendRow(RewindUI.divider())
            stack.appendRow(NSStackView.row([
                RewindButton(Strings.openSettingsButton(in: lang), role: .primary, action: onOpenSettings),
                RewindButton(Strings.revealInFinderButton(in: lang), role: .secondary, action: onRevealInFinder),
                NSView.spring(), RewindButton(Strings.resetApprovalButton(in: lang), action: onResetApproval)
            ]))
        }
        let container = NSView()
        container.pin(stack, inset: 15)
        subviews.forEach { $0.removeFromSuperview() }
        let effect = NSVisualEffectView.backdrop(container, material: .windowBackground)
        pin(effect)
        // Keep the full-size content view clear of the utility window's close button.
        stack.edgeInsets = .init(top: 10, left: 0, bottom: 0, right: 0)
    }
}

private final class GuideDragTile: NSView, NSDraggingSource {
    let url: URL
    let icon: NSImage

    init(url: URL, language: AppLanguage, hint: String) {
        self.url = url
        icon = NSWorkspace.shared.icon(forFile: url.path)
        super.init(frame: .zero)
        let image = NSImageView(image: icon)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.widthAnchor.constraint(equalToConstant: 38).isActive = true
        image.heightAnchor.constraint(equalToConstant: 38).isActive = true
        let description = NSStackView.column([
            RewindUI.label(url.lastPathComponent, size: 12.5, weight: .semibold),
            RewindUI.label(hint, color: .secondaryLabelColor, lines: 0)
        ], spacing: 3)
        let badge = RewindUI.caption(AccessibilityGuideStrings.dragBadge(in: language))
        badge.setContentHuggingPriority(.required, for: .horizontal)
        pin(NSStackView.row([image, description, badge]).surface(.controlAccentColor, opacity: 0.09))
        setAccessibilityHelp(url.path)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - 19, y: point.y - 19, width: 38, height: 38), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
