// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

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
        switch (language, isOverridePane) {
        case (.zhHans, true): "点 + → Choose App… 时，可直接把这个图标拖进选文件框"
        case (.zhHans, false): "按住拖动图标，直接放进左侧系统设置列表"
        case (.en, true): "Click + → Choose App…, then drag this icon into the file picker"
        case (.en, false): "Drag this icon directly into the Accessibility list"
        }
    }

    static func dragBadge(in language: AppLanguage) -> String {
        language == .zhHans ? "可拖动" : "Drag Me"
    }

    static func step1Title(in language: AppLanguage) -> String {
        language == .zhHans ? "点击左侧设置左下角的 +" : "Click + at bottom-left of System Settings"
    }

    static func step1Detail(in language: AppLanguage) -> String {
        language == .zhHans
            ? "选 Recently Requested（最近请求）→ Coding Rewind；若未出现，选 Choose App… 再把下方图标拖进去。"
            : "Pick Recently Requested → Coding Rewind, or Choose App… and drop the icon below into the file dialog."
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
        language == .zhHans ? "逐行点亮锁图标并用 Touch ID 确认" : "Unlock Review Rows & Authenticate"
    }

    static func step3Detail(in language: AppLanguage) -> String {
        language == .zhHans
            ? "在系统确认页依次点击每行锁图标后完成指纹/密码验证，几百毫秒内自动生效。"
            : "Click each lock icon in the review sheet and confirm with Touch ID or your password."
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
        pollTask?.cancel()
        pollTask = nil
        autoCloseTask?.cancel()
        autoCloseTask = nil
        panel?.orderOut(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        pollTask?.cancel()
        pollTask = nil
        autoCloseTask?.cancel()
        autoCloseTask = nil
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
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        created.contentView = hosting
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
public struct AccessibilityGuideView: View {
    @Bindable public var model: AccessibilityGuideModel
    public let onOpenSettings: @MainActor () -> Void
    public let onResetApproval: @MainActor () -> Void
    public let onRevealInFinder: @MainActor () -> Void
    public let onClose: @MainActor () -> Void

    @State private var isDraggingTile = false
    @Environment(\.colorScheme) private var colorScheme

    public init(
        model: AccessibilityGuideModel,
        onOpenSettings: @escaping @MainActor () -> Void,
        onResetApproval: @escaping @MainActor () -> Void,
        onRevealInFinder: @escaping @MainActor () -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.model = model
        self.onOpenSettings = onOpenSettings
        self.onResetApproval = onResetApproval
        self.onRevealInFinder = onRevealInFinder
        self.onClose = onClose
    }

    private var lang: AppLanguage { model.language }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(AccessibilityGuideStrings.badgeTitle(isOverridePane: model.isOverridePane, in: lang))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isTrusted ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(
                        model.isTrusted
                            ? AccessibilityGuideStrings.grantedStatus(in: lang)
                            : AccessibilityGuideStrings.waitingStatus(in: lang)
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(model.isTrusted ? Color.green : Color.secondary)
                }
            }
            .padding(.top, 14)

            if model.isTrusted {
                grantedView
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AccessibilityGuideStrings.headerTitle(isOverridePane: model.isOverridePane, in: lang))
                        .font(.system(size: 15, weight: .semibold))
                    Text(AccessibilityGuideStrings.headerSubtitle(isOverridePane: model.isOverridePane, in: lang))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.isOverridePane {
                    VStack(alignment: .leading, spacing: 8) {
                        stepRow(
                            number: "1",
                            title: AccessibilityGuideStrings.step1Title(in: lang),
                            detail: AccessibilityGuideStrings.step1Detail(in: lang),
                            pillText: "+  →  Recently Requested"
                        )
                        stepRow(
                            number: "2",
                            title: AccessibilityGuideStrings.step2Title(in: lang),
                            detail: AccessibilityGuideStrings.step2Detail(in: lang),
                            pillText: "Override System Protections"
                        )
                        stepRow(
                            number: "3",
                            title: AccessibilityGuideStrings.step3Title(in: lang),
                            detail: AccessibilityGuideStrings.step3Detail(in: lang),
                            pillText: "🔒 → Touch ID"
                        )
                    }
                }

                draggableAppTile

                Spacer(minLength: 0)

                Divider()

                HStack(spacing: 8) {
                    Button(AccessibilityGuideStrings.openSettingsButton(in: lang), action: onOpenSettings)
                        .rewindButtonRole(.primary)
                        .controlSize(.small)
                    Button(AccessibilityGuideStrings.revealInFinderButton(in: lang), action: onRevealInFinder)
                        .rewindButtonRole(.secondary)
                        .controlSize(.small)
                    Spacer(minLength: 0)
                    Button(AccessibilityGuideStrings.resetApprovalButton(in: lang), action: onResetApproval)
                        .rewindButtonRole(.toolbar)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .frame(
            width: AccessibilityGuideLayout.panelSize.width,
            height: AccessibilityGuideLayout.panelSize.height,
            alignment: .topLeading
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, lang.locale)
    }

    private var grantedView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 46))
                .foregroundStyle(Color.green)
            Text(AccessibilityGuideStrings.grantedHeadline(in: lang))
                .font(.system(size: 18, weight: .semibold))
            Text(AccessibilityGuideStrings.grantedDetail(in: lang))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
            Button(AccessibilityGuideStrings.doneButton(in: lang), action: onClose)
                .rewindButtonRole(.primary)
                .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func stepRow(number: String, title: String, detail: String, pillText: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(number)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.accentColor))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                }
                Text(pillText)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.11)))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                }
        )
    }

    private var draggableAppTile: some View {
        let appURL = model.appBundleURL
        let appName = appURL.lastPathComponent.isEmpty ? "CodingRewind.app" : appURL.lastPathComponent
        let iconImage = NSWorkspace.shared.icon(forFile: appURL.path)

        return HStack(spacing: 10) {
            Image(nsImage: iconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 38, height: 38)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 3, y: 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(appName)
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(AccessibilityGuideStrings.dragBadge(in: lang))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                }
                Text(AccessibilityGuideStrings.dragTileHint(isOverridePane: model.isOverridePane, in: lang))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 2)

            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(isDraggingTile ? 0.14 : 0.06))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            Color.accentColor.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1.25, dash: [5, 3])
                        )
                }
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onDrag {
            isDraggingTile = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                isDraggingTile = false
            }
            let provider = NSItemProvider(item: appURL as NSURL, typeIdentifier: UTType.fileURL.identifier)
            provider.suggestedName = appName
            return provider
        } preview: {
            HStack(spacing: 8) {
                Image(nsImage: iconImage)
                    .resizable()
                    .frame(width: 28, height: 28)
                Text(appName)
                    .font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .help(appURL.path)
    }
}
