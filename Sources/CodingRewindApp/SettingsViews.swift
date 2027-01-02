// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import KeyboardShortcuts
import Observation

@MainActor
@Observable
public final class AccessibilityPermissionState {
    public private(set) var isTrusted: Bool
    private let checkTrusted: @MainActor () -> Bool

    public init(checkTrusted: (@MainActor () -> Bool)? = nil) {
        let check = checkTrusted ?? { AXSupport.isTrusted(prompt: false) }
        self.checkTrusted = check
        self.isTrusted = check()
    }

    public func refresh() {
        isTrusted = checkTrusted()
    }
}

@MainActor
@Observable
public final class SettingsConnectionDraft {
    private enum SaveOutcome {
        case checked(ConnectionCheckOutcome)
        case rewindError(RewindError)
        case otherError(String)

        var isError: Bool {
            switch self {
            case .checked(.failed), .rewindError, .otherError:
                return true
            case .checked:
                return false
            }
        }

        func message(in language: AppLanguage) -> String {
            switch self {
            case .checked(let outcome):
                return AppStrings.connectionCheckMessage(outcome, in: language)
            case .rewindError(let rewindError):
                return rewindError.localizedDescription(in: language)
            case .otherError(let detail):
                return detail
            }
        }
    }

    public var urlDraft: String
    public var tokenDraft: String = ""
    public private(set) var saveMessage: String?
    public private(set) var saveFailed = false
    public private(set) var isVerifying = false
    private var lastOutcome: SaveOutcome?

    public init(memosURL: String) {
        self.urlDraft = memosURL
    }

    public func reset(memosURL: String) {
        urlDraft = memosURL
        tokenDraft = ""
        lastOutcome = nil
        saveMessage = nil
        saveFailed = false
    }

    enum Edit {
        case server(String)
        case token(String)
    }

    func edit(_ change: Edit) {
        switch change {
        case .server(let value): urlDraft = value
        case .token(let value): tokenDraft = value
        }
    }

    public var consoleURL: URL? {
        StoragePaths.normalizedMemosBaseURL(from: urlDraft)
    }

    public func save(using coordinator: AppCoordinator) async {
        guard !isVerifying else { return }
        isVerifying = true
        saveMessage = nil
        saveFailed = false
        defer { isVerifying = false }
        let outcome: SaveOutcome
        do {
            let checked = try await coordinator.saveAndVerifyConnection(memosURL: urlDraft, token: tokenDraft)
            urlDraft = coordinator.connectionSettings.memosURL
            tokenDraft = ""
            outcome = .checked(checked)
        } catch {
            if let rewindError = error as? RewindError {
                outcome = .rewindError(rewindError)
            } else {
                outcome = .otherError(error.localizedDescription)
            }
        }
        lastOutcome = outcome
        saveFailed = outcome.isError
        saveMessage = outcome.message(in: coordinator.language)
    }

    public func updateLanguage(_ language: AppLanguage) {
        guard let lastOutcome else { return }
        saveFailed = lastOutcome.isError
        saveMessage = lastOutcome.message(in: language)
    }
}

public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case general
    case capture
    case menuBar
    case keyboard
    case connection
    case agents
    case integrations
    case about

    public var id: Self { self }

    public func title(in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            switch self {
            case .general: return "通用"
            case .capture: return "采集"
            case .menuBar: return "菜单栏"
            case .agents: return "AI 接入"
            case .connection: return "云端同步"
            case .keyboard: return "快捷键"
            case .integrations: return "插件与权限"
            case .about: return "关于"
            }
        case .en:
            switch self {
            case .general: return "General"
            case .capture: return "Capture"
            case .menuBar: return "Menu Bar"
            case .agents: return "AI Access"
            case .connection: return "Cloud Sync"
            case .keyboard: return "Shortcuts"
            case .integrations: return "Integrations"
            case .about: return "About"
            }
        }
    }

    public var title: String {
        title(in: .zhHans)
    }

    public var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .capture: "tray.and.arrow.down"
        case .menuBar: "menubar.rectangle"
        case .connection: "network"
        case .agents: "terminal"
        case .keyboard: "keyboard"
        case .integrations: "puzzlepiece.extension"
        case .about: "info.circle"
        }
    }
}

@MainActor
@Observable
public final class SettingsNavigationModel {
    public var selectedPage: SettingsPage

    public init(selectedPage: SettingsPage = .general) {
        self.selectedPage = selectedPage
    }
}

enum SettingsLayout {
    static let contentSize = NSSize(width: 800, height: 560)
    static let sidebarWidth: CGFloat = 176
}

@MainActor
public final class SettingsRootView: NSView, NSTextFieldDelegate {
    public var coordinator: AppCoordinator
    public let preferences: AppAppearancePreferences
    public var shortcuts: AppShortcuts
    public var loginItemController: LoginItemController?
    public var updater: AppUpdater?
    public var permissionState: AccessibilityPermissionState
    public var connectionDraft: SettingsConnectionDraft
    public var navigationModel: SettingsNavigationModel
    public var onCopyText: (@MainActor (String) -> Void)?
    public let onCommand: @MainActor (AppCommand) -> Void
    public let onClose: @MainActor () -> Void
    private let waitForCopyFeedback: (@MainActor (Duration) async throws -> Void)?
    private var didCopyMCPConfig = false { didSet { observation.refresh() } }
    private var copyFeedbackResetTask: Task<Void, Never>?
    private var didCopyCDPLaunchCommand = false { didSet { observation.refresh() } }
    private var cdpCopyFeedbackResetTask: Task<Void, Never>?

    public init(
        coordinator: AppCoordinator,
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        loginItemController: LoginItemController? = nil,
        updater: AppUpdater? = nil,
        permissionState: AccessibilityPermissionState = AccessibilityPermissionState(),
        connectionDraft: SettingsConnectionDraft? = nil,
        navigationModel: SettingsNavigationModel = SettingsNavigationModel(),
        onCopyText: (@MainActor (String) -> Void)? = nil,
        waitForCopyFeedback: (@MainActor (Duration) async throws -> Void)? = nil,
        onCommand: @escaping @MainActor (AppCommand) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.coordinator = coordinator
        self.preferences = appearance
        self.shortcuts = shortcuts
        self.loginItemController = loginItemController
        self.updater = updater
        self.permissionState = permissionState
        self.connectionDraft = connectionDraft ?? SettingsConnectionDraft(memosURL: coordinator.connectionSettings.memosURL)
        self.navigationModel = navigationModel
        self.onCopyText = onCopyText
        self.waitForCopyFeedback = waitForCopyFeedback
        self.onCommand = onCommand
        self.onClose = onClose
        super.init(frame: NSRect(origin: .zero, size: SettingsLayout.contentSize))
        token.delegate = self
        let sidebar = NSVisualEffectView.backdrop(NSScrollView.scrolling(navigation.padded(12)), material: .sidebar)
        sidebar.sized(width: SettingsLayout.sidebarWidth)
        let detail = NSStackView.column([titleLabel.padded(16), scroll], spacing: 0)
        pin(NSStackView.panes([sidebar, detail], spacing: 0))
        observation.start()
    }

    func stopObserving() {
        observation.stop()
        copyFeedbackResetTask?.cancel()
        copyFeedbackResetTask = nil
        cdpCopyFeedbackResetTask?.cancel()
        cdpCopyFeedbackResetTask = nil
    }

    func resumeObserving() { observation.start() }

    private var lang: AppLanguage {
        preferences.effectiveLanguage
    }

    private func copyMCPConfiguration() {
        let json = coordinator.mcpClientConfigurationJSON()
        if let onCopyText {
            onCopyText(json)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(json, forType: .string)
        }
        didCopyMCPConfig = true
        copyFeedbackResetTask?.cancel()
        copyFeedbackResetTask = Task { @MainActor [weak self, waitForCopyFeedback] in
            if let waitForCopyFeedback {
                try? await waitForCopyFeedback(.seconds(2))
            } else {
                try? await Task.sleep(for: .seconds(2))
            }
            guard !Task.isCancelled else { return }
            self?.didCopyMCPConfig = false
        }
    }

    private func copyCDPLaunchCommand() {
        let command = coordinator.antigravityDiagnostics?.manualLaunchCommand
            ?? AntigravityIntegration.manualCDPStartupCommand
        if let onCopyText {
            onCopyText(command)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(command, forType: .string)
        }
        didCopyCDPLaunchCommand = true
        cdpCopyFeedbackResetTask?.cancel()
        cdpCopyFeedbackResetTask = Task { @MainActor [weak self, waitForCopyFeedback] in
            if let waitForCopyFeedback {
                try? await waitForCopyFeedback(.seconds(2))
            } else {
                try? await Task.sleep(for: .seconds(2))
            }
            guard !Task.isCancelled else { return }
            self?.didCopyCDPLaunchCommand = false
        }
    }

    private typealias ID = AXID.Settings
    private let navigation = NSStackView.column(spacing: 4)
    private let content = NSStackView.column(spacing: 14)
    private let titleLabel = RewindUI.label("", size: 18, weight: .bold)
    private lazy var scroll = NSScrollView.scrolling(content.padded(18))
    private lazy var observation = ViewObservation { [weak self] in self?.render() }
    private var currentPage: SettingsPage?
    private let url = RewindField()
    private let token = NSSecureTextField()
    private let tags = RewindField()
    private var place: PlaceRef?
    private var includeContext = true
    private var enrichWithAI = true
    private var shortcutRows: [ShortcutAction: ShortcutRow] = [:]

    required init?(coder: NSCoder) { fatalError() }

    public override func cancelOperation(_ sender: Any?) { onClose() }

    private func text(_ zh: String, _ en: String) -> String { lang == .zhHans ? zh : en }

    private func render() {
        let page = navigationModel.selectedPage
        let changed = currentPage != page
        if changed {
            currentPage = page
            if page == .agents { coordinator.refreshCLIPathStatus() }
            if page == .integrations, coordinator.antigravityDiagnostics == nil { coordinator.refreshAntigravityDiagnostics() }
            if page == .capture {
                let saved = preferences.captureDefaults
                place = saved.defaultPlace
                includeContext = saved.includeContext
                enrichWithAI = saved.enrichWithAI
                tags.stringValue = saved.defaultTags.joined(separator: ", ")
                if coordinator.activePlaces.allSatisfy({ $0.ref.kind == .person }) {
                    Task { [coordinator] in await coordinator.refreshCapturePlaces() }
                }
            }
        }
        navigation.clearRows()
        navigation.setAccessibilityLabel(AppStrings.settingsCategoriesLabel(in: lang))
        for item in SettingsPage.allCases {
            if item == .connection || item == .about { navigation.appendRow(RewindUI.divider()) }
            let button = RewindButton(item.title(in: lang), id: ID.navigation(item), symbol: item.systemImage) {
                [navigationModel] in navigationModel.selectedPage = item
            }
            button.font = .systemFont(ofSize: 13, weight: item == page ? .semibold : .regular)
            button.alignment = .left
            button.setAccessibilitySelected(item == page)
            button.contentTintColor = item == page ? .controlAccentColor : .labelColor
            navigation.appendRow(button.sized(height: 32))
        }
        titleLabel.stringValue = page.title(in: lang)
        switch page {
        case .general: general()
        case .menuBar: menuBar()
        case .capture: capture()
        case .connection: connection()
        case .keyboard:
            content.display([heading(AppStrings.globalShortcutsSectionTitle(in: lang)), help(AppStrings.shortcutsDescription(in: lang))]
                + ShortcutAction.allCases.map(shortcut))
        case .agents: agents()
        case .integrations: integrations()
        case .about: about()
        }
        if changed { scroll.contentView.scroll(to: .zero) }
    }

    private func heading(_ title: String) -> NSView { RewindUI.label(title, size: 13, weight: .semibold) }
    private func help(_ title: String) -> NSTextField {
        RewindUI.label(title, size: 11.5, color: .secondaryLabelColor, lines: 0)
    }

    private func row(_ title: String, _ detail: String?, _ controls: NSView...) -> NSView {
        let labels = NSStackView.column([RewindUI.label(title, size: 12, weight: .medium, lines: 0)], spacing: 3)
        if let detail { labels.appendRow(help(detail)) }
        return NSStackView.row([labels, NSView.spring()] + controls, spacing: 8).surface(opacity: 0.03, inset: 10)
    }

    private func action(_ title: String, _ id: String, _ command: AppCommand) -> RewindButton {
        RewindButton(title, id: id, role: .secondary) { [onCommand] in onCommand(command) }
    }

    private func setting(_ title: String, _ detail: String?, _ id: String, _ value: Bool,
                         _ change: @escaping (Bool) -> Void) -> NSView {
        let toggle = SettingsSwitch()
        toggle.configure(title, id: id, value: value, change: change)
        return row(title, detail, toggle)
    }

    private func general() {
        let language = AppStrings.displayLanguageTitle(in: lang)
        let picker = RewindPicker(AppLanguagePreference.allCases, selected: preferences.languagePreference,
            id: ID.language, label: language, title: { AppStrings.languagePreferenceTitle($0, in: lang) },
            change: preferences.setLanguagePreference)
        var rows = [heading(AppStrings.languageSectionTitle(in: lang)),
                    row(language, AppStrings.displayLanguageHelp(in: lang), picker),
                    heading(text("启动与显示", "Startup & Visibility"))]
        if let loginItemController {
            let state = loginItemController.state
            let title = AppStrings.launchAtLoginTitle(in: lang)
            let buttons = NSStackView.row()
            if state == .requiresApproval {
                buttons.addArrangedSubview(RewindButton(AppStrings.openLoginItemsSettingsButton(in: lang),
                    id: ID.openLoginItems, role: .secondary) { loginItemController.openSystemSettings() })
            }
            let toggle = SettingsSwitch()
            toggle.configure(title, id: ID.launchAtLogin, value: state.isToggleOn, change: loginItemController.setEnabled)
            if case .unavailable = state { toggle.isEnabled = false }
            buttons.addArrangedSubview(toggle)
            rows.append(row(title, AppStrings.launchAtLoginHelp(state, in: lang), buttons))
            if let error = loginItemController.errorMessage { rows.append(RewindUI.label(error, color: .systemRed, lines: 0)) }
        }
        rows.append(setting(AppStrings.showInDockTitle(in: lang), AppStrings.showInDockHelp(in: lang),
                            ID.dock, preferences.showsDockIcon, preferences.setShowsDockIcon))
        if let error = preferences.errorMessage { rows.append(RewindUI.label(error, color: .systemRed, lines: 0)) }
        content.display(rows)
    }

    private func menuBar() {
        content.display([
            heading(text("托盘内容", "Tray Content")),
            setting(text("显示最近片段", "Show Recent Clips"),
                    text("关闭后，菜单栏托盘及其更多菜单会隐藏最近片段。仍可拖入文字暂存。",
                         "Hide recent clips in the menu bar tray and its More menu. You can still drop text to save it."),
                    ID.menuBarRecentClips, preferences.showsRecentTrayClips, preferences.setShowsRecentTrayClips),
            heading(AppStrings.menuBarSectionTitle(in: lang)),
            row(AppStrings.menuBarIconTitle(in: lang), AppStrings.menuBarIconHelp(in: lang),
                RewindButton(AppStrings.openMenuBarSettingsButton(in: lang), id: ID.openMenuBarSettings, role: .secondary) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"),
                       !SystemURLOpener.open(url) { NSSound.beep() }
                })
        ])
    }

    // Detaching a recorder, even briefly, ends the recording that triggered the refresh.
    @MainActor
    private final class ShortcutRow {
        let view: NSView
        let title = RewindUI.label("", size: 12, weight: .medium, lines: 0)
        let status = RewindUI.label("", size: 11.5, color: .secondaryLabelColor, lines: 0)
        let recorder: KeyboardShortcuts.RecorderCocoa
        let restore: RewindButton
        let retry: RewindButton

        init(_ action: ShortcutAction, shortcuts: AppShortcuts) {
            recorder = KeyboardShortcuts.RecorderCocoa(for: action.name)
            recorder.validateShortcut = { shortcuts.validate($0, for: action) }
            recorder.conflictPolicy = .init(systemShortcut: .block)
            restore = RewindButton("", id: ID.shortcutRestoreDefault(action), role: .secondary) {
                shortcuts.restoreDefault(for: action)
            }
            retry = RewindButton("", id: ID.shortcutRetry(action), role: .secondary) { shortcuts.retry(action) }
            let labels = NSStackView.column([title, status], spacing: 3)
            let buttons = NSStackView.row([recorder, restore, retry])
            view = NSStackView.row([labels, NSView.spring(), buttons], spacing: 8).surface(opacity: 0.03, inset: 10)
        }
    }

    private func shortcut(_ action: ShortcutAction) -> NSView {
        let row = shortcutRows[action] ?? ShortcutRow(action, shortcuts: shortcuts)
        shortcutRows[action] = row
        row.title.stringValue = action.title(in: lang)
        row.recorder.identified(ID.shortcutRecorder(action), label: row.title.stringValue)
        row.status.stringValue = shortcuts.feedback(for: action)
        row.restore.title = AppStrings.restoreDefaultButton(in: lang)
        row.retry.title = AppStrings.retryButton(in: lang)
        if case .failed = shortcuts.state(for: action) { row.retry.isHidden = false }
        else { row.retry.isHidden = true }
        return row.view
    }

    private func capture() {
        let scopeTitle = SelectionPopupStrings.scopeTitle(in: lang)
        let scope = RewindPicker(SelectionPopupScope.allCases, selected: preferences.selectionPopupScope,
            id: ID.selectionPopupScope, label: scopeTitle, title: { SelectionPopupStrings.scopeOptionTitle($0, in: lang) },
            change: preferences.setSelectionPopupScope).enabled(preferences.showsSelectionPopup)
        let places = coordinator.activePlaces.filter { $0.ref.kind != .person }
        var refs: [PlaceRef?] = [nil] + places.map { $0.ref }
        if let place = place, !refs.contains(place) { refs.insert(place, at: 1) }
        let placeTitle = text("默认落位", "Default Place")
        let picker = RewindPicker(refs, selected: place, id: ID.capturePlace, label: placeTitle, title: { ref in
            guard let ref else { return text("无默认落位", "No Default Place") }
            if let place = places.first(where: { $0.ref == ref }) { return place.title }
            let archived = coordinator.isArchivedPlace(ref)
            return archived ? ref.tag + text("（已归档）", " (Archived)") : ref.tag
        }) { [weak self] ref in self?.place = ref; self?.observation.refresh() }
        tags.configure(text("默认标签", "Default Tags"), id: ID.captureTags)
        tags.change = { [weak self] _ in self?.observation.refresh() }
        let entered = tags.stringValue.split { $0 == "," || $0.isWhitespace }.map(String.init)
        let invalid = entered.contains { CapturePreferences.normalizedTag($0) == nil }
        let draft = CapturePreferences(defaultPlace: place, defaultTags: entered,
                                       includeContext: includeContext, enrichWithAI: enrichWithAI)
        var rows = [
            heading(text("快速采集", "Quick Capture")), shortcut(.quickCapture),
            setting(AppStrings.showSelectionPopupTitle(in: lang), AppStrings.showSelectionPopupHelp(in: lang),
                    ID.selectionPopup, preferences.showsSelectionPopup, preferences.setShowsSelectionPopup),
            row(scopeTitle, SelectionPopupStrings.scopeHelp(preferences.selectionPopupScope, in: lang), scope),
            setting(SelectionPopupStrings.chatGPTWebBacklinkTitle(in: lang), SelectionPopupStrings.chatGPTWebBacklinkHelp(in: lang),
                    ID.chatGPTWebBacklink, preferences.capturesChatGPTWebBacklink, preferences.setCapturesChatGPTWebBacklink),
            heading(text("保存时", "When Saving")), row(placeTitle, nil, picker),
            help(text("默认标签 · 用逗号或空格分隔。", "Default Tags · Separate tags with commas or spaces.")), tags,
            setting(text("随片段保存对话脉络", "Save Conversation Context"), nil, ID.captureContext, includeContext) {
                [weak self] in self?.includeContext = $0; self?.observation.refresh()
            },
            setting(text("用 AI 生成摘要并自动落位", "Use AI to Summarize and Place Clips"),
                    text("关闭后，片段仍会同步到 Memos。", "Clips still sync to Memos with AI processing off."),
                    ID.captureAI, enrichWithAI) { [weak self] in
                self?.enrichWithAI = $0
                self?.observation.refresh()
            }
        ]
        if invalid {
            rows.append(help(text("请使用普通标签。来源、状态和位置标签有各自的设置。",
                                  "Use ordinary tags. Source, status, and place tags are managed separately.")))
        }
        rows.append(RewindButton(text("保存采集设置", "Save Capture Settings"), id: ID.captureSave, role: .primary) {
            [weak self] in
            self?.preferences.setCaptureDefaults(draft)
            self?.tags.stringValue = draft.defaultTags.joined(separator: ", ")
        }.enabled(!invalid && draft != preferences.captureDefaults))
        rows.append(heading(text("浏览器采集", "Browser Capture")))
        rows.append(help(text("网页正文、划词采集范围及浏览器的采集默认值，可在 Chrome 的 Coding Rewind 扩展选项中设置。",
                              "Manage page capture, selection scope, and browser defaults in the Coding Rewind extension options in Chrome.")))
        content.display(rows)
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard token.isEnabled else { return }
        connectionDraft.edit(.token(token.stringValue))
    }

    private func connection() {
        let state = coordinator.connectionSettings
        let draft = connectionDraft
        url.configure("https://memos.example.com", id: ID.memosURL, label: AppStrings.serverURLTitle(in: lang))
        url.reflect(draft.urlDraft)
        url.isEnabled = !state.isURLManaged
        url.change = { draft.edit(.server($0)) }
        token.identified(ID.memosToken, label: AppStrings.accessTokenTitle(in: lang))
        token.placeholderString = AppStrings.accessTokenPlaceholder(hasSavedToken: state.hasSavedToken, in: lang)
        token.isEnabled = !state.isTokenManaged
        if token.stringValue != draft.tokenDraft { token.stringValue = draft.tokenDraft }
        var rows: [NSView] = [
            help(AppStrings.cloudSyncLocalOnlyIntro(in: lang)), help(AppStrings.cloudSyncServerIntro(in: lang)),
            RewindButton(AppStrings.deploymentGuideLink(in: lang), id: ID.deploymentGuide) {
                [coordinator] in coordinator.openURL(AppStrings.deploymentGuideURL)
            },
            heading(AppStrings.memosServiceSectionTitle(in: lang)),
            heading(AppStrings.serverURLTitle(in: lang)), url
        ]
        if state.isURLManaged { rows.append(help(AppStrings.serverURLManagedHelp(in: lang))) }
        rows.append(RewindButton(AppStrings.getTokenButton(in: lang), id: ID.openMemosConsole, role: .secondary) {
            [coordinator] in if let url = draft.consoleURL { coordinator.openURL(url) }
        }.enabled(draft.consoleURL != nil))
        rows += [heading(AppStrings.accessTokenTitle(in: lang)), token,
                 help(AppStrings.accessTokenHelp(isManaged: state.isTokenManaged, in: lang))]
        let save = RewindButton(AppStrings.saveConnectionButton(in: lang), id: ID.saveConnection, role: .primary) {
            [coordinator] in Task { await draft.save(using: coordinator) }
        }.enabled(!draft.isVerifying && !(state.isURLManaged && state.isTokenManaged))
        rows.append(NSStackView.row([save, NSView.spring()]))
        if draft.isVerifying { rows.append(NSStackView.row([RewindUI.spinner(), help(AppStrings.verifyingConnection(in: lang))])) }
        if let message = draft.saveMessage {
            rows.append(RewindUI.label(message, color: draft.saveFailed ? .systemRed : .systemGreen, lines: 0)
                .identified(ID.connectionSaveMessage))
        }
        rows += [heading(AppStrings.syncSectionTitle(in: lang)),
                 row(AppStrings.syncClipsRowTitle(in: lang), nil, action(AppStrings.syncNow(in: lang), ID.syncNow, .refreshHotStream)),
                 help(coordinator.bannerMessage ?? AppStrings.defaultSyncBannerHint(in: lang)).identified(ID.banner)]
        content.display(rows)
    }

    private func integrations() {
        let installTitle = AppStrings.installOrRepairShortButton(in: lang)
        let plugin = NSStackView.row()
        if coordinator.isAntigravityPluginInstalled {
            plugin.addArrangedSubview(action(AppStrings.uninstallPluginShortButton(in: lang),
                                             ID.antigravityUninstall, .uninstallAntigravityPlugin))
        }
        plugin.addArrangedSubview(action(installTitle, ID.antigravityInstallOrRepair, .installOrRepairPlugin))
        let copy = didCopyCDPLaunchCommand ? AppStrings.copiedMCPConfigFeedback(in: lang) : AppStrings.copyCDPLaunchCommandButton(in: lang)
        var rows = [
            heading(AppStrings.antigravityPluginSectionTitle(in: lang)),
            row(AppStrings.pluginStatusRowTitle(in: lang), coordinator.pluginStatusText, plugin),
            row(AppStrings.antigravityRuntimeDiagnosticsRowTitle(in: lang), nil,
                RewindButton(copy, id: ID.antigravityCopyLaunchCommand, role: .secondary) { [weak self] in self?.copyCDPLaunchCommand() },
                action(AppStrings.recheckDiagnosticsButton(in: lang), ID.antigravityRecheckDiagnostics, .refreshAntigravityDiagnostics))
        ]
        if let diagnostics = coordinator.antigravityDiagnostics {
            rows.append(help(AppStrings.antigravityNodeRuntimeSummary(diagnostics, in: lang)).identified(ID.antigravityNodeStatus))
            rows.append(help(AppStrings.antigravityCDPPortSummary(diagnostics, in: lang)).identified(ID.antigravityCDPStatus))
        }
        let trusted = permissionState.isTrusted
        let permissions = NSStackView.row()
        let button = RewindButton(trusted ? AppStrings.recheckPermissionButton(in: lang) : AppStrings.openSystemSettingsButton(in: lang),
                                  id: trusted ? ID.recheckPermission : ID.openSystemSettings, role: .secondary) {
            [onCommand, permissionState] in
            onCommand(.requestAccessibility)
            permissionState.refresh()
        }
        button.setAccessibilityLabel(trusted ? AppStrings.recheckPermissionAccessibilityLabel(in: lang)
            : AppStrings.openSystemSettingsAccessibilityLabel(in: lang))
        permissions.addArrangedSubview(button)
        if !trusted {
            permissions.addArrangedSubview(RewindButton(AppStrings.resetStaleApprovalButton(in: lang),
                                                         id: ID.resetAccessibility, role: .secondary) {
                [onCommand, permissionState] in
                onCommand(.resetAccessibility)
                permissionState.refresh()
            })
        }
        rows += [heading(AppStrings.dshPluginSectionTitle(in: lang)), help("DeepSeek Harness"),
                 row(AppStrings.pluginStatusRowTitle(in: lang), coordinator.dshPluginStatusText,
                     action(installTitle, ID.dshInstallOrRepair, .installOrRepairDSHPlugin)),
                 heading(AppStrings.accessibilitySectionTitle(in: lang)),
                 row(AppStrings.readSelectedTextRowTitle(in: lang), nil, permissions),
                 help(AppStrings.accessibilityDescription(isTrusted: trusted, in: lang))]
        content.display(rows)
    }

    @objc private func changeAccess(_ sender: NSSegmentedControl) {
        guard AIAccessMode.allCases.indices.contains(sender.selectedSegment) else { return }
        coordinator.setAIAccessMode(AIAccessMode.allCases[sender.selectedSegment])
    }

    private func agents() {
        let buttons = NSStackView.row()
        if !coordinator.isMCPBinaryInstalled {
            buttons.addArrangedSubview(action(AppStrings.installOrRepairShortButton(in: lang), ID.mcpInstallOrRepair, .installOrRepairPlugin))
        }
        let copy = didCopyMCPConfig ? AppStrings.copiedMCPConfigFeedback(in: lang) : AppStrings.copyMCPConfigButton(in: lang)
        buttons.addArrangedSubview(RewindButton(copy, id: ID.copyMCPConfig, role: .secondary) { [weak self] in self?.copyMCPConfiguration() })
        let managed = coordinator.isAIAccessManagedByEnvironment
        let title = AppStrings.aiAccessPermissionRowTitle(in: lang)
        let modes = AIAccessMode.allCases
        let picker = NSSegmentedControl(labels: modes.map { AppStrings.aiAccessModeOptionTitle($0, in: lang) },
                                        trackingMode: .selectOne, target: self, action: #selector(changeAccess))
        picker.selectedSegment = modes.firstIndex(of: coordinator.aiAccessMode) ?? 0
        picker.isEnabled = !managed
        picker.identified(ID.aiAccessMode, label: title)
        let status = coordinator.cliPathStatus
        let install = RewindButton(AppStrings.cliPathInstallButton(status: status, in: lang), id: ID.cliPathInstall,
                                   role: .secondary) { [coordinator] in coordinator.installCLIOnPath() }
        var rows = [
            heading(AppStrings.aiAccessSectionTitle(in: lang)),
            row(AppStrings.mcpServiceRowTitle(in: lang), coordinator.mcpServiceStatusText, buttons),
            help(AppStrings.mcpConfigCompatibilityCaption(in: lang)),
            row(title, AppStrings.aiAccessPermissionHelp(isManaged: managed, in: lang), picker)
                .identified(ID.aiAccessStatus, role: .group)
                .semantic(AXID.SemanticValue.settingsAIAccessMode(mode: coordinator.aiAccessMode, envManaged: managed)),
            row(AppStrings.cliPathRowTitle(in: lang), AppStrings.cliPathStatusHelp(status, in: lang), install)
                .identified(ID.cliPathStatus, role: .group)
                .semantic(AXID.SemanticValue.settingsCLIPathStatus(installed: status.installed, onPath: status.onPath, conflict: status.conflict))
        ]
        if let failure = coordinator.cliPathInstallFailure {
            rows.append(help(AppStrings.cliPathErrorMessage(failure, in: lang)).identified(ID.cliPathError))
        }
        content.display(rows)
    }

    private func about() {
        let github = RewindButton(AppStrings.aboutGitHubRepoButton(in: lang), id: ID.aboutGitHub, role: .secondary) {
            [coordinator] in AppAboutMetadata.openGitHubRepo(using: coordinator)
        }
        github.setAccessibilityLabel(AppStrings.aboutGitHubRepoAccessibilityLabel(in: lang))
        let releases = RewindButton(AppStrings.aboutReleaseNotesButton(in: lang), id: ID.aboutReleases, role: .secondary) {
            [coordinator] in AppAboutMetadata.openReleaseNotes(using: coordinator)
        }
        releases.setAccessibilityLabel(AppStrings.aboutReleaseNotesAccessibilityLabel(in: lang))
        let version = AppStrings.aboutVersionLine(version: AppAboutMetadata.versionString(updater: updater),
                                                   build: AppAboutMetadata.buildNumber(), in: lang)
        let icon = NSImageView(image: AppAboutMetadata.appIcon)
        icon.imageScaling = .scaleProportionallyUpOrDown
        var rows: [NSView] = [NSStackView.row([icon.sized(width: 88, height: 88),
            NSStackView.column([heading("Coding Rewind"), help(version).identified(ID.aboutVersion),
                                help(AppStrings.aboutSummary(in: lang)), NSStackView.row([github, releases, NSView.spring()])])])]
        if let updater {
            let state = updater.state
            let buttons = NSStackView.row()
            if case .readyToInstall(let staged) = state {
                let title = AppStrings.restartToUpdateButton(version: staged.candidate.version, in: lang)
                buttons.addArrangedSubview(RewindButton(title, id: ID.restartToUpdate, role: .secondary) {
                    Task { await updater.installReadyUpdateAndRelaunch() }
                })
            } else {
                if case .manualDownloadRequired(let candidate, _) = state {
                    buttons.addArrangedSubview(RewindButton(AppStrings.viewReleaseOnGitHubButton(in: lang),
                        id: ID.viewReleaseOnGitHub, role: .secondary) { updater.openReleasePage(candidate) })
                }
                let busy: Bool = switch state {
                case .checking, .downloading, .verifying, .installing: true
                default: false
                }
                buttons.addArrangedSubview(RewindButton(AppStrings.checkForUpdatesButton(isBusy: busy, in: lang),
                    id: ID.checkForUpdates, role: .secondary) { Task { await updater.checkForUpdates(userInitiated: true) } }.enabled(!busy))
            }
            rows += [heading(AppStrings.updatesSectionTitle(in: lang)),
                     row(AppStrings.currentVersionTitle(version: updater.currentVersion, in: lang),
                         AppStrings.updaterStatusSummary(state: state, lastCheckedAt: updater.lastCheckedAt, in: lang), buttons),
                     setting(AppStrings.autoCheckUpdatesTitle(in: lang), AppStrings.autoCheckUpdatesHelp(in: lang),
                             ID.autoUpdate, updater.automaticallyChecksForUpdates, updater.setAutomaticallyChecksForUpdates)]
        }
        content.display(rows)
    }
}

private final class SettingsSwitch: NSSwitch {
    private var change: (Bool) -> Void = { _ in }

    func configure(_ title: String, id: String, value: Bool, change: @escaping (Bool) -> Void) {
        self.change = change
        state = value ? .on : .off
        target = self
        action = #selector(changed)
        identified(id, label: title)
    }

    @objc private func changed() { change(state == .on) }
}

@MainActor
enum AppAboutMetadata {
    static let gitHubRepoURL = URL(string: "https://github.com/semantic-craft/coding-rewind")!
    static let releasesURL = URL(string: "https://github.com/semantic-craft/coding-rewind/releases")!

    static let appIcon: NSImage = {
        Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            .flatMap(NSImage.init(contentsOf:))
            ?? NSApplication.shared.applicationIconImage
    }()

    static var appBundleInfoDictionary: [String: Any]? {
        guard let bundleID = Bundle.main.bundleIdentifier,
              bundleID == AppBundleID.selfApp || bundleID == AppBundleID.selfQAApp else {
            return nil
        }
        return Bundle.main.infoDictionary
    }

    static func versionString(
        updater: AppUpdater?,
        infoDictionary: [String: Any]? = AppAboutMetadata.appBundleInfoDictionary
    ) -> String? {
        if let raw = infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return updater?.currentVersion.description
    }

    static func buildNumber(
        infoDictionary: [String: Any]? = AppAboutMetadata.appBundleInfoDictionary
    ) -> String? {
        guard let raw = infoDictionary?["CFBundleVersion"] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func openGitHubRepo(using coordinator: AppCoordinator) {
        coordinator.openURL(gitHubRepoURL)
    }

    static func openReleaseNotes(using coordinator: AppCoordinator) {
        coordinator.openURL(releasesURL)
    }
}
