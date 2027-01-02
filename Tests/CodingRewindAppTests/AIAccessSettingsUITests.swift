// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Foundation
import os
import Testing
import TestSynchronization
@testable import CodingRewindApp

private struct AIAccessUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

@MainActor
private func aiAXChildren(_ node: Any) -> [Any] {
    if let ax = node as? any NSAccessibilityProtocol, let children = ax.accessibilityChildren() {
        return children
    }
    return (node as AnyObject).accessibilityChildren?() ?? []
}

@MainActor
private func aiAXIdentifier(_ node: Any) -> String? {
    if let ax = node as? any NSAccessibilityProtocol { return ax.accessibilityIdentifier() }
    return (node as AnyObject).accessibilityIdentifier?()
}

@MainActor
private func aiAXStrings(_ node: Any) -> [String] {
    var out: [String] = []
    if let ax = node as? any NSAccessibilityProtocol {
        if let label = ax.accessibilityLabel() { out.append(label) }
        if let title = ax.accessibilityTitle() { out.append(title) }
        if let value = ax.accessibilityValue() as? String { out.append(value) }
        return out
    }
    let obj = node as AnyObject
    if let label = obj.accessibilityLabel?() { out.append(label) }
    if let title = obj.accessibilityTitle?() { out.append(title) }
    if let value = (obj.accessibilityValue as (() -> String?)?)?() { out.append(value) }
    return out
}

@MainActor
private func walkAIAX(_ root: Any, visited: inout Set<ObjectIdentifier>, visit: (Any) -> Bool) -> Bool {
    autoreleasepool {
        let obj = root as AnyObject
        guard visited.insert(ObjectIdentifier(obj)).inserted else { return false }
        if visit(root) { return true }
        for child in aiAXChildren(root) where walkAIAX(child, visited: &visited, visit: visit) {
            return true
        }
        return false
    }
}

@MainActor
private func hasAIAXText(_ substring: String, in root: Any) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    return walkAIAX(root, visited: &visited) { node in
        aiAXStrings(node).contains { $0.contains(substring) }
    }
}

@MainActor
private func aiAXValue(forIdentifier identifier: String, in root: Any) -> String? {
    var visited: Set<ObjectIdentifier> = []
    var found: String?
    _ = walkAIAX(root, visited: &visited) { node in
        guard aiAXIdentifier(node) == identifier else { return false }
        if let ax = node as? any NSAccessibilityProtocol {
            if let value = ax.accessibilityValue() as? String, !value.isEmpty {
                found = value
                return true
            }
            if let desc = ax.accessibilityValueDescription(), !desc.isEmpty {
                found = desc
                return true
            }
            found = ax.accessibilityValue() as? String
            return true
        }
        let obj = node as AnyObject
        let valueSel = NSSelectorFromString("accessibilityValue")
        if obj.responds(to: valueSel),
           let value = obj.perform(valueSel)?.takeUnretainedValue() as? String,
           !value.isEmpty {
            found = value
            return true
        }
        let descSel = NSSelectorFromString("accessibilityValueDescription")
        if obj.responds(to: descSel),
           let desc = obj.perform(descSel)?.takeUnretainedValue() as? String,
           !desc.isEmpty {
            found = desc
            return true
        }
        return true
    }
    return found
}

@MainActor
private func pressAIAXButton(matching predicate: (Any) -> Bool, in root: Any) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    return walkAIAX(root, visited: &visited) { node in
        guard predicate(node) else { return false }
        if let btn = node as? any NSAccessibilityButton { return btn.accessibilityPerformPress() }
        if let ax = node as? any NSAccessibilityProtocol { return ax.accessibilityPerformPress() }
        return (node as AnyObject).accessibilityPerformPress?() == true
    }
}

extension AppShortcutsTests {
    @Test("AppCoordinator AI access mode persists with memos_url, honors env override, emits token-free MCP JSON, and gates handoff prompt")
    func coordinatorAIAccessModeEnvLockMCPJSONAndHandoffLoop() async throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/ai-access-coord-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        try paths.saveMemosURLString("https://memos.example.com")
        let env: [String: String] = [
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1",
            StoragePaths.memosTokenEnvironmentKey: "qa-secret-token-never-in-json"
        ]

        let card = try #require(MemosWireFormat.parseMemo(
            id: "rw-handoff-1",
            rawContent: "#rewind/ready #source/antigravity\n\nHighlight body",
            createdAt: Date()
        ))
        try HotCache(fileURL: paths.hotCacheFileURL).saveCards([card])

        let recordedPrompts = OSAllocatedUnfairLock<[String]>(initialState: [])
        let coord = try AppCoordinator(
            paths: paths,
            environment: env,
            capturer: AIAccessUnusedCapturer(),
            dshReadinessCheck: { true }
        )
        coord.conversationHost = .dsh
        coord.onWakeHost = { host in
            guard host == .dsh else { return }
            let dshStore = coord.handoffStore(for: .dsh)
            if let worker = try? ConversationSidecarWorker.acquireIfUnlocked(store: dshStore) {
                try? worker.processPending { request in
                    recordedPrompts.withLock { $0.append(request.prompt) }
                    return (.succeeded, UUID().uuidString.lowercased())
                }
            }
        }

        #expect(coord.aiAccessMode == .readWrite)
        #expect(!coord.isAIAccessManagedByEnvironment)
        #expect(!coord.isMCPBinaryInstalled)
        #expect(coord.mcpServiceStatusText.contains("Application Support/CodingRewind/bin/"))

        let fakeBin = dir.appendingPathComponent("fake-cli")
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeBin, permissions: 0o755)
        coord.installOrRepairPlugin(sourceCLIBinaryURL: fakeBin, sourceSidecarURL: fakeBin)
        #expect(coord.isMCPBinaryInstalled)
        #expect(coord.mcpServiceStatusText.contains("7"))

        let mcpJSON = coord.mcpClientConfigurationJSON()
        #expect(!mcpJSON.contains("qa-secret-token-never-in-json"))
        #expect(!mcpJSON.lowercased().contains("token"))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(mcpJSON.utf8)) as? [String: Any])
        let servers = try #require(parsed["mcpServers"] as? [String: Any])
        let entry = try #require(servers["coding-rewind"] as? [String: Any])
        #expect(entry["command"] as? String == AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL).path)
        #expect(entry["args"] as? [String] == ["mcp"])

        coord.checkedCardIDs = [card.id]

        _ = await coord.launchChecked(in: .dsh, waitSeconds: 2)
        #expect(recordedPrompts.withLock { $0.last }?.contains("rw-handoff-1") == true)
        #expect(recordedPrompts.withLock { $0.last }?.contains("append_snippet_note") == true)

        coord.setAIAccessMode(.readOnly)
        #expect(coord.aiAccessMode == .readOnly)
        #expect(coord.mcpServiceStatusText.contains("3"))
        #expect(paths.resolveAIAccessMode(environment: [:]) == .readOnly)
        #expect(paths.readConfiguredMemosURLString(environment: [:]) == "https://memos.example.com")

        coord.checkedCardIDs = [card.id]
        _ = await coord.launchChecked(in: .dsh, waitSeconds: 2)
        #expect(recordedPrompts.withLock { $0.last }?.contains("rw-handoff-1") == true)
        #expect(recordedPrompts.withLock { $0.last }?.contains("append_snippet_note") == false)

        try paths.saveAIAccessMode(.readWrite)
        var lockedEnv = env
        lockedEnv[StoragePaths.aiAccessEnvironmentKey] = "read_only"
        let envLockedCoord = try AppCoordinator(paths: paths, environment: lockedEnv, capturer: AIAccessUnusedCapturer())
        #expect(envLockedCoord.isAIAccessManagedByEnvironment)
        #expect(envLockedCoord.aiAccessMode == .readOnly)
        envLockedCoord.setAIAccessMode(.readWrite)
        #expect(envLockedCoord.aiAccessMode == .readOnly)
        #expect(paths.resolveAIAccessMode(environment: [:]) == .readWrite)
        #expect(envLockedCoord.bannerMessage?.contains("CODING_REWIND_AI_ACCESS") == true)
    }

    @Test("Settings separates plug-ins and AI access, copies MCP JSON, and relocalizes both pages")
    func integrationsSettingsUIAndHUDReopenRefresh() async throws {
        let getEnhanced = Selector(("accessibilityEnhancedUserInterfaceAttribute"))
        let setEnhanced = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
        let wasEnhanced = (NSApplication.shared.responds(to: getEnhanced)
            ? (NSApplication.shared.perform(getEnhanced)?.takeUnretainedValue() as? NSNumber)?.boolValue
            : nil) ?? false
        if NSApplication.shared.responds(to: setEnhanced) {
            _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: true))
        }

        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/ai-access-ui-\(UUID().uuidString.lowercased())", isDirectory: true)
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let env = [StoragePaths.qaEnvironmentKey: "1", KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"]
        let coord = try AppCoordinator(paths: paths, environment: env, capturer: AIAccessUnusedCapturer(), language: .zhHans)
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true }, preferredLanguagesProvider: { ["zh-Hans-CN"] })
        appearance.setLanguagePreference(.zhHans)
        let delegate = CodingRewindAppDelegate()
        delegate.coordinator = coord
        let shortcuts = AppShortcuts(language: .zhHans) { delegate.perform($0) }
        let panel = QuickPeekHUDPanel(coordinator: coord, shortcuts: shortcuts) { delegate.perform($0) }
        delegate.hudPanel = panel
        let nav = SettingsNavigationModel(selectedPage: .integrations)
        let feedback = ManualPoll()
        defer { feedback.advance() }
        var copiedPayloads: [String] = []
        var dispatchedCommands: [AppCommand] = []

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: SettingsLayout.contentSize), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = SettingsRootView(
            coordinator: coord,
            appearance: appearance,
            shortcuts: shortcuts,
            permissionState: AccessibilityPermissionState { true },
            navigationModel: nav,
            onCopyText: { copiedPayloads.append($0) },
            waitForCopyFeedback: feedback.wait,
            onCommand: { command in
                dispatchedCommands.append(command)
                if command != .installOrRepairDSHPlugin {
                    delegate.perform(command)
                }
            },
            onClose: { [weak window] in window?.orderOut(nil) }
        )
        window.orderFrontRegardless()
        defer {
            (window.contentView as? SettingsRootView)?.stopObserving()
            window.orderOut(nil)
            panel.orderOut(nil)
            shortcuts.stop()
            if NSApplication.shared.responds(to: setEnhanced) {
                _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: wasEnhanced))
            }
            try? FileManager.default.removeItem(at: dir)
        }
        try await flushAppKitUpdates()

        #expect(hasAIAXText("Antigravity 插件", in: window))
        #expect(hasAIAXText("DSH 插件", in: window))
        #expect(hasAIAXText("DeepSeek Harness", in: window))
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.dshInstallOrRepair" }, in: window))
        try await flushAppKitUpdates()
        #expect(dispatchedCommands.contains(.installOrRepairDSHPlugin))
        #expect(!hasAIAXText("AI 接入与权限", in: window))
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.navigation.agents" }, in: window))
        try await flushAppKitUpdates()
        #expect(nav.selectedPage == .agents)
        #expect(hasAIAXText("AI 接入与权限", in: window))
        #expect(hasAIAXText("Claude Desktop", in: window))
        #expect(hasAIAXText("DSH", in: window))
        #expect(!hasAIAXText("Codex", in: window))
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.copyMCPConfig" }, in: window))
        try await flushAppKitUpdates()
        #expect(copiedPayloads.count == 1)
        #expect(copiedPayloads.first == coord.mcpClientConfigurationJSON())
        #expect(hasAIAXText("已复制", in: window))

        let rootView = try #require(window.contentView as? SettingsRootView)
        let segmented = try #require(rootView.control(NSSegmentedControl.self, identifiedBy: AXID.Settings.aiAccessMode))
        try #require(segmented.segmentCount == 2)
        #expect(segmented.isEnabled)
        #expect(segmented.label(forSegment: 0) == "只读（仅检索）")
        #expect(segmented.label(forSegment: 1) == "允许读写（批注与新建）")
        segmented.selectedSegment = 0
        #expect(NSApplication.shared.sendAction(try #require(segmented.action), to: segmented.target, from: segmented))
        try await flushAppKitUpdates()
        #expect(coord.aiAccessMode == .readOnly)
        #expect(paths.resolveAIAccessMode(environment: [:]) == .readOnly)

        appearance.setLanguagePreference(.en)
        coord.setLanguage(.en)
        try await flushAppKitUpdates()
        #expect(hasAIAXText("AI Access & Permissions", in: window))
        #expect(hasAIAXText("Read-Only", in: window))
        #expect(hasAIAXText("Copied", in: window))
        #expect(feedback.intervals == [.seconds(2)])
        feedback.advance()
        #expect(try await waitForState { !hasAIAXText("Copied", in: window) })
        let enSegmented = try #require(rootView.control(NSSegmentedControl.self, identifiedBy: AXID.Settings.aiAccessMode))
        try #require(enSegmented.segmentCount == 2)
        #expect(enSegmented.label(forSegment: 0) == "Read-Only")
        #expect(enSegmented.label(forSegment: 1) == "Read & Write")
        for str in [
            AppStrings.aiAccessSectionTitle(in: .zhHans), AppStrings.aiAccessSectionTitle(in: .en),
            AppStrings.mcpConfigCompatibilityCaption(in: .zhHans), AppStrings.mcpConfigCompatibilityCaption(in: .en),
            coord.mcpServiceStatusText
        ] {
            #expect(!str.contains("—"))
        }

        coord.environment[StoragePaths.aiAccessEnvironmentKey] = "read_only"
        try await flushAppKitUpdates()
        let lockedSegmented = try #require(rootView.control(NSSegmentedControl.self, identifiedBy: AXID.Settings.aiAccessMode))
        try #require(lockedSegmented.segmentCount == 2)
        #expect(!lockedSegmented.isEnabled)
        #expect(hasAIAXText("CODING_REWIND_AI_ACCESS", in: window))
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.navigation.integrations" }, in: window))
        try await flushAppKitUpdates()
        #expect(hasAIAXText("Antigravity Plugin", in: window))
        #expect(hasAIAXText("DSH Plugin", in: window))

        let repo = SnippetRepository(paths: paths, environment: env)
        let created = try await repo.createSnippet(SnippetCreateInput(text: "AI synthesized outline via CLI"))
        #expect(!coord.cards.contains { $0.id == created.id })
        delegate.perform(.toggleHUD)
        try #require(try await waitForState(timeout: 1) { coord.cards.contains(where: { $0.id == created.id }) })
        #expect(panel.isVisible)
        #expect(coord.cards.contains { $0.id == created.id })
    }

    @Test("Integrations settings displays runtime and CDP diagnostics, copies launch command, rechecks, and uninstalls Antigravity plugin")
    func integrationsSettingsDiagnosticsAndUninstallWiring() async throws {
        let getEnhanced = Selector(("accessibilityEnhancedUserInterfaceAttribute"))
        let setEnhanced = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
        let wasEnhanced = (NSApplication.shared.responds(to: getEnhanced)
            ? (NSApplication.shared.perform(getEnhanced)?.takeUnretainedValue() as? NSNumber)?.boolValue
            : nil) ?? false
        if NSApplication.shared.responds(to: setEnhanced) {
            _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: true))
        }

        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/ag-settings-diag-\(UUID().uuidString.lowercased())", isDirectory: true)
        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let fakeBin = dir.appendingPathComponent("fake-bin")
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeBin, permissions: 0o755)
        try paths.saveMemosURLString("https://memos.example.com")

        let diagnosticsBox = OSAllocatedUnfairLock<AntigravityRuntimeDiagnostics>(
            initialState: AntigravityRuntimeDiagnostics(
                nodeRuntime: NodeRuntimeInfo(
                    executableURL: URL(fileURLWithPath: "/Users/test/Library/Application Support/Antigravity/bin/agy-node"),
                    version: "v22.14.0",
                    source: .antigravityBundledAgyNode
                ),
                nodeRequirementSatisfied: true,
                devToolsPortFileURL: dir.appendingPathComponent("DevToolsActivePort"),
                devToolsPortDetected: false,
                manualLaunchCommand: AntigravityIntegration.manualCDPStartupCommand
            )
        )

        let env = [StoragePaths.qaEnvironmentKey: "1", KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"]
        let coord = try AppCoordinator(
            paths: paths,
            environment: env,
            capturer: AIAccessUnusedCapturer(),
            language: .zhHans,
            antigravityDiagnosticsProvider: { _ in
                diagnosticsBox.withLock { $0 }
            }
        )
        coord.installOrRepairPlugin(sourceCLIBinaryURL: fakeBin, sourceSidecarURL: fakeBin)
        #expect(coord.isAntigravityPluginInstalled)

        let appearance = AppAppearancePreferences(
            defaults: Self.defaults,
            applyPolicy: { _ in true },
            preferredLanguagesProvider: { ["zh-Hans-CN"] }
        )
        appearance.setLanguagePreference(.zhHans)
        let delegate = CodingRewindAppDelegate()
        delegate.coordinator = coord
        let shortcuts = AppShortcuts(language: .zhHans) { delegate.perform($0) }
        let nav = SettingsNavigationModel(selectedPage: .integrations)
        let feedback = ManualPoll()
        defer { feedback.advance() }
        var copiedPayloads: [String] = []
        var dispatchedCommands: [AppCommand] = []

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsLayout.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = SettingsRootView(
            coordinator: coord,
            appearance: appearance,
            shortcuts: shortcuts,
            permissionState: AccessibilityPermissionState { true },
            navigationModel: nav,
            onCopyText: { copiedPayloads.append($0) },
            waitForCopyFeedback: feedback.wait,
            onCommand: { command in
                dispatchedCommands.append(command)
                delegate.perform(command)
            },
            onClose: { [weak window] in window?.orderOut(nil) }
        )
        window.orderFrontRegardless()
        defer {
            (window.contentView as? SettingsRootView)?.stopObserving()
            window.orderOut(nil)
            shortcuts.stop()
            if NSApplication.shared.responds(to: setEnhanced) {
                _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: wasEnhanced))
            }
            try? FileManager.default.removeItem(at: dir)
        }
        try await flushAppKitUpdates()

        #expect(hasAIAXText("agy-node v22.14.0", in: window))
        #expect(hasAIAXText("仅浏览模式（未检测到调试端口）", in: window))
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.antigravityCopyLaunchCommand" }, in: window))
        try await flushAppKitUpdates()
        #expect(copiedPayloads == [AntigravityIntegration.manualCDPStartupCommand])
        let copiedFeedback = AppStrings.copiedMCPConfigFeedback(in: .zhHans)
        #expect(hasAIAXText(copiedFeedback, in: window))
        #expect(feedback.intervals == [.seconds(2)])
        feedback.advance()
        #expect(try await waitForState { !hasAIAXText(copiedFeedback, in: window) })

        diagnosticsBox.withLock {
            $0 = AntigravityRuntimeDiagnostics(
                nodeRuntime: NodeRuntimeInfo(
                    executableURL: URL(fileURLWithPath: "/opt/homebrew/bin/node"),
                    version: "v24.0.0",
                    source: .systemNode
                ),
                nodeRequirementSatisfied: true,
                devToolsPortFileURL: dir.appendingPathComponent("DevToolsActivePort"),
                devToolsPortDetected: true,
                manualLaunchCommand: AntigravityIntegration.manualCDPStartupCommand
            )
        }
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.antigravityRecheckDiagnostics" }, in: window))
        try await flushAppKitUpdates()
        #expect(dispatchedCommands.contains(.refreshAntigravityDiagnostics))
        #expect(hasAIAXText("Node v24.0.0", in: window))
        #expect(hasAIAXText("调试端口已就绪", in: window))

        appearance.setLanguagePreference(.en)
        coord.setLanguage(.en)
        try await flushAppKitUpdates()
        #expect(hasAIAXText("Debug port ready", in: window))

        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.antigravityUninstall" }, in: window))
        try await flushAppKitUpdates()
        #expect(dispatchedCommands.contains(.uninstallAntigravityPlugin))
        #expect(!coord.isAntigravityPluginInstalled)
        #expect(paths.readConfiguredMemosURLString(environment: [:]) == "https://memos.example.com")
        #expect(!pressAIAXButton(matching: { aiAXIdentifier($0) == "settings.antigravityUninstall" }, in: window))

        let missingDiag = AntigravityRuntimeDiagnostics(
            nodeRuntime: nil,
            nodeRequirementSatisfied: false,
            devToolsPortFileURL: dir.appendingPathComponent("DevToolsActivePort"),
            devToolsPortDetected: false,
            manualLaunchCommand: AntigravityIntegration.manualCDPStartupCommand
        )
        for lang in AppLanguage.allCases {
            for text in [
                AppStrings.uninstallPluginShortButton(in: lang),
                AppStrings.antigravityRuntimeDiagnosticsRowTitle(in: lang),
                AppStrings.copyCDPLaunchCommandButton(in: lang),
                AppStrings.recheckDiagnosticsButton(in: lang),
                AppStrings.antigravityNodeRuntimeSummary(missingDiag, in: lang),
                AppStrings.antigravityCDPPortSummary(missingDiag, in: lang),
                L10n.banner(.pluginUninstalled, in: lang)
            ] {
                #expect(!text.isEmpty)
                #expect(!text.contains("—"))
            }
        }
    }

    @Test("Settings AI Access exposes CLI PATH status, installs symlink without editing shell profiles, and surfaces conflicts")
    func settingsCLIPathInstallControlAndStateTransitions() async throws {
        let getEnhanced = Selector(("accessibilityEnhancedUserInterfaceAttribute"))
        let setEnhanced = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
        let wasEnhanced = (NSApplication.shared.responds(to: getEnhanced)
            ? (NSApplication.shared.perform(getEnhanced)?.takeUnretainedValue() as? NSNumber)?.boolValue
            : nil) ?? false
        if NSApplication.shared.responds(to: setEnhanced) {
            _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: true))
        }

        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/test-cli-path-ui-\(UUID().uuidString.lowercased())", isDirectory: true)
        let fakeHome = dir.appendingPathComponent("Home", isDirectory: true)
        let localBin = fakeHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let env: [String: String] = [
            "HOME": fakeHome.path,
            "PATH": "/usr/bin:/bin",
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        let coord = try AppCoordinator(paths: paths, environment: env, capturer: AIAccessUnusedCapturer(), language: .zhHans)
        let appearance = AppAppearancePreferences(
            defaults: Self.defaults,
            applyPolicy: { _ in true },
            preferredLanguagesProvider: { ["zh-Hans-CN"] }
        )
        appearance.setLanguagePreference(.zhHans)
        let shortcuts = AppShortcuts(language: .zhHans) { _ in }
        let nav = SettingsNavigationModel(selectedPage: .agents)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsLayout.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = SettingsRootView(
            coordinator: coord,
            appearance: appearance,
            shortcuts: shortcuts,
            permissionState: AccessibilityPermissionState { true },
            navigationModel: nav,
            onCommand: { _ in },
            onClose: { [weak window] in window?.orderOut(nil) }
        )
        window.orderFrontRegardless()
        defer {
            (window.contentView as? SettingsRootView)?.stopObserving()
            window.orderOut(nil)
            shortcuts.stop()
            if NSApplication.shared.responds(to: setEnhanced) {
                _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: wasEnhanced))
            }
            try? FileManager.default.removeItem(at: dir)
        }
        try await flushAppKitUpdates()

        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathStatus, in: window) == "installed=false;onPath=false;conflict=false")
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == AXID.Settings.cliPathInstall }, in: window))
        try await flushAppKitUpdates()
        #expect(coord.cliPathInstallFailure != nil)
        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathError, in: window) != nil)

        let stableCLI = AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: stableCLI, permissions: 0o755)
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == AXID.Settings.cliPathInstall }, in: window))
        try await flushAppKitUpdates()

        let symlinkURL = localBin.appendingPathComponent("coding-rewind", isDirectory: false)
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path)
        #expect(destination == stableCLI.standardizedFileURL.path)
        #expect(coord.cliPathInstallFailure == nil)
        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathStatus, in: window) == "installed=true;onPath=false;conflict=false")
        for profile in [".zshrc", ".bashrc", ".bash_profile", ".profile"] {
            #expect(!FileManager.default.fileExists(atPath: fakeHome.appendingPathComponent(profile).path))
        }

        coord.environment["PATH"] = "\(localBin.path):/usr/bin:/bin"
        try await flushAppKitUpdates()
        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathStatus, in: window) == "installed=true;onPath=true;conflict=false")

        appearance.setLanguagePreference(.en)
        coord.setLanguage(.en)
        try await flushAppKitUpdates()
        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathStatus, in: window) == "installed=true;onPath=true;conflict=false")

        try FileManager.default.removeItem(at: symlinkURL)
        try AtomicFile.writeUTF8("external-binary", to: symlinkURL, permissions: 0o755)
        #expect(pressAIAXButton(matching: { aiAXIdentifier($0) == AXID.Settings.cliPathInstall }, in: window))
        try await flushAppKitUpdates()
        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathStatus, in: window) == "installed=false;onPath=true;conflict=true")
        #expect(coord.cliPathInstallFailure != nil)
        #expect(aiAXValue(forIdentifier: AXID.Settings.cliPathError, in: window) != nil)
        #expect(try String(contentsOf: symlinkURL, encoding: .utf8) == "external-binary")

        let sampleStatuses = [
            CLIPathInstallStatus(installed: false, symlinkPath: symlinkURL.path, targetPath: nil, onPath: false, conflict: false, conflictReason: nil),
            CLIPathInstallStatus(installed: true, symlinkPath: symlinkURL.path, targetPath: stableCLI.path, onPath: false, conflict: false, conflictReason: nil),
            CLIPathInstallStatus(installed: true, symlinkPath: symlinkURL.path, targetPath: stableCLI.path, onPath: true, conflict: false, conflictReason: nil),
            CLIPathInstallStatus(installed: false, symlinkPath: symlinkURL.path, targetPath: nil, onPath: true, conflict: true, conflictReason: "occupied")
        ]
        let sampleErrors: [CLIPathInstallError] = [
            .conflict(path: symlinkURL.path, reason: "occupied"),
            .missingSourceBinary(path: stableCLI.path),
            .invalidTargetDirectory("bad"),
            .ioError("EIO")
        ]
        for lang in AppLanguage.allCases {
            #expect(!AppStrings.cliPathRowTitle(in: lang).isEmpty)
            #expect(!AppStrings.cliPathRowTitle(in: lang).contains("—"))
            for status in sampleStatuses {
                for text in [
                    AppStrings.cliPathStatusHelp(status, in: lang),
                    AppStrings.cliPathInstallButton(status: status, in: lang)
                ] {
                    #expect(!text.isEmpty)
                    #expect(!text.contains("—"))
                }
            }
            for err in sampleErrors {
                let text = AppStrings.cliPathErrorMessage(err, in: lang)
                #expect(!text.isEmpty)
                #expect(!text.contains("—"))
            }
        }
    }
}
