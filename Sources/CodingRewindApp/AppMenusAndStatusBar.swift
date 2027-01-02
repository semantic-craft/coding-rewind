// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import KeyboardShortcuts

public enum AppCommand: Equatable, Sendable {
    case toggleHUD
    case presentHUDAndFocus
    case openLibraryWindow
    case captureSelection
    case captureSelectionHotkey
    case quickCapture
    case launchConversation
    case copyDraftAndWakeHost
    case sendConversationDraft
    case refreshHotStream
    case openMemosWeb
    case installOrRepairPlugin
    case uninstallAntigravityPlugin
    case refreshAntigravityDiagnostics
    case installOrRepairDSHPlugin
    case requestAccessibility
    case resetAccessibility
    case openSettings
    case openSettingsPage(SettingsPage)
    case checkForUpdates
    case selectRecentCard(String)
    case showAbout
    case quit
}

@MainActor
private final class CommandActionBox: NSObject {
    let command: AppCommand
    let handler: @MainActor (AppCommand) -> Void

    init(command: AppCommand, handler: @escaping @MainActor (AppCommand) -> Void) {
        self.command = command
        self.handler = handler
    }

    @objc func invoke(_ sender: Any?) {
        handler(command)
    }
}

@MainActor
private func makeCommandMenuItem(
    title: String,
    command: AppCommand,
    keyEquivalent: String = "",
    modifiers: NSEvent.ModifierFlags = [.command],
    state: NSControl.StateValue = .off,
    isEnabled: Bool = true,
    handler: @escaping @MainActor (AppCommand) -> Void
) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: keyEquivalent)
    if !keyEquivalent.isEmpty {
        item.keyEquivalentModifierMask = modifiers
    }
    item.state = state
    item.isEnabled = isEnabled
    if isEnabled {
        let box = CommandActionBox(command: command, handler: handler)
        item.target = box
        item.action = #selector(CommandActionBox.invoke(_:))
        item.representedObject = box
    }
    return item
}

@MainActor
public enum MainMenuBuilder {
    public static func buildMainMenu(
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onCommand: @escaping @MainActor (AppCommand) -> Void
    ) -> NSMenu {
        shortcuts.resetBoundMenuItems()
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem(title: "Coding Rewind", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Coding Rewind")
        appMenu.addItem(makeCommandMenuItem(title: AppStrings.aboutApp(in: language), command: .showAbout, handler: onCommand))
        appMenu.addItem(makeCommandMenuItem(title: AppStrings.checkForUpdatesMenu(in: language), command: .checkForUpdates, handler: onCommand))
        appMenu.addItem(.separator())
        appMenu.addItem(makeCommandMenuItem(title: AppStrings.settingsEllipsis(in: language), command: .openSettings, keyEquivalent: ",", handler: onCommand))
        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(title: AppStrings.hideApp(in: language), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hideItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(title: AppStrings.hideOthers(in: language), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(title: AppStrings.showAll(in: language), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(showAllItem)

        appMenu.addItem(.separator())
        appMenu.addItem(makeCommandMenuItem(title: AppStrings.quitApp(in: language), command: .quit, keyEquivalent: "q", handler: onCommand))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let actionsTitle = AppStrings.actionsMenuTitle(in: language)
        let actionsMenuItem = NSMenuItem(title: actionsTitle, action: nil, keyEquivalent: "")
        let actionsMenu = NSMenu(title: actionsTitle)
        let toggleItem = makeCommandMenuItem(title: ShortcutAction.toggleHUD.title(in: language), command: .toggleHUD, handler: onCommand)
        shortcuts.bindMenuItem(toggleItem, to: .toggleHUD)
        actionsMenu.addItem(toggleItem)
        let captureItem = makeCommandMenuItem(title: ShortcutAction.captureSelection.title(in: language), command: .captureSelection, handler: onCommand)
        shortcuts.bindMenuItem(captureItem, to: .captureSelection)
        actionsMenu.addItem(captureItem)
        actionsMenu.addItem(makeCommandMenuItem(
            title: QuickCapturePanel.menuTitle(in: language),
            command: .quickCapture,
            keyEquivalent: "n",
            handler: onCommand
        ))
        actionsMenu.addItem(
            makeCommandMenuItem(
                title: AppStrings.startChat(in: language),
                command: .launchConversation,
                keyEquivalent: "\r",
                modifiers: [.command],
                handler: onCommand
            )
        )
        actionsMenu.addItem(
            makeCommandMenuItem(
                title: AppStrings.syncNow(in: language),
                command: .refreshHotStream,
                keyEquivalent: "r",
                modifiers: [.command],
                handler: onCommand
            )
        )
        actionsMenu.addItem(.separator())
        actionsMenu.addItem(makeCommandMenuItem(title: AppStrings.openMemosWeb(withArrow: false, in: language), command: .openMemosWeb, handler: onCommand))
        actionsMenuItem.submenu = actionsMenu
        mainMenu.addItem(actionsMenuItem)

        let editTitle = AppStrings.editMenuTitle(in: language)
        let editMenuItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: editTitle)
        let undoItem = NSMenuItem(title: AppStrings.undo(in: language), action: Selector(("undo:")), keyEquivalent: "z")
        undoItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(undoItem)

        let redoItem = NSMenuItem(title: AppStrings.redo(in: language), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)

        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: AppStrings.cut(in: language), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: AppStrings.copy(in: language), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: AppStrings.paste(in: language), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: AppStrings.selectAll(in: language), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowTitle = AppStrings.windowMenuTitle(in: language)
        let windowMenuItem = NSMenuItem(title: windowTitle, action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: windowTitle)
        windowMenu.addItem(NSMenuItem(title: AppStrings.closeWindow(in: language), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(
            makeCommandMenuItem(
                title: AppStrings.openLibraryMenu(in: language),
                command: .openLibraryWindow,
                keyEquivalent: "0",
                modifiers: [.command],
                handler: onCommand
            )
        )
        windowMenu.addItem(
            makeCommandMenuItem(
                title: AppStrings.bringHUDToFront(in: language),
                command: .presentHUDAndFocus,
                keyEquivalent: "k",
                modifiers: [.command],
                handler: onCommand
            )
        )
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        return mainMenu
    }
}

@MainActor
public final class StatusItemIcon {
    public static let pointSize = NSSize(width: 18, height: 18)
    private static var cachedBaseTemplateImage: NSImage?

    public static func makeImage(
        pendingOutboxCount: Int,
        appearance: NSAppearance? = nil,
        bundle: Bundle = .main
    ) -> NSImage {
        let baseTemplate = loadBaseTemplateImage(bundle: bundle)
        guard pendingOutboxCount > 0 else {
            return baseTemplate
        }

        let effective = appearance ?? NSApplication.shared.effectiveAppearance
        let isDark = effective.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fgColor = isDark
            ? CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
            : CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.88)
        let amberColor = CGColor(srgbRed: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)

        let badged = NSImage(size: pointSize)
        for scale in [1, 2] {
            let px = 18 * scale
            guard let ctx = makeBitmapContext(pixelsWide: px, pixelsHigh: px) else { continue }
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

            var proposedRect = NSRect(origin: .zero, size: pointSize)
            if let baseCG = baseTemplate.cgImage(forProposedRect: &proposedRect, context: nil, hints: [.ctm: AffineTransform(scale: CGFloat(scale))]) {
                ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: 18, height: 18))
            } else {
                drawVectorGlyph(in: ctx, strokeColor: .black)
            }

            ctx.setBlendMode(.sourceIn)
            ctx.setFillColor(fgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 18, height: 18))

            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: CGRect(x: 11.6, y: 11.6, width: 6.8, height: 6.8))

            ctx.setBlendMode(.normal)
            ctx.setFillColor(amberColor)
            ctx.fillEllipse(in: CGRect(x: 12.5, y: 12.5, width: 5.0, height: 5.0))

            if let cgImage = ctx.makeImage() {
                let rep = NSBitmapImageRep(cgImage: cgImage)
                rep.size = pointSize
                badged.addRepresentation(rep)
            }
        }
        badged.isTemplate = false
        return badged
    }

    public static func loadBaseTemplateImage(bundle: Bundle = .main) -> NSImage {
        if bundle == .main, let cached = cachedBaseTemplateImage {
            return cached
        }
        let image: NSImage
        if let url1x = bundle.url(forResource: "MenuBarIcon", withExtension: "png"),
           let data1x = try? Data(contentsOf: url1x),
           let rep1x = NSBitmapImageRep(data: data1x) {
            rep1x.size = pointSize
            let loaded = NSImage(size: pointSize)
            loaded.addRepresentation(rep1x)
            if let url2x = bundle.url(forResource: "MenuBarIcon@2x", withExtension: "png"),
               let data2x = try? Data(contentsOf: url2x),
               let rep2x = NSBitmapImageRep(data: data2x) {
                rep2x.size = pointSize
                loaded.addRepresentation(rep2x)
            }
            loaded.isTemplate = true
            image = loaded
        } else {
            image = renderFallbackTemplateImage()
        }
        if bundle == .main {
            cachedBaseTemplateImage = image
        }
        return image
    }

    public static func renderFallbackTemplateImage() -> NSImage {
        let image = NSImage(size: pointSize)
        for scale in [1, 2] {
            let px = 18 * scale
            guard let ctx = makeBitmapContext(pixelsWide: px, pixelsHigh: px) else { continue }
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            drawVectorGlyph(in: ctx, strokeColor: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            if let cgImage = ctx.makeImage() {
                let rep = NSBitmapImageRep(cgImage: cgImage)
                rep.size = pointSize
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = true
        return image
    }

    private static func makeBitmapContext(pixelsWide: Int, pixelsHigh: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(
            data: nil,
            width: pixelsWide,
            height: pixelsHigh,
            bitsPerComponent: 8,
            bytesPerRow: pixelsWide * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static func drawVectorGlyph(in ctx: CGContext, strokeColor: CGColor) {
        let card = CGMutablePath()
        card.move(to: CGPoint(x: 4.0, y: 2.5))
        card.addQuadCurve(to: CGPoint(x: 2.5, y: 4.0), control: CGPoint(x: 2.5, y: 2.5))
        card.addLine(to: CGPoint(x: 2.5, y: 13.0))
        card.addQuadCurve(to: CGPoint(x: 4.0, y: 14.5), control: CGPoint(x: 2.5, y: 14.5))
        card.addLine(to: CGPoint(x: 12.1, y: 14.5))
        card.addLine(to: CGPoint(x: 15.5, y: 11.1))
        card.addLine(to: CGPoint(x: 15.5, y: 4.0))
        card.addQuadCurve(to: CGPoint(x: 14.0, y: 2.5), control: CGPoint(x: 15.5, y: 2.5))
        card.closeSubpath()
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(1.35)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(card)
        ctx.strokePath()

        ctx.move(to: CGPoint(x: 12.1, y: 14.5))
        ctx.addLine(to: CGPoint(x: 12.1, y: 11.1))
        ctx.addLine(to: CGPoint(x: 15.5, y: 11.1))
        ctx.strokePath()

        ctx.move(to: CGPoint(x: 5.1, y: 8.8))
        ctx.addLine(to: CGPoint(x: 12.2, y: 8.8))
        ctx.move(to: CGPoint(x: 5.1, y: 6.0))
        ctx.addLine(to: CGPoint(x: 9.4, y: 6.0))
        ctx.strokePath()
    }
}

@MainActor
public final class StatusItemController: NSObject, NSMenuDelegate {
    public let statusItem: NSStatusItem
    public let menu: NSMenu

    private struct IconRenderKey: Equatable {
        let hasPendingOutbox: Bool
        let isDark: Bool
    }

    private let shortcuts: AppShortcuts
    private let snapshotProvider: @MainActor () -> MenuStatusSnapshot
    private let onCommand: @MainActor (AppCommand) -> Void
    private var appearanceObservation: NSKeyValueObservation?
    private var isPoppingUpMenu = false
    private var lastIconRenderKey: IconRenderKey?
    private var tray: StatusTextTray?

    public init(
        shortcuts: AppShortcuts,
        snapshotProvider: @escaping @MainActor () -> MenuStatusSnapshot,
        onCommand: @escaping @MainActor (AppCommand) -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: 28)
        self.menu = NSMenu(title: "Coding Rewind")
        self.shortcuts = shortcuts
        self.snapshotProvider = snapshotProvider
        self.onCommand = onCommand
        super.init()

        menu.autoenablesItems = false
        menu.delegate = self

        if let button = statusItem.button {
            button.setAccessibilityLabel("Coding Rewind")
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refreshIcon()
                }
            }
        }
        refreshIcon()
    }

    public var anchorFrame: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let rectInWindow = button.convert(button.bounds, to: nil)
        let rectOnScreen = window.convertToScreen(rectInWindow)
        return rectOnScreen.width > 0 && rectOnScreen.height > 0 ? rectOnScreen : window.frame
    }

    public func refreshIcon() {
        let snapshot = snapshotProvider()
        applyIcon(for: snapshot)
        tray?.update(snapshot)
    }

    func installTextTray(coordinator: AppCoordinator, appearance: AppAppearancePreferences) {
        statusItem.button?.setAccessibilityExpanded(false)
        tray = StatusTextTray(
            coordinator: coordinator,
            appearance: appearance,
            onCommand: onCommand,
            onMore: { [weak self] in
                guard let self, let button = self.statusItem.button else { return }
                self.popUpMenu(from: button)
            },
            onSaved: { [weak self] in self?.refreshIcon() },
            onOpenChange: { [weak self] isOpen in
                guard let self else { return }
                self.statusItem.button?.setAccessibilityExpanded(isOpen)
                if isOpen {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.statusItem.button?.highlight(self.tray?.isVisible == true)
                    }
                } else {
                    self.statusItem.button?.highlight(false)
                }
            },
            currentAnchorRect: { [weak self] in self?.anchorFrame }
        )
    }

    private func showTray(triggeredByPointer: Bool) {
        guard let tray, !tray.isVisible else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let fallbackMenuBarHeight = StatusTrayDisplayGeometry.defaultMenuBarHeight(screens: screens)
        let displays = screens.map {
            StatusTrayDisplayGeometry(screen: $0, fallbackMenuBarHeight: fallbackMenuBarHeight)
        }
        let buttonScreen = statusItem.button?.window?.screen
        let buttonDisplayIndex = buttonScreen.flatMap { screen in
            screens.firstIndex { $0 === screen }
        }
        guard let anchorContext = StatusTrayAnchorResolver.resolve(
            buttonScreenRect: anchorFrame,
            buttonDisplayIndex: buttonDisplayIndex,
            displays: displays,
            mouseLocation: NSEvent.mouseLocation,
            triggeredByPointer: triggeredByPointer
        ) else { return }
        tray.show(anchorContext: anchorContext, snapshot: snapshotProvider())
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        guard !isPoppingUpMenu else { return }
        let event = NSApplication.shared.currentEvent
        let isRightClick = event?.type == .rightMouseDown
            || event?.type == .rightMouseUp
            || (event?.type == .leftMouseDown && event?.modifierFlags.contains(.control) == true)
        let isOptionClick = event?.modifierFlags.contains(.option) == true
        let triggeredByPointer = event?.type == .leftMouseDown || event?.type == .leftMouseUp

        if isRightClick || isOptionClick {
            tray?.requestDismiss(reason: .programmatic)
            onCommand(.toggleHUD)
        } else if let tray {
            if tray.isVisible {
                tray.requestDismiss(reason: .triggerPress)
            } else {
                showTray(triggeredByPointer: triggeredByPointer)
            }
        } else {
            popUpMenu(from: sender)
        }
    }

    private func popUpMenu(from sender: NSStatusBarButton) {
        isPoppingUpMenu = true
        defer {
            statusItem.menu = nil
            isPoppingUpMenu = false
        }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        let snapshot = snapshotProvider()
        let lang = snapshot.language
        let isMemosConfigured: Bool = {
            if case .configured = snapshot.connection { return true }
            return false
        }()
        applyIcon(for: snapshot)
        menu.removeAllItems()

        let titleItem = NSMenuItem(title: snapshot.headerTitle, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        titleItem.attributedTitle = NSAttributedString(
            string: snapshot.headerTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
        )
        menu.addItem(titleItem)

        let subtitleItem = NSMenuItem(title: snapshot.headerSubtitle, action: nil, keyEquivalent: "")
        subtitleItem.isEnabled = false
        subtitleItem.attributedTitle = NSAttributedString(
            string: snapshot.headerSubtitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        menu.addItem(subtitleItem)

        menu.addItem(.separator())

        let toggleItem = makeCommandMenuItem(title: snapshot.toggleHUDTitle, command: .toggleHUD, handler: onCommand)
        shortcuts.applyMenuShortcut(to: toggleItem, for: .toggleHUD)
        menu.addItem(toggleItem)
        menu.addItem(
            makeCommandMenuItem(
                title: AppStrings.openLibraryMenu(in: lang),
                command: .openLibraryWindow,
                keyEquivalent: "0",
                modifiers: [.command],
                handler: onCommand
            )
        )
        let captureItem = makeCommandMenuItem(
            title: ShortcutAction.captureSelection.title(in: lang),
            command: .captureSelection,
            handler: onCommand
        )
        shortcuts.applyMenuShortcut(to: captureItem, for: .captureSelection)
        menu.addItem(captureItem)
        let quickCaptureItem = makeCommandMenuItem(
            title: QuickCapturePanel.menuTitle(in: lang),
            command: .quickCapture,
            handler: onCommand
        )
        shortcuts.applyMenuShortcut(to: quickCaptureItem, for: .quickCapture)
        menu.addItem(quickCaptureItem)

        if tray?.showsRecentClips != false, !snapshot.recentCards.isEmpty {
            let recentTitle = AppStrings.recentClips(in: lang)
            let recentRoot = NSMenuItem(title: recentTitle, action: nil, keyEquivalent: "")
            let recentMenu = NSMenu(title: recentTitle)
            recentMenu.autoenablesItems = false
            for card in snapshot.recentCards.prefix(5) {
                recentMenu.addItem(
                    makeCommandMenuItem(
                        title: "\(card.titlePreview) · #\(card.sourcePlatform)",
                        command: .selectRecentCard(card.id),
                        state: card.isChecked ? .on : .off,
                        handler: onCommand
                    )
                )
            }
            recentRoot.submenu = recentMenu
            menu.addItem(recentRoot)
        }

        if isMemosConfigured {
            menu.addItem(
                makeCommandMenuItem(
                    title: AppStrings.syncNow(in: lang),
                    command: .refreshHotStream,
                    keyEquivalent: "r",
                    modifiers: [.command],
                    handler: onCommand
                )
            )
        }

        menu.addItem(.separator())

        if isMemosConfigured {
            menu.addItem(
                makeCommandMenuItem(
                    title: AppStrings.openMemosWeb(withArrow: true, in: lang),
                    command: .openMemosWeb,
                    handler: onCommand
                )
            )
        }
        if let attentionTitle = snapshot.attentionTitle {
            menu.addItem(
                makeCommandMenuItem(
                    title: attentionTitle,
                    command: .openSettingsPage(.integrations),
                    handler: onCommand
                )
            )
        }
        menu.addItem(
            makeCommandMenuItem(
                title: AppStrings.settingsEllipsis(in: lang),
                command: .openSettings,
                keyEquivalent: ",",
                modifiers: [.command],
                handler: onCommand
            )
        )

        menu.addItem(.separator())
        menu.addItem(
            makeCommandMenuItem(
                title: AppStrings.quitApp(in: lang),
                command: .quit,
                keyEquivalent: "q",
                modifiers: [.command],
                handler: onCommand
            )
        )
    }

    public func menuDidClose(_ menu: NSMenu) {
        statusItem.menu = nil
    }

    private func applyIcon(for snapshot: MenuStatusSnapshot) {
        let isOnline: Bool = {
            if case .configured = snapshot.connection { return true }
            return false
        }()
        let semanticValue = AXID.SemanticValue.statusBar(
            pendingCount: snapshot.pendingOutboxCount,
            online: isOnline
        )
        if statusItem.button?.accessibilityValue() as? String != semanticValue {
            statusItem.button?.setAccessibilityValue(semanticValue)
        }
        if statusItem.button?.cell?.accessibilityValue() as? String != semanticValue {
            statusItem.button?.cell?.setAccessibilityValue(semanticValue)
        }
        let effective = statusItem.button?.effectiveAppearance ?? NSApplication.shared.effectiveAppearance
        let isDark = effective.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let key = IconRenderKey(hasPendingOutbox: snapshot.pendingOutboxCount > 0, isDark: isDark)
        if key == lastIconRenderKey && statusItem.button?.image != nil {
            return
        }
        lastIconRenderKey = key
        statusItem.button?.image = StatusItemIcon.makeImage(
            pendingOutboxCount: snapshot.pendingOutboxCount,
            appearance: effective
        )
        statusItem.button?.imagePosition = .imageOnly
    }
}

private final class SettingsWindow: NSWindow {
    override func order(_ place: OrderingMode, relativeTo otherWin: Int) {
        if let root = contentView as? SettingsRootView {
            if place == .out { root.stopObserving() } else { root.resumeObserving() }
        }
        super.order(place, relativeTo: otherWin)
    }
}

@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let makeRoot: () -> SettingsRootView
    private let coordinator: AppCoordinator
    private let loginItemController: LoginItemController?
    private let permissionState: AccessibilityPermissionState
    public let connectionDraft: SettingsConnectionDraft
    public let navigationModel: SettingsNavigationModel
    private let permissionPollInterval: Duration
    private let waitForPoll: (@MainActor (Duration) async throws -> Void)?
    private var permissionPollTask: Task<Void, Never>?
    private var hasCenteredOnce = false

    public init(
        coordinator: AppCoordinator,
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        loginItemController: LoginItemController? = nil,
        updater: AppUpdater? = nil,
        permissionState: AccessibilityPermissionState = AccessibilityPermissionState(),
        connectionDraft: SettingsConnectionDraft? = nil,
        navigationModel: SettingsNavigationModel = SettingsNavigationModel(),
        permissionPollInterval: Duration = .seconds(1),
        waitForPoll: (@MainActor (Duration) async throws -> Void)? = nil,
        onCommand: @escaping @MainActor (AppCommand) -> Void
    ) {
        let draft = connectionDraft ?? SettingsConnectionDraft(memosURL: coordinator.connectionSettings.memosURL)
        self.coordinator = coordinator
        self.loginItemController = loginItemController
        self.permissionState = permissionState
        self.connectionDraft = draft
        self.navigationModel = navigationModel
        self.permissionPollInterval = permissionPollInterval
        self.waitForPoll = waitForPoll

        let window = SettingsWindow(
            contentRect: NSRect(origin: .zero, size: SettingsLayout.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = AppStrings.settingsWindowTitle(in: appearance.effectiveLanguage)
        window.isReleasedWhenClosed = false
        makeRoot = { [weak window] in
            SettingsRootView(
                coordinator: coordinator,
                appearance: appearance,
                shortcuts: shortcuts,
                loginItemController: loginItemController,
                updater: updater,
                permissionState: permissionState,
                connectionDraft: draft,
                navigationModel: navigationModel,
                onCommand: onCommand,
                onClose: { [weak window] in window?.close() }
            )
        }
        window.setContentSize(SettingsLayout.contentSize)
        super.init(window: window)
        window.delegate = self
        if ViewObservation.keepObservingOffscreen { window.contentView = makeRoot() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func updateLanguage(_ language: AppLanguage) {
        window?.title = AppStrings.settingsWindowTitle(in: language)
        connectionDraft.updateLanguage(language)
    }

    public func show(page: SettingsPage? = nil) {
        let wasClosed = (window?.isVisible != true)
        if let page {
            navigationModel.selectedPage = page
        }
        coordinator.refreshAllSettingsState()
        loginItemController?.refresh()
        permissionState.refresh()
        if wasClosed {
            connectionDraft.reset(memosURL: coordinator.connectionSettings.memosURL)
        }
        if let window, !(window.contentView is SettingsRootView) {
            window.contentView = makeRoot()
        }
        if !hasCenteredOnce {
            window?.center()
            hasCenteredOnce = true
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        startPermissionPolling()
    }

    private func startPermissionPolling() {
        permissionPollTask?.cancel()
        permissionPollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled && self.window?.isVisible == true {
                if let waitForPoll = self.waitForPoll {
                    try? await waitForPoll(self.permissionPollInterval)
                } else {
                    try? await Task.sleep(for: self.permissionPollInterval)
                }
                guard !Task.isCancelled && self.window?.isVisible == true else { break }
                self.permissionState.refresh()
                self.loginItemController?.refresh()
            }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        permissionPollTask?.cancel()
        permissionPollTask = nil
        guard !ViewObservation.keepObservingOffscreen, let window else { return }
        (window.contentView as? SettingsRootView)?.stopObserving()
        window.makeFirstResponder(nil)
        window.contentView = NSView()
    }

    public func refreshPermissions() {
        permissionState.refresh()
        loginItemController?.refresh()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        coordinator.refreshAllSettingsState()
        permissionState.refresh()
        loginItemController?.refresh()
    }
}
