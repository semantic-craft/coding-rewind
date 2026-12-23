// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import KeyboardShortcuts
import Observation
import SwiftUI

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
        AppStrings.settingsPageTitle(self, in: language)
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
public struct SettingsRootView: View {
    @Bindable public var coordinator: AppCoordinator
    @Bindable public var appearance: AppAppearancePreferences
    @Bindable public var shortcuts: AppShortcuts
    public var loginItemController: LoginItemController?
    public var updater: AppUpdater?
    @Bindable public var permissionState: AccessibilityPermissionState
    @Bindable public var connectionDraft: SettingsConnectionDraft
    @Bindable public var navigationModel: SettingsNavigationModel
    public var onCopyText: (@MainActor (String) -> Void)?
    public let onCommand: @MainActor (AppCommand) -> Void
    public let onClose: @MainActor () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var didCopyMCPConfig = false
    @State private var copyFeedbackResetTask: Task<Void, Never>?
    @State private var didCopyCDPLaunchCommand = false
    @State private var cdpCopyFeedbackResetTask: Task<Void, Never>?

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
        onCommand: @escaping @MainActor (AppCommand) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.coordinator = coordinator
        self.appearance = appearance
        self.shortcuts = shortcuts
        self.loginItemController = loginItemController
        self.updater = updater
        self.permissionState = permissionState
        self.connectionDraft = connectionDraft ?? SettingsConnectionDraft(memosURL: coordinator.connectionSettings.memosURL)
        self.navigationModel = navigationModel
        self.onCopyText = onCopyText
        self.onCommand = onCommand
        self.onClose = onClose
    }

    private var lang: AppLanguage {
        appearance.effectiveLanguage
    }

    public var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(SettingsPage.allCases) { page in
                        if page == .connection || page == .about {
                            Divider().padding(.vertical, 6).padding(.horizontal, 8)
                        }
                        let selected = navigationModel.selectedPage == page
                        Button {
                            navigationModel.selectedPage = page
                        } label: {
                            Label {
                                Text(page.title(in: lang))
                                    .fontWeight(selected ? .semibold : .regular)
                            } icon: {
                                Image(systemName: page.systemImage)
                                    .frame(width: 19)
                                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            .padding(.horizontal, 10)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.primary.opacity(0.075))
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier(AXID.Settings.navigation(page))
                    }
                }
                .padding(12)
            }
            .accessibilityLabel(AppStrings.settingsCategoriesLabel(in: lang))
            .frame(width: SettingsLayout.sidebarWidth)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                Text(navigationModel.selectedPage.title(in: lang))
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 26)
                    .padding(.top, 20)
                    .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch navigationModel.selectedPage {
                        case .general: general
                        case .capture: capture
                        case .menuBar: menuBar
                        case .agents: agents
                        case .connection: connection
                        case .keyboard: keyboard
                        case .integrations: integrations
                        case .about: about
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 4)
                    .padding(.bottom, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(navigationModel.selectedPage)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .environment(\.locale, lang.locale)
        .tint(colorScheme == .light
            ? Color(red: 0.24, green: 0.40, blue: 0.34)
            : Color(red: 0.42, green: 0.65, blue: 0.54))
        .frame(width: SettingsLayout.contentSize.width, height: SettingsLayout.contentSize.height)
        .onDisappear {
            copyFeedbackResetTask?.cancel()
            copyFeedbackResetTask = nil
            cdpCopyFeedbackResetTask?.cancel()
            cdpCopyFeedbackResetTask = nil
        }
        .onExitCommand(perform: onClose)
    }

    private var general: some View {
        Group {
            SettingsSection(AppStrings.languageSectionTitle(in: lang)) {
                SettingsRow(
                    AppStrings.displayLanguageTitle(in: lang),
                    help: AppStrings.displayLanguageHelp(in: lang)
                ) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { appearance.languagePreference },
                            set: { appearance.setLanguagePreference($0) }
                        )
                    ) {
                        ForEach(AppLanguagePreference.allCases) { option in
                            Text(AppStrings.languagePreferenceTitle(option, in: lang))
                                .tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(minWidth: 136)
                    .accessibilityLabel(AppStrings.displayLanguageTitle(in: lang))
                    .accessibilityIdentifier(AXID.Settings.language)
                }
            }

            SettingsSection(lang == .zhHans ? "启动与显示" : "Startup & Visibility") {
                if let loginItemController {
                    let itemState = loginItemController.state
                    let isUnavailable: Bool = {
                        if case .unavailable = itemState { return true }
                        return false
                    }()
                    SettingsRow(
                        AppStrings.launchAtLoginTitle(in: lang),
                        help: AppStrings.launchAtLoginHelp(itemState, in: lang)
                    ) {
                        HStack(spacing: 8) {
                            if itemState == .requiresApproval {
                                Button(AppStrings.openLoginItemsSettingsButton(in: lang)) {
                                    loginItemController.openSystemSettings()
                                }
                                .rewindButtonRole(.secondary)
                                .accessibilityIdentifier(AXID.Settings.openLoginItems)
                            }
                            Toggle(
                                AppStrings.launchAtLoginTitle(in: lang),
                                isOn: Binding(
                                    get: { itemState.isToggleOn },
                                    set: { loginItemController.setEnabled($0) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .disabled(isUnavailable)
                            .accessibilityIdentifier(AXID.Settings.launchAtLogin)
                        }
                    }
                    if let error = loginItemController.errorMessage {
                        Text(error).foregroundStyle(.red)
                    }
                    Divider()
                }

                SettingsRow(
                    AppStrings.showInDockTitle(in: lang),
                    help: AppStrings.showInDockHelp(in: lang)
                ) {
                    Toggle(AppStrings.showInDockTitle(in: lang), isOn: Binding(
                        get: { appearance.showsDockIcon },
                        set: { appearance.setShowsDockIcon($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier(AXID.Settings.dock)
                }
                if let error = appearance.errorMessage {
                    Text(error).foregroundStyle(.red)
                }
            }
        }
    }

    private var menuBar: some View {
        Group {
            SettingsSection(lang == .zhHans ? "托盘内容" : "Tray Content") {
                let title = lang == .zhHans ? "显示最近片段" : "Show Recent Clips"
                SettingsRow(title, help: lang == .zhHans
                    ? "关闭后，菜单栏托盘及其更多菜单会隐藏最近片段。仍可拖入文字暂存。"
                    : "Hide recent clips in the menu bar tray and its More menu. You can still drop text to save it."
                ) {
                    Toggle(title, isOn: Binding(
                        get: { appearance.showsRecentTrayClips },
                        set: { appearance.setShowsRecentTrayClips($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier(AXID.Settings.menuBarRecentClips)
                }
            }
            SettingsSection(AppStrings.menuBarSectionTitle(in: lang)) {
                SettingsRow(
                    AppStrings.menuBarIconTitle(in: lang),
                    help: AppStrings.menuBarIconHelp(in: lang)
                ) {
                    Button(AppStrings.openMenuBarSettingsButton(in: lang)) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"),
                           !SystemURLOpener.open(url) {
                            NSSound.beep()
                        }
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Settings.openMenuBarSettings)
                }
            }
        }
    }

    private var capture: some View {
        Group {
            SettingsSection(lang == .zhHans ? "快速采集" : "Quick Capture") {
                SettingsShortcutRow(action: .quickCapture, shortcuts: shortcuts, language: lang)
                Divider()
                SettingsRow(
                    AppStrings.showSelectionPopupTitle(in: lang),
                    help: AppStrings.showSelectionPopupHelp(in: lang)
                ) {
                    Toggle(AppStrings.showSelectionPopupTitle(in: lang), isOn: Binding(
                        get: { appearance.showsSelectionPopup },
                        set: { appearance.setShowsSelectionPopup($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier(AXID.Settings.selectionPopup)
                }
                Divider()
                SettingsRow(
                    SelectionPopupStrings.scopeTitle(in: lang),
                    help: SelectionPopupStrings.scopeHelp(appearance.selectionPopupScope, in: lang)
                ) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { appearance.selectionPopupScope },
                            set: { appearance.setSelectionPopupScope($0) }
                        )
                    ) {
                        ForEach(SelectionPopupScope.allCases) { scope in
                            Text(SelectionPopupStrings.scopeOptionTitle(scope, in: lang))
                                .tag(scope)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(minWidth: 180)
                    .disabled(!appearance.showsSelectionPopup)
                    .accessibilityLabel(SelectionPopupStrings.scopeTitle(in: lang))
                    .accessibilityIdentifier(AXID.Settings.selectionPopupScope)
                }
                Divider()
                SettingsRow(
                    SelectionPopupStrings.chatGPTWebBacklinkTitle(in: lang),
                    help: SelectionPopupStrings.chatGPTWebBacklinkHelp(in: lang)
                ) {
                    Toggle(
                        SelectionPopupStrings.chatGPTWebBacklinkTitle(in: lang),
                        isOn: Binding(
                            get: { appearance.capturesChatGPTWebBacklink },
                            set: { appearance.setCapturesChatGPTWebBacklink($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier(AXID.Settings.chatGPTWebBacklink)
                }
            }
            CaptureSettingsView(coordinator: coordinator, appearance: appearance)
            SettingsSection(lang == .zhHans ? "浏览器采集" : "Browser Capture") {
                Text(lang == .zhHans
                    ? "网页正文、划词采集范围及浏览器的采集默认值，可在 Chrome 的 Coding Rewind 扩展选项中设置。"
                    : "Manage page capture, selection scope, and browser defaults in the Coding Rewind extension options in Chrome.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var connection: some View {
        let connectionState = coordinator.connectionSettings
        return Group {
            VStack(alignment: .leading, spacing: 6) {
                Text(AppStrings.cloudSyncLocalOnlyIntro(in: lang))
                Text(AppStrings.cloudSyncServerIntro(in: lang))
                Button(AppStrings.deploymentGuideLink(in: lang)) {
                    coordinator.openURL(AppStrings.deploymentGuideURL)
                }
                .buttonStyle(.link)
                .accessibilityIdentifier(AXID.Settings.deploymentGuide)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            SettingsSection(AppStrings.memosServiceSectionTitle(in: lang)) {
                SettingsRow(
                    AppStrings.serverURLTitle(in: lang),
                    layout: .field,
                    help: connectionState.isURLManaged
                        ? AppStrings.serverURLManagedHelp(in: lang) : nil
                ) {
                    HStack(spacing: 8) {
                        TextField(
                            AppStrings.serverURLTitle(in: lang),
                            text: $connectionDraft.urlDraft,
                            prompt: Text("https://memos.example.com")
                        )
                        .textFieldStyle(.roundedBorder)
                        .disabled(connectionState.isURLManaged)
                        .accessibilityIdentifier(AXID.Settings.memosURL)
                        Button(AppStrings.getTokenButton(in: lang)) {
                            if let url = connectionDraft.consoleURL {
                                coordinator.openURL(url)
                            }
                        }
                        .rewindButtonRole(.secondary)
                        .disabled(connectionDraft.consoleURL == nil)
                        .accessibilityIdentifier(AXID.Settings.openMemosConsole)
                    }
                }
                Divider()
                SettingsRow(
                    AppStrings.accessTokenTitle(in: lang),
                    layout: .field,
                    help: AppStrings.accessTokenHelp(
                        isManaged: connectionState.isTokenManaged,
                        in: lang
                    )
                ) {
                    SecureField(
                        AppStrings.accessTokenTitle(in: lang),
                        text: $connectionDraft.tokenDraft,
                        prompt: Text(AppStrings.accessTokenPlaceholder(hasSavedToken: connectionState.hasSavedToken, in: lang))
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(connectionState.isTokenManaged)
                    .accessibilityIdentifier(AXID.Settings.memosToken)
                }
                SettingsRow("", layout: .field) {
                    HStack(spacing: 8) {
                        Button(AppStrings.saveConnectionButton(in: lang)) {
                            Task { @MainActor in
                                await connectionDraft.save(using: coordinator)
                            }
                        }
                        .rewindButtonRole(.primary)
                        .disabled(
                            connectionDraft.isVerifying
                                || (connectionState.isURLManaged && connectionState.isTokenManaged)
                        )
                        .accessibilityIdentifier(AXID.Settings.saveConnection)
                        if connectionDraft.isVerifying {
                            ProgressView().controlSize(.small)
                            Text(AppStrings.verifyingConnection(in: lang))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let saveMessage = connectionDraft.saveMessage {
                    Text(saveMessage)
                        .foregroundStyle(connectionDraft.saveFailed ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier(AXID.Settings.connectionSaveMessage)
                }
            }
            SettingsSection(AppStrings.syncSectionTitle(in: lang)) {
                SettingsRow(AppStrings.syncClipsRowTitle(in: lang)) {
                    Button(AppStrings.syncNow(in: lang)) { onCommand(.refreshHotStream) }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Settings.syncNow)
                }
                Text(coordinator.bannerMessage ?? AppStrings.defaultSyncBannerHint(in: lang))
                    .font(.callout)
                    .foregroundStyle(coordinator.isErrorBanner ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier(AXID.Settings.banner)
            }
        }
    }

    private var keyboard: some View {
        SettingsSection(AppStrings.globalShortcutsSectionTitle(in: lang)) {
            Text(AppStrings.shortcutsDescription(in: lang))
                .font(.callout).foregroundStyle(.secondary)
            ForEach(ShortcutAction.allCases) { action in
                Divider()
                SettingsShortcutRow(action: action, shortcuts: shortcuts, language: lang)
            }
        }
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
        copyFeedbackResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            didCopyMCPConfig = false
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
        cdpCopyFeedbackResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            didCopyCDPLaunchCommand = false
        }
    }

    private var integrations: some View {
        Group {
            SettingsSection(AppStrings.antigravityPluginSectionTitle(in: lang)) {
                SettingsRow(
                    AppStrings.pluginStatusRowTitle(in: lang),
                    help: coordinator.pluginStatusText
                ) {
                    HStack(spacing: 8) {
                        if coordinator.isAntigravityPluginInstalled {
                            Button(AppStrings.uninstallPluginShortButton(in: lang)) {
                                onCommand(.uninstallAntigravityPlugin)
                            }
                            .rewindButtonRole(.secondary)
                            .accessibilityIdentifier(AXID.Settings.antigravityUninstall)
                        }
                        Button(AppStrings.installOrRepairShortButton(in: lang)) {
                            onCommand(.installOrRepairPlugin)
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Settings.antigravityInstallOrRepair)
                    }
                }
                Divider()
                SettingsRow(AppStrings.antigravityRuntimeDiagnosticsRowTitle(in: lang)) {
                    HStack(spacing: 8) {
                        Button(
                            didCopyCDPLaunchCommand
                                ? AppStrings.copiedMCPConfigFeedback(in: lang)
                                : AppStrings.copyCDPLaunchCommandButton(in: lang)
                        ) {
                            copyCDPLaunchCommand()
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Settings.antigravityCopyLaunchCommand)

                        Button(AppStrings.recheckDiagnosticsButton(in: lang)) {
                            onCommand(.refreshAntigravityDiagnostics)
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Settings.antigravityRecheckDiagnostics)
                    }
                }
                if let diagnostics = coordinator.antigravityDiagnostics {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppStrings.antigravityNodeRuntimeSummary(diagnostics, in: lang))
                            .font(.callout)
                            .foregroundStyle(diagnostics.nodeRequirementSatisfied ? Color.secondary : Color.orange)
                            .accessibilityIdentifier(AXID.Settings.antigravityNodeStatus)
                        Text(AppStrings.antigravityCDPPortSummary(diagnostics, in: lang))
                            .font(.callout)
                            .foregroundStyle(Color.secondary)
                            .accessibilityIdentifier(AXID.Settings.antigravityCDPStatus)
                    }
                }
            }
            SettingsSection(
                AppStrings.dshPluginSectionTitle(in: lang),
                subtitle: "DeepSeek Harness"
            ) {
                SettingsRow(
                    AppStrings.pluginStatusRowTitle(in: lang),
                    help: coordinator.dshPluginStatusText
                ) {
                    Button(AppStrings.installOrRepairShortButton(in: lang)) {
                        onCommand(.installOrRepairDSHPlugin)
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Settings.dshInstallOrRepair)
                }
            }
            SettingsSection(AppStrings.accessibilitySectionTitle(in: lang)) {
                SettingsRow(AppStrings.readSelectedTextRowTitle(in: lang)) {
                    if permissionState.isTrusted {
                        Button(AppStrings.recheckPermissionButton(in: lang)) {
                            onCommand(.requestAccessibility)
                            permissionState.refresh()
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityLabel(AppStrings.recheckPermissionAccessibilityLabel(in: lang))
                        .accessibilityIdentifier(AXID.Settings.recheckPermission)
                    } else {
                        HStack(spacing: 8) {
                            Button(AppStrings.openSystemSettingsButton(in: lang)) {
                                onCommand(.requestAccessibility)
                                permissionState.refresh()
                            }
                            .rewindButtonRole(.secondary)
                            .accessibilityLabel(AppStrings.openSystemSettingsAccessibilityLabel(in: lang))
                            .accessibilityIdentifier(AXID.Settings.openSystemSettings)

                            Button(AppStrings.resetStaleApprovalButton(in: lang)) {
                                onCommand(.resetAccessibility)
                                permissionState.refresh()
                            }
                            .rewindButtonRole(.secondary)
                            .accessibilityIdentifier(AXID.Settings.resetAccessibility)
                        }
                    }
                }
                Text(AppStrings.accessibilityDescription(isTrusted: permissionState.isTrusted, in: lang))
                    .font(.callout)
                    .foregroundStyle(permissionState.isTrusted ? Color.secondary : Color.orange)
            }
        }
        .onAppear {
            if coordinator.antigravityDiagnostics == nil {
                coordinator.refreshAntigravityDiagnostics()
            }
        }
    }

    private var agents: some View {
        SettingsSection(AppStrings.aiAccessSectionTitle(in: lang)) {
            SettingsRow(
                AppStrings.mcpServiceRowTitle(in: lang),
                help: coordinator.mcpServiceStatusText
            ) {
                HStack(spacing: 8) {
                    if !coordinator.isMCPBinaryInstalled {
                        Button(AppStrings.installOrRepairShortButton(in: lang)) {
                            onCommand(.installOrRepairPlugin)
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Settings.mcpInstallOrRepair)
                    }
                    Button(
                        didCopyMCPConfig
                            ? AppStrings.copiedMCPConfigFeedback(in: lang)
                            : AppStrings.copyMCPConfigButton(in: lang)
                    ) {
                        copyMCPConfiguration()
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Settings.copyMCPConfig)
                }
            }
            Text(AppStrings.mcpConfigCompatibilityCaption(in: lang))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            SettingsRow(
                AppStrings.aiAccessPermissionRowTitle(in: lang),
                help: AppStrings.aiAccessPermissionHelp(
                    isManaged: coordinator.isAIAccessManagedByEnvironment,
                    in: lang
                )
            ) {
                HStack(spacing: 0) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { coordinator.aiAccessMode },
                            set: { coordinator.setAIAccessMode($0) }
                        )
                    ) {
                        ForEach(AIAccessMode.allCases, id: \.self) { mode in
                            Text(AppStrings.aiAccessModeOptionTitle(mode, in: lang))
                                .tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .id(lang)
                    .disabled(coordinator.isAIAccessManagedByEnvironment)
                    .accessibilityLabel(AppStrings.aiAccessPermissionRowTitle(in: lang))
                    .accessibilityIdentifier(AXID.Settings.aiAccessMode)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(AXID.Settings.aiAccessStatus)
                .accessibilityValue(
                    AXID.SemanticValue.settingsAIAccessMode(
                        mode: coordinator.aiAccessMode,
                        envManaged: coordinator.isAIAccessManagedByEnvironment
                    )
                )
            }
            Divider()
            SettingsRow(
                AppStrings.cliPathRowTitle(in: lang),
                help: AppStrings.cliPathStatusHelp(coordinator.cliPathStatus, in: lang)
            ) {
                HStack(spacing: 8) {
                    Button(AppStrings.cliPathInstallButton(status: coordinator.cliPathStatus, in: lang)) {
                        coordinator.installCLIOnPath()
                    }
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier(AXID.Settings.cliPathInstall)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(AXID.Settings.cliPathStatus)
                .accessibilityValue(
                    AXID.SemanticValue.settingsCLIPathStatus(
                        installed: coordinator.cliPathStatus.installed,
                        onPath: coordinator.cliPathStatus.onPath,
                        conflict: coordinator.cliPathStatus.conflict
                    )
                )
            }
            if let failure = coordinator.cliPathInstallFailure {
                Text(AppStrings.cliPathErrorMessage(failure, in: lang))
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .accessibilityIdentifier(AXID.Settings.cliPathError)
            }
        }
        .onAppear {
            coordinator.refreshCLIPathStatus()
        }
    }

    private var about: some View {
        Group {
            HStack(alignment: .top, spacing: 16) {
                Image(nsImage: AppAboutMetadata.appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Coding Rewind")
                            .font(.title3.weight(.semibold))
                        Text(
                            AppStrings.aboutVersionLine(
                                version: AppAboutMetadata.versionString(updater: updater),
                                build: AppAboutMetadata.buildNumber(),
                                in: lang
                            )
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier(AXID.Settings.aboutVersion)
                        Text(AppStrings.aboutSummary(in: lang))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Button(AppStrings.aboutGitHubRepoButton(in: lang)) {
                            AppAboutMetadata.openGitHubRepo(using: coordinator)
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityLabel(AppStrings.aboutGitHubRepoAccessibilityLabel(in: lang))
                        .accessibilityIdentifier(AXID.Settings.aboutGitHub)

                        Button(AppStrings.aboutReleaseNotesButton(in: lang)) {
                            AppAboutMetadata.openReleaseNotes(using: coordinator)
                        }
                        .rewindButtonRole(.secondary)
                        .accessibilityLabel(AppStrings.aboutReleaseNotesAccessibilityLabel(in: lang))
                        .accessibilityIdentifier(AXID.Settings.aboutReleases)
                    }
                }
            }

            if let updater {
                Divider()
                SettingsSection(AppStrings.updatesSectionTitle(in: lang)) {
                    let updateState = updater.state
                    let isBusy: Bool = {
                        switch updateState {
                        case .checking, .downloading, .verifying, .installing:
                            return true
                        default:
                            return false
                        }
                    }()
                    SettingsRow(
                        AppStrings.currentVersionTitle(version: updater.currentVersion, in: lang),
                        help: AppStrings.updaterStatusSummary(
                            state: updateState,
                            lastCheckedAt: updater.lastCheckedAt,
                            in: lang
                        )
                    ) {
                        HStack(spacing: 8) {
                            switch updateState {
                            case .readyToInstall(let staged):
                                Button(AppStrings.restartToUpdateButton(version: staged.candidate.version, in: lang)) {
                                    Task { @MainActor in
                                        await updater.installReadyUpdateAndRelaunch()
                                    }
                                }
                                .rewindButtonRole(.primary)
                                .accessibilityIdentifier(AXID.Settings.restartToUpdate)
                            case .manualDownloadRequired(let candidate, _):
                                Button(AppStrings.viewReleaseOnGitHubButton(in: lang)) {
                                    updater.openReleasePage(candidate)
                                }
                                .rewindButtonRole(.secondary)
                                .accessibilityIdentifier(AXID.Settings.viewReleaseOnGitHub)

                                Button(AppStrings.checkForUpdatesButton(isBusy: false, in: lang)) {
                                    Task { @MainActor in
                                        await updater.checkForUpdates(userInitiated: true)
                                    }
                                }
                                .rewindButtonRole(.secondary)
                                .accessibilityIdentifier(AXID.Settings.checkForUpdates)
                            default:
                                Button(AppStrings.checkForUpdatesButton(isBusy: isBusy, in: lang)) {
                                    Task { @MainActor in
                                        await updater.checkForUpdates(userInitiated: true)
                                    }
                                }
                                .rewindButtonRole(.secondary)
                                .disabled(isBusy)
                                .accessibilityIdentifier(AXID.Settings.checkForUpdates)
                            }
                        }
                    }
                    Divider()
                    SettingsRow(
                        AppStrings.autoCheckUpdatesTitle(in: lang),
                        help: AppStrings.autoCheckUpdatesHelp(in: lang)
                    ) {
                        Toggle(
                            AppStrings.autoCheckUpdatesTitle(in: lang),
                            isOn: Binding(
                                get: { updater.automaticallyChecksForUpdates },
                                set: { updater.setAutomaticallyChecksForUpdates($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityIdentifier(AXID.Settings.autoUpdate)
                    }
                }
            }
        }
    }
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

@MainActor
private struct CaptureSettingsView: View {
    let coordinator: AppCoordinator
    let appearance: AppAppearancePreferences
    @State private var place: PlaceRef?
    @State private var tags: String
    @State private var includeContext: Bool
    @State private var enrichWithAI: Bool

    init(coordinator: AppCoordinator, appearance: AppAppearancePreferences) {
        self.coordinator = coordinator
        self.appearance = appearance
        let defaults = appearance.captureDefaults
        _place = State(initialValue: defaults.defaultPlace)
        _tags = State(initialValue: defaults.defaultTags.joined(separator: ", "))
        _includeContext = State(initialValue: defaults.includeContext)
        _enrichWithAI = State(initialValue: defaults.enrichWithAI)
    }

    private var language: AppLanguage { appearance.effectiveLanguage }
    private var places: [PlaceRecord] { coordinator.activePlaces.filter { $0.ref.kind != .person } }
    private var enteredTags: [String] {
        tags.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
    private var preferences: CapturePreferences {
        CapturePreferences(
            defaultPlace: place, defaultTags: enteredTags,
            includeContext: includeContext, enrichWithAI: enrichWithAI
        )
    }
    private var hasInvalidTags: Bool {
        enteredTags.contains { CapturePreferences.normalizedTag($0) == nil }
    }

    var body: some View {
        SettingsSection(label("保存时", "When Saving")) {
            SettingsRow(label("默认落位", "Default Place"), layout: .field) {
                Picker("", selection: $place) {
                    Text(label("无默认落位", "No Default Place")).tag(nil as PlaceRef?)
                    if let place, !places.contains(where: { $0.ref == place }) {
                        let archived = coordinator.places.contains { $0.ref == place && $0.archived }
                        Text(archived ? "\(place.tag) \(label("（已归档）", "(Archived)"))" : place.tag)
                            .tag(Optional(place))
                    }
                    ForEach(places, id: \.ref) { item in
                        Text(item.title).tag(Optional(item.ref))
                    }
                }
                .labelsHidden()
                .accessibilityLabel(label("默认落位", "Default Place"))
                .accessibilityIdentifier(AXID.Settings.capturePlace)
            }
            Divider()
            SettingsRow(
                label("默认标签", "Default Tags"), layout: .field,
                help: label("用逗号或空格分隔。", "Separate tags with commas or spaces.")
            ) {
                TextField(label("默认标签", "Default Tags"), text: $tags)
                    .labelsHidden()
                    .accessibilityIdentifier(AXID.Settings.captureTags)
            }
            Divider()
            let contextTitle = label("随片段保存对话脉络", "Save Conversation Context")
            SettingsRow(contextTitle) {
                Toggle(contextTitle, isOn: $includeContext)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier(AXID.Settings.captureContext)
            }
            Divider()
            let aiTitle = label("用 AI 生成摘要并自动落位", "Use AI to Summarize and Place Clips")
            SettingsRow(aiTitle, help: label("关闭后，片段仍会同步到 Memos。", "Clips still sync to Memos with AI processing off.")) {
                Toggle(aiTitle, isOn: $enrichWithAI)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier(AXID.Settings.captureAI)
            }
            if hasInvalidTags {
                Text(label("请使用普通标签。来源、状态和位置标签有各自的设置。", "Use ordinary tags. Source, status, and place tags are managed separately."))
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            Button(label("保存采集设置", "Save Capture Settings")) {
                appearance.setCaptureDefaults(preferences)
                tags = preferences.defaultTags.joined(separator: ", ")
            }
            .rewindButtonRole(.primary)
            .disabled(hasInvalidTags || preferences == appearance.captureDefaults)
            .accessibilityIdentifier(AXID.Settings.captureSave)
        }
        .task {
            if places.isEmpty {
                await coordinator.refreshCapturePlaces()
            }
        }
    }

    private func label(_ chinese: String, _ english: String) -> String {
        language == .zhHans ? chinese : english
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10, content: content)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct SettingsRow<Content: View>: View {
    enum Layout {
        case preference
        case field
    }

    let title: String
    let layout: Layout
    let help: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String, layout: Layout = .preference, help: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.layout = layout
        self.help = help
        self.content = content
    }

    var body: some View {
        HStack(alignment: layout == .field ? .firstTextBaseline : .center, spacing: 16) {
            switch layout {
            case .preference:
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                    helpText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                content()
                    .fixedSize(horizontal: true, vertical: false)
            case .field:
                Text(title)
                    .frame(width: 112, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    content()
                    helpText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var helpText: some View {
        if let help {
            Text(help)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsShortcutRow: View {
    let action: ShortcutAction
    let shortcuts: AppShortcuts
    let language: AppLanguage

    var body: some View {
        SettingsRow(
            action.title(in: language),
            help: shortcuts.validationMessages[action] ?? shortcuts.statusText(for: action)
        ) {
            HStack(spacing: 8) {
                KeyboardShortcuts.Recorder(for: action.name)
                    .shortcutValidation { shortcuts.validate($0, for: action) }
                    .keyboardShortcutsConflictPolicy(.init(systemShortcut: .block))
                    .id(language)
                    .accessibilityIdentifier(AXID.Settings.shortcutRecorder(action))
                Button(AppStrings.restoreDefaultButton(in: language)) {
                    shortcuts.restoreDefault(for: action)
                }
                .rewindButtonRole(.secondary)
                .accessibilityIdentifier(AXID.Settings.shortcutRestoreDefault(action))
                if case .failed = shortcuts.state(for: action) {
                    Button(AppStrings.retryButton(in: language)) { shortcuts.retry(action) }
                        .rewindButtonRole(.secondary)
                        .accessibilityIdentifier(AXID.Settings.shortcutRetry(action))
                }
            }
        }
    }
}
