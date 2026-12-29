// SPDX-License-Identifier: MIT
// Two-phase non-intrusive selection probe and floating capsule adapted from GaimsDevSoftware/linuxpop (MIT),
// tisfeng/SelectedTextKit (MIT), ganeshmshetty/openclip (MIT), and p0deje/Maccy (MIT).

import AppKit
import ApplicationServices
import CodingRewindCore
import KeyboardShortcuts
import Observation

package enum SelectionPopupHost: Equatable, Sendable {
    case antigravity
    case chatGPTApp
    case geminiApp

    package init?(bundleIdentifier: String?) {
        if bundleIdentifier == AppBundleID.antigravity {
            self = .antigravity
        } else if AppBundleID.isChatGPTDesktop(bundleIdentifier) {
            self = .chatGPTApp
        } else if bundleIdentifier == AppBundleID.gemini {
            self = .geminiApp
        } else {
            return nil
        }
    }

    package var preferredVerticalPlacement: SelectionPopupLayout.VerticalPlacement {
        switch self {
        case .antigravity, .geminiApp: .above
        case .chatGPTApp: .below
        }
    }
}

package enum SelectionPopupHostPolicy {
    package static let recommendedBundles: Set<String> = [
        AppBundleID.antigravity,
        AppBundleID.chatGPTDesktop,
        AppBundleID.chatGPTStandalone,
        AppBundleID.gemini,
        "com.anthropic.claudefordesktop",
        "ai.perplexity.mac",
        "com.quora.poe.electron",
        "com.apple.Preview",
        "com.apple.iBooksX",
        "com.apple.Notes",
        "com.apple.mail",
        "com.apple.MobileSMS",
        "notion.id",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "ru.keepcoder.Telegram",
        "com.tencent.xinWeChat",
        "com.electron.lark",
        "com.bytedance.feishu",
        "md.obsidian",
        "org.zotero.zotero",
        "com.readdle.PDFExpert-Mac",
        "com.linear",
        "io.readwise.reader",
        "net.shinyfrog.bear",
        "com.lukilabs.lukiapp",
        "com.reederapp.5.macOS",
        "com.reederapp.macOS"
    ]

    package static let excludedBrowserBundles: Set<String> = [
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "app.zen-browser.zen",
        "com.kagi.kagimacOS",
        "com.sigmaos.sigmaos.macos",
        "ai.perplexity.comet",
        "com.openai.atlas"
    ]

    package static let excludedIDEAndEditorBundles: Set<String> = [
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "com.vscodium",
        "dev.zed.Zed",
        "com.sublimetext.4",
        "com.sublimetext.3",
        "com.panic.Nova"
    ]

    package static let excludedTerminalBundles: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio"
    ]

    package static let excludedPasswordManagerBundles: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.dashlane.Dashlane",
        "in.sinew.Enpass-Desktop",
        "me.proton.pass.electron",
        "com.markmcguill.strongbox.mac"
    ]

    package static let excludedSystemUIBundles: Set<String> = [
        "com.apple.loginwindow",
        "com.apple.SecurityAgent",
        "com.apple.ScreenSaver.Engine",
        "com.apple.dock",
        "com.apple.Spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred"
    ]

    package static let excludedPrefixes: [String] = [
        "com.jetbrains.",
        "com.1password.",
        "com.agilebits.onepassword"
    ]

    package static func isAlwaysExcluded(_ bundleIdentifier: String?) -> Bool {
        guard let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return true
        }
        if AppBundleID.isSelf(bundleID) || bundleID == AppBundleID.dsh {
            return true
        }
        if AppBundleID.isSupportedBrowser(bundleID) || excludedBrowserBundles.contains(bundleID) {
            return true
        }
        return false
    }

    package static func isEligible(bundleIdentifier: String?, scope: SelectionPopupScope) -> Bool {
        guard let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty,
              !isAlwaysExcluded(bundleID) else {
            return false
        }
        switch scope {
        case .recommendedApps:
            return recommendedBundles.contains(bundleID)
        case .allApps:
            if excludedIDEAndEditorBundles.contains(bundleID)
                || excludedTerminalBundles.contains(bundleID)
                || excludedPasswordManagerBundles.contains(bundleID)
                || excludedSystemUIBundles.contains(bundleID) {
                return false
            }
            if excludedPrefixes.contains(where: { bundleID.hasPrefix($0) }) {
                return false
            }
            return true
        }
    }

    package static func preferredVerticalPlacement(
        for bundleIdentifier: String?
    ) -> SelectionPopupLayout.VerticalPlacement {
        if AppBundleID.isChatGPTDesktop(bundleIdentifier) {
            return .below
        }
        return .above
    }
}

package enum SelectionPopupStyleMetrics {
    package static let pillHeight: CGFloat = 26
    package static let shadowOutset: CGFloat = 8
    package static let minPillWidth: CGFloat = 64
    package static let horizontalPadding: CGFloat = 10
    package static let badgeHorizontalPadding: CGFloat = 8
    package static let itemSpacing: CGFloat = 5
    package static let placePopoverWidth: CGFloat = 232
    package static let placePopoverMaxHeight: CGFloat = 264
    package static let placePopoverGap: CGFloat = 6
}

package struct SelectionGestureEvaluator: Equatable, Sendable {
    package static let minimumDragDistance: CGFloat = 6.0
    private static let keyboardNavigationKeyCodes: Set<UInt16> = [115, 119, 123, 124, 125, 126]

    package static func isKeyboardSelectionNavigationKey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifierFlags.contains(.shift)
            && !modifierFlags.contains(.control)
            && keyboardNavigationKeyCodes.contains(keyCode)
    }

    package struct Sample: Equatable, Sendable {
        package let mouseDownPoint: CGPoint
        package let mouseUpPoint: CGPoint
        package let clickCount: Int
        package let modifierFlags: NSEvent.ModifierFlags

        package init(
            mouseDownPoint: CGPoint,
            mouseUpPoint: CGPoint,
            clickCount: Int,
            modifierFlags: NSEvent.ModifierFlags = []
        ) {
            self.mouseDownPoint = mouseDownPoint
            self.mouseUpPoint = mouseUpPoint
            self.clickCount = clickCount
            self.modifierFlags = modifierFlags
        }

        package var dragDistance: CGFloat {
            hypot(mouseUpPoint.x - mouseDownPoint.x, mouseUpPoint.y - mouseDownPoint.y)
        }

        package var qualifies: Bool {
            dragDistance >= SelectionGestureEvaluator.minimumDragDistance
                || clickCount >= 2
                || modifierFlags.contains(.shift)
        }
    }

    package private(set) var mouseDownPoint: CGPoint?
    package private(set) var mouseDownClickCount: Int = 0
    package private(set) var mouseDownModifierFlags: NSEvent.ModifierFlags = []

    package init() {}

    package mutating func recordMouseDown(
        at point: CGPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        mouseDownPoint = point
        mouseDownClickCount = clickCount
        mouseDownModifierFlags = modifierFlags
    }

    package mutating func seedMouseDownIfNeeded(
        at point: CGPoint,
        clickCount: Int = 1,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        guard mouseDownPoint == nil else { return }
        recordMouseDown(at: point, clickCount: max(1, clickCount), modifierFlags: modifierFlags)
    }

    package mutating func reset() {
        mouseDownPoint = nil
        mouseDownClickCount = 0
        mouseDownModifierFlags = []
    }

    package mutating func evaluateMouseUp(
        at point: CGPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags = []
    ) -> Sample {
        let start = mouseDownPoint ?? point
        let effectiveClicks = max(mouseDownClickCount, clickCount)
        let effectiveModifiers = mouseDownModifierFlags.union(modifierFlags)
        reset()
        return Sample(
            mouseDownPoint: start,
            mouseUpPoint: point,
            clickCount: effectiveClicks,
            modifierFlags: effectiveModifiers
        )
    }
}

package enum SelectionPopupLayout {
    package enum VerticalPlacement: Equatable, Sendable {
        case above
        case below
    }

    package static func primaryScreenHeight(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 900
    }

    package static func quartzPoint(fromAppKit point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    package static func appKitRect(fromQuartz quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: quartzRect.origin.x,
            y: primaryScreenHeight - quartzRect.maxY,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }

    package static func panelOrigin(
        panelSize: CGSize,
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        visibleFrame: CGRect,
        verticalPlacement: VerticalPlacement = .above
    ) -> CGPoint {
        let anchorMidX = selectionRect?.midX ?? releasePoint.x
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - 8)
        let x = min(max(anchorMidX - panelSize.width / 2, minX), maxX)

        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - 8)
        let rawY: CGFloat
        switch verticalPlacement {
        case .above:
            let preferredY = selectionRect.map { $0.maxY + 8 } ?? (releasePoint.y + 12)
            if preferredY + panelSize.height > visibleFrame.maxY - 8 {
                rawY = (selectionRect?.minY ?? releasePoint.y) - panelSize.height - 10
            } else {
                rawY = preferredY
            }
        case .below:
            let preferredY = selectionRect.map { $0.minY - panelSize.height - 8 } ?? (releasePoint.y - panelSize.height - 12)
            if preferredY < visibleFrame.minY + 8 {
                rawY = (selectionRect?.maxY ?? releasePoint.y) + 10
            } else {
                rawY = preferredY
            }
        }
        let y = min(max(rawY, minY), maxY)
        return CGPoint(x: round(x), y: round(y))
    }

    package static func popoverOrigin(
        popoverSize: CGSize,
        capsuleInteractiveFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGPoint {
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - popoverSize.width - 8)
        let alignedX = capsuleInteractiveFrame.maxX - popoverSize.width
        let x = min(max(alignedX, minX), maxX)

        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - popoverSize.height - 8)
        let gap = SelectionPopupStyleMetrics.placePopoverGap
        let belowY = capsuleInteractiveFrame.minY - popoverSize.height - gap
        let rawY: CGFloat = if belowY >= minY {
            belowY
        } else {
            capsuleInteractiveFrame.maxY + gap
        }
        let y = min(max(rawY, minY), maxY)
        return CGPoint(x: round(x), y: round(y))
    }

    package static func preferredVisibleFrame(
        selectionRect: CGRect?,
        releasePoint: CGPoint,
        screens: [(frame: CGRect, visibleFrame: CGRect)],
        mainVisibleFrame: CGRect?
    ) -> CGRect {
        let matched = (selectionRect.flatMap { rect in screens.first(where: { $0.frame.intersects(rect) })?.visibleFrame })
            ?? (releasePoint != .zero ? screens.first(where: { $0.frame.contains(releasePoint) })?.visibleFrame : nil)
            ?? mainVisibleFrame
            ?? screens.first?.visibleFrame
        return matched ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

package enum SelectionPopupPhase: Equatable, Sendable {
    case hidden
    case ready(shortcutHint: String?)
    case saving
    case saved(offline: Bool)

    package var isInteractive: Bool {
        if case .ready = self { return true }
        return false
    }

    package func labelText(in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            switch self {
            case .hidden: return ""
            case .ready: return "暂存"
            case .saving: return "暂存中…"
            case .saved(let offline): return offline ? "待同步" : "已同步"
            }
        case .en:
            switch self {
            case .hidden: return ""
            case .ready: return "Stash"
            case .saving: return "Stashing…"
            case .saved(let offline): return offline ? "Pending Sync" : "Synced"
            }
        }
    }

    package var labelText: String {
        labelText(in: .zhHans)
    }

    package struct CaptureResolution: Equatable, Sendable {
        package let nextPhase: SelectionPopupPhase
        package let shouldPresentErrorHUD: Bool
    }

    package static func resolveCaptureOutcome(_ outcome: SelectionCaptureOutcome) -> CaptureResolution {
        switch outcome {
        case .saved:
            CaptureResolution(nextPhase: .saved(offline: false), shouldPresentErrorHUD: false)
        case .queuedOffline:
            CaptureResolution(nextPhase: .saved(offline: true), shouldPresentErrorHUD: false)
        case .ignoredBusy:
            CaptureResolution(nextPhase: .saving, shouldPresentErrorHUD: false)
        case .failed(.emptySelection):
            CaptureResolution(nextPhase: .hidden, shouldPresentErrorHUD: false)
        case .failed:
            CaptureResolution(nextPhase: .hidden, shouldPresentErrorHUD: true)
        }
    }
}
