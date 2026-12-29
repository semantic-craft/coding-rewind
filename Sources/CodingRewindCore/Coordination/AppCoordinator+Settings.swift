// SPDX-License-Identifier: MIT

import Foundation

extension AppCoordinator {
    public var connectionSettings: ConnectionSettingsState {
        ConnectionSettingsState(paths: paths, environment: environment)
    }

    public func saveCredentials(memosURL: String, token: String) throws {
        let settings = connectionSettings
        if !settings.isURLManaged {
            try paths.saveMemosURLString(memosURL)
        }
        if !settings.isTokenManaged && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try KeychainTokenStore.saveToken(token, environment: environment)
            try? KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
            environment.removeValue(forKey: KeychainTokenStore.disableKeychainFallbackEnvironmentKey)
        }
        setBanner(.savedConnectionSettings, isError: false)
    }

    /// Saves the settings first, then probes the server only when both a URL and an access token exist.
    public func saveAndVerifyConnection(memosURL: String, token: String) async throws -> ConnectionCheckOutcome {
        try saveCredentials(memosURL: memosURL, token: token)
        guard let baseURL = paths.resolveMemosBaseURL(environment: environment) else {
            return .localOnly
        }
        guard let accessToken = KeychainTokenStore.resolveToken(environment: environment) else {
            return .missingToken
        }
        do {
            try await memosClient.verifyConnection(baseURL: baseURL, token: accessToken)
        } catch {
            return .failed((error as? RewindError) ?? .networkFailure(error.localizedDescription))
        }
        await refresh()
        return .verified
    }

    public var isAIAccessManagedByEnvironment: Bool {
        paths.isAIAccessManagedByEnvironment(environment: environment)
    }

    public var isMCPBinaryInstalled: Bool {
        _ = mcpBinaryStateRevision
        return FileManager.default.isExecutableFile(
            atPath: AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL).path
        )
    }

    public var mcpServiceStatusText: String {
        L10n.mcpServiceStatusSummary(
            isInstalled: isMCPBinaryInstalled,
            mode: aiAccessMode,
            in: language
        )
    }

    public func setAIAccessMode(_ mode: AIAccessMode) {
        guard !isAIAccessManagedByEnvironment else {
            aiAccessMode = paths.resolveAIAccessMode(environment: environment)
            setBanner(.aiAccessManagedByEnvironment, isError: false)
            return
        }
        do {
            try paths.saveAIAccessMode(mode)
            aiAccessMode = mode
            refreshUneditedConversationDraftIfNeeded()
            setBanner(.savedAIAccessMode(mode), isError: false)
        } catch {
            setErrorBanner(error)
        }
    }

    public func mcpClientConfigurationJSON() -> String {
        StoragePaths.standardMCPConfigurationJSON(
            executablePath: AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL).path
        )
    }

    public var isAntigravityPluginInstalled: Bool {
        _ = mcpBinaryStateRevision
        return AntigravityIntegration.hasInstalledArtifacts(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
    }

    public func refreshAntigravityDiagnostics() {
        if let provider = antigravityDiagnosticsProvider {
            antigravityDiagnostics = provider(environment)
        } else {
            antigravityDiagnostics = AntigravityIntegration.inspectRuntimeDiagnostics(environment: environment)
        }
    }

    public func refreshCLIPathStatus() {
        cliPathStatus = CLIPathInstaller.status(
            targetDir: cliPathTargetDirectory,
            allowedDataDirURL: paths.dataDirectoryURL,
            environment: environment
        )
        if !cliPathStatus.conflict {
            cliPathInstallFailure = nil
        }
    }

    @discardableResult
    public func installCLIOnPath(sourceBinary: URL? = nil) -> CLIPathInstallResult? {
        defer { mcpBinaryStateRevision &+= 1 }
        do {
            let resolvedSource: URL?
            if let sourceBinary {
                resolvedSource = sourceBinary
            } else {
                let stableBin = AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL)
                if FileManager.default.isExecutableFile(atPath: stableBin.path) {
                    resolvedSource = stableBin
                } else {
                    let bundleURL = Bundle.main.bundleURL
                    let bundledCLI = bundleURL
                        .appendingPathComponent("Contents/Helpers", isDirectory: true)
                        .appendingPathComponent(CLIPathInstaller.commandName, isDirectory: false)
                    if bundleURL.pathExtension.lowercased() == "app",
                       FileManager.default.isExecutableFile(atPath: bundledCLI.path) {
                        try AntigravityIntegration.stageCLIBinary(
                            sourceCLIBinaryURL: bundledCLI,
                            in: paths.dataDirectoryURL
                        )
                        resolvedSource = stableBin
                    } else {
                        resolvedSource = nil
                    }
                }
            }
            let result = try CLIPathInstaller.install(
                targetDir: cliPathTargetDirectory,
                sourceBinary: resolvedSource,
                allowedDataDirURL: paths.dataDirectoryURL,
                environment: environment
            )
            cliPathInstallFailure = nil
            refreshCLIPathStatus()
            return result
        } catch let installError as CLIPathInstallError {
            cliPathStatus = CLIPathInstaller.status(
                targetDir: cliPathTargetDirectory,
                allowedDataDirURL: paths.dataDirectoryURL,
                environment: environment
            )
            cliPathInstallFailure = installError
            return nil
        } catch {
            cliPathStatus = CLIPathInstaller.status(
                targetDir: cliPathTargetDirectory,
                allowedDataDirURL: paths.dataDirectoryURL,
                environment: environment
            )
            cliPathInstallFailure = .ioError(error.localizedDescription)
            return nil
        }
    }

    public func refreshAllSettingsState() {
        aiAccessMode = paths.resolveAIAccessMode(environment: environment)
        refreshCLIPathStatus()
        refreshPluginStatus()
        refreshDSHPluginStatus()
        refreshAntigravityDiagnostics()
    }

    public func refreshDSHPluginStatus() {
        lastDSHPluginInstallFailureNotice = nil
        let reasons = DSHIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            dshHomeURL: paths.dshHomeDirectoryURL,
            dshBinaryURL: dshBinaryURLProvider()
        )
        if reasons.isEmpty {
            dshPluginStatusText = L10n.dshPluginInstalledSummary(in: language)
        } else {
            dshPluginStatusText = L10n.dshPluginNeedsRepairSummary(firstReason: reasons.first, in: language)
        }
    }

    public func recordDSHPluginInstallResult(success: Bool, detail: String? = nil) {
        if success {
            lastDSHPluginInstallFailureNotice = nil
            let reasons = DSHIntegration.repairReasons(
                dataDirectoryURL: paths.dataDirectoryURL,
                dshHomeURL: paths.dshHomeDirectoryURL,
                dshBinaryURL: dshBinaryURLProvider()
            )
            if reasons.isEmpty {
                dshPluginStatusText = L10n.dshPluginInstallRestartHint(in: language)
                setBanner(.dshPluginInstalled, isError: false)
            } else {
                dshPluginStatusText = L10n.dshPluginNeedsRepairSummary(firstReason: reasons.first, in: language)
                setBanner(.dshPluginNeedsRepair(reasons.first), isError: false)
            }
        } else {
            let notice: BannerNotice = .dshPluginInstallFailedMessage(detail ?? "")
            lastDSHPluginInstallFailureNotice = notice
            dshPluginStatusText = L10n.banner(notice, in: language)
            setBanner(notice, isError: true)
        }
    }

    public func recordDSHPluginInstallFailure(_ error: any Error) {
        let notice: BannerNotice
        if let rewindError = error as? RewindError {
            notice = .dshPluginInstallFailedRewind(rewindError)
        } else {
            notice = .dshPluginInstallFailedMessage(error.localizedDescription)
        }
        lastDSHPluginInstallFailureNotice = notice
        dshPluginStatusText = L10n.banner(notice, in: language)
        setBanner(notice, isError: true)
    }

    public func installOrRepairPlugin(
        sourceCLIBinaryURL: URL? = nil,
        sourceSidecarURL: URL? = nil,
        sourcePaneDirectoryURL: URL? = nil
    ) {
        defer { mcpBinaryStateRevision &+= 1 }
        do {
            try AntigravityIntegration.installOrRepair(
                dataDirectoryURL: paths.dataDirectoryURL,
                configDirectoryURL: paths.antigravityConfigDirectoryURL,
                sourceCLIBinaryURL: sourceCLIBinaryURL,
                sourceSidecarBinaryURL: sourceSidecarURL,
                sourcePaneDirectoryURL: sourcePaneDirectoryURL,
                language: language
            )
            lastPluginInstallFailureNotice = nil
            let reasons = AntigravityIntegration.repairReasons(
                dataDirectoryURL: paths.dataDirectoryURL,
                configDirectoryURL: paths.antigravityConfigDirectoryURL
            )
            if reasons.isEmpty {
                pluginStatusText = L10n.pluginInstalledSummary(in: language)
                setBanner(.pluginInstalled, isError: false)
            } else {
                pluginStatusText = L10n.pluginNeedsRepairSummary(firstReason: reasons.first, in: language)
                setBanner(.pluginNeedsRepair(reasons.first), isError: false)
            }
            refreshAntigravityDiagnostics()
            refreshCLIPathStatus()
        } catch {
            let notice: BannerNotice
            if let rewindError = error as? RewindError {
                notice = .pluginInstallFailedRewind(rewindError)
            } else {
                notice = .pluginInstallFailedMessage(error.localizedDescription)
            }
            lastPluginInstallFailureNotice = notice
            pluginStatusText = L10n.banner(notice, in: language)
            setBanner(notice, isError: true)
        }
    }

    public func uninstallAntigravityPlugin(purgeData: Bool = false) {
        defer { mcpBinaryStateRevision &+= 1 }
        do {
            try AntigravityIntegration.uninstall(
                dataDirectoryURL: paths.dataDirectoryURL,
                configDirectoryURL: paths.antigravityConfigDirectoryURL,
                purgeData: purgeData
            )
            lastPluginInstallFailureNotice = nil
            refreshPluginStatus()
            refreshAntigravityDiagnostics()
            setBanner(.pluginUninstalled, isError: false)
        } catch {
            let notice: BannerNotice
            if let rewindError = error as? RewindError {
                notice = .pluginUninstallFailedRewind(rewindError)
            } else {
                notice = .pluginUninstallFailedMessage(error.localizedDescription)
            }
            lastPluginInstallFailureNotice = notice
            pluginStatusText = L10n.banner(notice, in: language)
            setBanner(notice, isError: true)
        }
    }

    public func refreshPluginStatus() {
        mcpBinaryStateRevision &+= 1
        aiAccessMode = paths.resolveAIAccessMode(environment: environment)
        lastPluginInstallFailureNotice = nil
        let reasons = AntigravityIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
        if reasons.isEmpty {
            pluginStatusText = L10n.pluginInstalledSummary(in: language)
        } else {
            pluginStatusText = L10n.pluginNeedsRepairSummary(firstReason: reasons.first, in: language)
        }
    }
}
