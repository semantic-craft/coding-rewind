// SPDX-License-Identifier: MIT
// Stable binary staging into Application Support/CodingRewind/bin/ adapted from wxtsky/CodeIsland (MIT).

import Darwin
import Foundation

public struct NodeRuntimeInfo: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        case systemNode
        case antigravityBundledAgyNode
    }

    public let executableURL: URL
    public let version: String
    public let source: Source

    public init(executableURL: URL, version: String, source: Source) {
        self.executableURL = executableURL
        self.version = version
        self.source = source
    }
}

public struct AntigravityRuntimeDiagnostics: Equatable, Sendable {
    public let nodeRuntime: NodeRuntimeInfo?
    public let nodeRequirementSatisfied: Bool
    public let devToolsPortFileURL: URL
    public let devToolsPortDetected: Bool
    public let manualLaunchCommand: String

    public init(
        nodeRuntime: NodeRuntimeInfo?,
        nodeRequirementSatisfied: Bool,
        devToolsPortFileURL: URL,
        devToolsPortDetected: Bool,
        manualLaunchCommand: String
    ) {
        self.nodeRuntime = nodeRuntime
        self.nodeRequirementSatisfied = nodeRequirementSatisfied
        self.devToolsPortFileURL = devToolsPortFileURL
        self.devToolsPortDetected = devToolsPortDetected
        self.manualLaunchCommand = manualLaunchCommand
    }
}

public enum AntigravityIntegration {
    public static let pluginName = "coding-rewind"
    public static let pluginDisplayName = "Coding Rewind"
    public static let pluginLogoRelativePath = "assets/logo.svg"
    public static let pluginVersion = "0.13.0"
    public static let minimumNodeVersion: (major: Int, minor: Int) = (major: 22, minor: 13)
    public static let manualCDPStartupCommand = "open -a Antigravity --args --remote-debugging-port=0"
    public static let pluginLogoSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="128" height="128" viewBox="0 0 128 128" fill="none" role="img" aria-label="Coding Rewind">
      <defs>
        <linearGradient id="cr-bg" x1="16" y1="10" x2="112" y2="118" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stop-color="#1CA491"/>
          <stop offset="52%" stop-color="#0D766A"/>
          <stop offset="100%" stop-color="#054A44"/>
        </linearGradient>
        <radialGradient id="cr-sheen" cx="28%" cy="18%" r="68%">
          <stop offset="0%" stop-color="#5EEAD4" stop-opacity="0.24"/>
          <stop offset="100%" stop-color="#5EEAD4" stop-opacity="0"/>
        </radialGradient>
        <linearGradient id="cr-rim" x1="64" y1="10" x2="64" y2="118" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.34"/>
          <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0.07"/>
        </linearGradient>
        <linearGradient id="cr-card" x1="28" y1="28" x2="98" y2="98" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stop-color="#FFFDF7"/>
          <stop offset="100%" stop-color="#EFE8D4"/>
        </linearGradient>
        <linearGradient id="cr-fold" x1="80" y1="30" x2="100" y2="50" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stop-color="#FCD34D"/>
          <stop offset="100%" stop-color="#F59E0B"/>
        </linearGradient>
        <linearGradient id="cr-ink" x1="40" y1="46" x2="86" y2="85" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stop-color="#0A7367"/>
          <stop offset="100%" stop-color="#054F47"/>
        </linearGradient>
        <filter id="cr-shadow" x="16" y="22" width="96" height="90" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB">
          <feDropShadow dx="0" dy="3.5" stdDeviation="3.5" flood-color="#022B27" flood-opacity="0.34"/>
        </filter>
      </defs>
      <path d="M37 10 H91 C109.5 10 118 18.5 118 37 V91 C118 109.5 109.5 118 91 118 H37 C18.5 118 10 109.5 10 91 V37 C10 18.5 18.5 10 37 10 Z" fill="url(#cr-bg)"/>
      <path d="M37 10 H91 C109.5 10 118 18.5 118 37 V91 C118 109.5 109.5 118 91 118 H37 C18.5 118 10 109.5 10 91 V37 C10 18.5 18.5 10 37 10 Z" fill="url(#cr-sheen)"/>
      <path d="M37.5 11 H90.5 C108.5 11 117 19.5 117 37.5 V90.5 C117 108.5 108.5 117 90.5 117 H37.5 C19.5 117 11 108.5 11 90.5 V37.5 C11 19.5 19.5 11 37.5 11 Z" stroke="url(#cr-rim)" stroke-width="1.5"/>
      <g filter="url(#cr-shadow)">
        <path d="M38 30 H80 L100 50 V85 C100 91.6 94.6 97 88 97 H38 C31.4 97 26 91.6 26 85 V42 C26 35.4 31.4 30 38 30 Z" fill="url(#cr-card)"/>
        <path d="M81 49 L100 50 V55 L82.5 52 Z" fill="#064A43" fill-opacity="0.11"/>
        <path d="M80 30 V44.5 C80 47.5 82.5 50 85.5 50 H100 Z" fill="url(#cr-fold)"/>
      </g>
      <path d="M51.5 47.5 L40 58 L51.5 68.5" stroke="url(#cr-ink)" stroke-width="7.8" stroke-linecap="round" stroke-linejoin="round"/>
      <path d="M43 58 H72 C80 58 85.5 63.3 85.5 70.5 C85.5 77.7 80 83 72 83 H47" stroke="url(#cr-ink)" stroke-width="7.8" stroke-linecap="round" stroke-linejoin="round"/>
    </svg>
    """ + "\n"

    public enum Status: Equatable, Sendable {
        case installed(pluginDirectoryURL: URL)
        case needsInstallOrRepair(reasons: [String])
    }

    public static func isSupportedNodeVersion(_ raw: String) -> Bool {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        let coreVersion = trimmed.prefix { $0 != "-" && $0 != "+" }
        let parts = coreVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 && parts.count <= 3 else { return false }
        for part in parts {
            guard !part.isEmpty,
                  part.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
                return false
            }
        }
        guard let major = Int(parts[0]), let minor = Int(parts[1]) else {
            return false
        }
        if major > minimumNodeVersion.major {
            return true
        }
        return major == minimumNodeVersion.major && minor >= minimumNodeVersion.minor
    }

    public static func resolveNodeRuntime(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        versionRunner: ((URL) -> String?)? = nil
    ) -> NodeRuntimeInfo? {
        inspectNodeCandidates(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL,
            versionRunner: versionRunner
        ).supported
    }

    public static func inspectRuntimeDiagnostics(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        versionRunner: ((URL) -> String?)? = nil
    ) -> AntigravityRuntimeDiagnostics {
        let inspected = inspectNodeCandidates(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL,
            versionRunner: versionRunner
        )
        let portFileURL = devToolsPortFileURL(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL
        )
        return AntigravityRuntimeDiagnostics(
            nodeRuntime: inspected.supported ?? inspected.firstDetected,
            nodeRequirementSatisfied: inspected.supported != nil,
            devToolsPortFileURL: portFileURL,
            devToolsPortDetected: hasValidDevToolsPortFile(at: portFileURL),
            manualLaunchCommand: manualCDPStartupCommand
        )
    }

    private static func inspectNodeCandidates(
        environment: [String: String],
        homeDirectoryURL: URL,
        versionRunner: ((URL) -> String?)?
    ) -> (supported: NodeRuntimeInfo?, firstDetected: NodeRuntimeInfo?) {
        let fm = FileManager.default
        let runner = versionRunner ?? readNodeVersion(at:)
        var candidates: [(url: URL, source: NodeRuntimeInfo.Source)] = []
        var seenPaths: Set<String> = []

        func appendCandidate(_ url: URL, source: NodeRuntimeInfo.Source) {
            let standardized = url.standardizedFileURL
            if seenPaths.insert(standardized.path).inserted {
                candidates.append((standardized, source))
            }
        }

        if let rawPath = environment["PATH"], !rawPath.isEmpty {
            for rawDir in rawPath.split(separator: ":") {
                let dir = String(rawDir).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { continue }
                let expanded = (dir as NSString).expandingTildeInPath
                let candidate = URL(fileURLWithPath: expanded, isDirectory: true)
                    .appendingPathComponent("node", isDirectory: false)
                appendCandidate(candidate, source: .systemNode)
            }
        }
        appendCandidate(URL(fileURLWithPath: "/opt/homebrew/bin/node", isDirectory: false), source: .systemNode)
        appendCandidate(URL(fileURLWithPath: "/usr/local/bin/node", isDirectory: false), source: .systemNode)
        appendCandidate(
            homeDirectoryURL.standardizedFileURL
                .appendingPathComponent("Library/Application Support/Antigravity/bin/agy-node", isDirectory: false),
            source: .antigravityBundledAgyNode
        )

        var firstDetected: NodeRuntimeInfo?
        for candidate in candidates {
            guard fm.isExecutableFile(atPath: candidate.url.path),
                  let rawVersion = runner(candidate.url) else {
                continue
            }
            let cleanedVersion = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedVersion.isEmpty else { continue }
            let info = NodeRuntimeInfo(
                executableURL: candidate.url,
                version: cleanedVersion,
                source: candidate.source
            )
            if firstDetected == nil {
                firstDetected = info
            }
            if isSupportedNodeVersion(cleanedVersion) {
                return (info, firstDetected)
            }
        }
        return (nil, firstDetected)
    }

    private static func readNodeVersion(at executableURL: URL) -> String? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--version"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(2.0)
        while process.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return nil
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private static func devToolsPortFileURL(
        environment: [String: String],
        homeDirectoryURL: URL
    ) -> URL {
        for key in ["ANTIGRAVITY_CDP_PORT_FILE", "AGY_BROWSER_ACTIVE_PORT_FILE"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                let expanded = (raw as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded, isDirectory: false).standardizedFileURL
            }
        }
        if let rawUserDataDir = environment["ANTIGRAVITY_USER_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawUserDataDir.isEmpty {
            let expanded = (rawUserDataDir as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("DevToolsActivePort", isDirectory: false)
                .standardizedFileURL
        }
        return homeDirectoryURL.standardizedFileURL
            .appendingPathComponent("Library/Application Support/Antigravity/DevToolsActivePort", isDirectory: false)
    }

    private static func hasValidDevToolsPortFile(at url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        let firstLine = text.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !firstLine.isEmpty,
              firstLine.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let port = Int(firstLine),
              port > 0 && port <= 65535 else {
            return false
        }
        return true
    }

    private static func isAllowedPaneNodeCommand(_ command: String, fileManager: FileManager = .default) -> Bool {
        if command == "node" {
            return true
        }
        guard command.hasPrefix("/"),
              command.hasSuffix("/node") || command.hasSuffix("/agy-node") else {
            return false
        }
        return fileManager.isExecutableFile(atPath: command)
    }

    public static func stableSidecarBinaryURL(in dataDirectoryURL: URL) -> URL {
        dataDirectoryURL.standardizedFileURL.appendingPathComponent("bin/coding-rewind-sidecar")
    }

    public static func stableCLIBinaryURL(in dataDirectoryURL: URL) -> URL {
        dataDirectoryURL.standardizedFileURL
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("coding-rewind", isDirectory: false)
    }

    public static func stablePaneDirectoryURL(in dataDirectoryURL: URL) -> URL {
        dataDirectoryURL.standardizedFileURL.appendingPathComponent("antigravity-pane", isDirectory: true)
    }

    public static func isValidSourcePaneDirectory(
        _ directoryURL: URL?,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let directoryURL else { return false }
        let mainURL = directoryURL.standardizedFileURL.appendingPathComponent("main.mjs", isDirectory: false)
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: mainURL.path, isDirectory: &isDir) && !isDir.boolValue
    }

    package static func canonicalURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        var current = standardized
        var trailingComponents: [String] = []
        while true {
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var result = URL(fileURLWithPath: String(cString: resolved))
                for component in trailingComponents.reversed() {
                    result.appendPathComponent(component)
                }
                return result.standardizedFileURL
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return standardized
            }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }
    }

    private static func isStrictAncestor(_ ancestor: URL, of descendant: URL) -> Bool {
        let ancestorPath = ancestor.standardizedFileURL.path
        let descendantPath = descendant.standardizedFileURL.path
        guard ancestorPath != descendantPath else { return false }
        if ancestorPath == "/" {
            return descendantPath.hasPrefix("/")
        }
        return descendantPath.hasPrefix(ancestorPath + "/")
    }

    private static func isDisallowedPanePath(_ url: URL) -> Bool {
        let candidates = [url.standardizedFileURL.path, canonicalURL(url).path]
        return candidates.contains { $0.contains("/.build/") || $0.hasSuffix("/.build") }
    }

    public static func stagePaneDirectory(
        sourcePaneDirectoryURL: URL?,
        in dataDirectoryURL: URL
    ) throws {
        try stagePaneDirectory(
            sourcePaneDirectoryURL: sourcePaneDirectoryURL,
            in: dataDirectoryURL,
            swapHandler: { from, to in
                rename(from.path, to.path) == 0 ? 0 : errno
            }
        )
    }

    package static func stagePaneDirectory(
        sourcePaneDirectoryURL: URL?,
        in dataDirectoryURL: URL,
        swapHandler: (_ from: URL, _ to: URL) -> Int32
    ) throws {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let destPane = stablePaneDirectoryURL(in: resolvedData)
        guard !isDisallowedPanePath(resolvedData), !isDisallowedPanePath(destPane) else {
            throw RewindError.ioError("Refusing to install antigravity-pane inside transient .build/ path")
        }
        guard let sourcePane = sourcePaneDirectoryURL?.standardizedFileURL else {
            return
        }
        guard isValidSourcePaneDirectory(sourcePane, fileManager: fm) else {
            throw RewindError.ioError("Missing antigravity-pane/main.mjs in source directory")
        }
        let canonicalSource = canonicalURL(sourcePane)
        let canonicalDest = canonicalURL(destPane)
        guard !isStrictAncestor(canonicalSource, of: canonicalDest),
              !isStrictAncestor(canonicalDest, of: canonicalSource) else {
            throw RewindError.ioError("Refusing to stage antigravity-pane when source and destination overlap")
        }
        if canonicalSource == canonicalDest {
            var info = stat()
            guard lstat(destPane.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw RewindError.ioError("Unsafe antigravity-pane directory")
            }
            _ = chmod(destPane.path, 0o700)
            return
        }

        try fm.createDirectory(at: resolvedData, withIntermediateDirectories: true)
        var destInfo = stat()
        if lstat(destPane.path, &destInfo) == 0, (destInfo.st_mode & S_IFMT) != S_IFDIR {
            throw RewindError.ioError("Refusing to overwrite non-directory antigravity-pane path")
        }

        let skippedDirectories: Set<String> = ["test", "tests", ".git", "node_modules"]
        var relativeFiles: [String] = []
        try collectPaneFiles(
            in: sourcePane,
            relativePrefix: "",
            skippedDirectories: skippedDirectories,
            into: &relativeFiles
        )

        let staging = resolvedData.appendingPathComponent(".antigravity-pane-stage-\(UUID().uuidString.lowercased())", isDirectory: true)
        let backup = resolvedData.appendingPathComponent(".antigravity-pane-backup-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        _ = chmod(staging.path, 0o700)
        do {
            for rel in relativeFiles {
                let src = sourcePane.appendingPathComponent(rel, isDirectory: false)
                let dst = staging.appendingPathComponent(rel, isDirectory: false)
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try Data(contentsOf: src)
                try AtomicFile.writeData(data, to: dst, permissions: 0o644)
            }
            var existingDestInfo = stat()
            if lstat(destPane.path, &existingDestInfo) == 0 {
                let backupCode = swapHandler(destPane, backup)
                guard backupCode == 0 else {
                    throw RewindError.ioError("Failed to prepare antigravity-pane replacement errno=\(backupCode)")
                }
                let replaceCode = swapHandler(staging, destPane)
                if replaceCode != 0 {
                    var partialInfo = stat()
                    if lstat(destPane.path, &partialInfo) == 0 {
                        try? fm.removeItem(at: destPane)
                    }
                    _ = rename(backup.path, destPane.path)
                    throw RewindError.ioError("Failed to replace antigravity-pane errno=\(replaceCode)")
                }
                try? fm.removeItem(at: backup)
            } else {
                let stageCode = swapHandler(staging, destPane)
                guard stageCode == 0 else {
                    throw RewindError.ioError("Failed to stage antigravity-pane errno=\(stageCode)")
                }
            }
            _ = chmod(destPane.path, 0o700)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private static func collectPaneFiles(
        in directory: URL,
        relativePrefix: String,
        skippedDirectories: Set<String>,
        into result: inout [String]
    ) throws {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { continue }
            let name = entry.lastPathComponent
            let rel = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            if values.isDirectory == true {
                if skippedDirectories.contains(name) { continue }
                try collectPaneFiles(
                    in: entry,
                    relativePrefix: rel,
                    skippedDirectories: skippedDirectories,
                    into: &result
                )
            } else if values.isRegularFile == true {
                result.append(rel)
            }
        }
    }

    public static func refreshPaneDirectoryIfInstalled(
        sourcePaneDirectoryURL: URL?,
        in dataDirectoryURL: URL,
        configDirectoryURL: URL
    ) throws {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let destPane = stablePaneDirectoryURL(in: resolvedData)
        guard !isDisallowedPanePath(resolvedData), !isDisallowedPanePath(destPane) else {
            throw RewindError.ioError("Refusing to install antigravity-pane inside transient .build/ path")
        }
        let paneSidecar = configDirectoryURL.standardizedFileURL
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
            .appendingPathComponent("sidecars/pane/sidecar.json", isDirectory: false)
        guard fm.fileExists(atPath: destPane.path) || fm.fileExists(atPath: paneSidecar.path) else {
            return
        }
        guard let sourcePane = sourcePaneDirectoryURL?.standardizedFileURL,
              isValidSourcePaneDirectory(sourcePane, fileManager: fm) else {
            return
        }
        try stagePaneDirectory(sourcePaneDirectoryURL: sourcePane, in: resolvedData)
    }

    public static func stageCLIBinary(
        sourceCLIBinaryURL: URL?,
        in dataDirectoryURL: URL
    ) throws {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let destCLI = stableCLIBinaryURL(in: resolvedData)
        guard !destCLI.path.contains("/.build/") else {
            throw RewindError.ioError("Refusing to install coding-rewind inside transient .build/ path")
        }
        let binDir = destCLI.deletingLastPathComponent()
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)

        let retiredBridge = binDir.appendingPathComponent("memos-mcp-bridge.sh", isDirectory: false)
        if fm.fileExists(atPath: retiredBridge.path) {
            try? fm.removeItem(at: retiredBridge)
        }

        if let sourceCLI = sourceCLIBinaryURL?.standardizedFileURL,
           sourceCLI != destCLI,
           fm.isExecutableFile(atPath: sourceCLI.path) {
            try AtomicFile.writeData(Data(contentsOf: sourceCLI), to: destCLI, permissions: 0o755)
            _ = chmod(destCLI.path, 0o755)
        }
    }

    public static func refreshSidecarBinaryIfInstalled(
        sourceSidecarBinaryURL: URL?,
        in dataDirectoryURL: URL,
        configDirectoryURL: URL
    ) throws {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let destSidecar = stableSidecarBinaryURL(in: resolvedData)
        guard !destSidecar.path.contains("/.build/") else {
            throw RewindError.ioError("Refusing to install sidecar inside transient .build/ path")
        }
        let pluginDir = configDirectoryURL.standardizedFileURL
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        guard fm.fileExists(atPath: destSidecar.path) || fm.fileExists(atPath: pluginDir.path) else {
            return
        }
        guard let sourceSidecar = sourceSidecarBinaryURL?.standardizedFileURL,
              sourceSidecar != destSidecar,
              fm.isExecutableFile(atPath: sourceSidecar.path) else {
            return
        }
        try fm.createDirectory(at: destSidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicFile.writeData(Data(contentsOf: sourceSidecar), to: destSidecar, permissions: 0o755)
        _ = chmod(destSidecar.path, 0o755)
    }

    public static func suggestedPrompts(in language: AppLanguage = .zhHans) -> [String] {
        L10n.suggestedPrompts(in: language)
    }

    @discardableResult
    public static func installOrRepair(
        dataDirectoryURL: URL,
        configDirectoryURL: URL,
        sourceCLIBinaryURL: URL? = nil,
        sourceSidecarBinaryURL: URL? = nil,
        sourcePaneDirectoryURL: URL? = nil,
        language: AppLanguage = .zhHans,
        nodeCommandOverride: String? = nil
    ) throws -> URL {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let resolvedConfig = configDirectoryURL.standardizedFileURL
        try stageCLIBinary(sourceCLIBinaryURL: sourceCLIBinaryURL, in: resolvedData)
        guard fm.isExecutableFile(atPath: stableCLIBinaryURL(in: resolvedData).path) else {
            let detail = language == .en
                ? "Missing coding-rewind; install the plugin from a packaged app bundle"
                : "缺少 coding-rewind，请用完整应用包安装插件"
            throw RewindError.ioError(detail)
        }
        let binDir = resolvedData.appendingPathComponent("bin", isDirectory: true)

        let retiredActiveTurn = resolvedData.appendingPathComponent("active_turn.json")
        if fm.fileExists(atPath: retiredActiveTurn.path) {
            try? fm.removeItem(at: retiredActiveTurn)
        }
        let retiredHook = binDir.appendingPathComponent("coding-rewind-hook")
        if fm.fileExists(atPath: retiredHook.path) {
            try? fm.removeItem(at: retiredHook)
        }

        let destSidecar = stableSidecarBinaryURL(in: resolvedData)
        guard !destSidecar.path.contains("/.build/") else {
            throw RewindError.ioError("Refusing to install sidecar inside transient .build/ path")
        }
        if let source = sourceSidecarBinaryURL?.standardizedFileURL, source != destSidecar,
           fm.isExecutableFile(atPath: source.path) {
            try AtomicFile.writeData(Data(contentsOf: source), to: destSidecar, permissions: 0o755)
        }
        guard fm.isExecutableFile(atPath: destSidecar.path) else {
            let detail = language == .en
                ? "Missing coding-rewind-sidecar; install the plugin from a packaged app bundle"
                : "缺少 coding-rewind-sidecar，请用完整应用包安装插件"
            throw RewindError.ioError(detail)
        }
        _ = try ConversationHandoffStore(dataDirectoryURL: resolvedData)

        let destPane = stablePaneDirectoryURL(in: resolvedData)
        if sourcePaneDirectoryURL != nil {
            try stagePaneDirectory(sourcePaneDirectoryURL: sourcePaneDirectoryURL, in: resolvedData)
        }
        let hasPane = isValidSourcePaneDirectory(destPane, fileManager: fm)
        if hasPane {
            _ = try AntigravityActionStore(dataDirectoryURL: resolvedData)
        }

        let pluginDir = resolvedConfig
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        let skillDir = pluginDir
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("rewind", isDirectory: true)
        try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)

        for legacyRel in ["mcp_config.json", "bin"] {
            let legacyURL = pluginDir.appendingPathComponent(legacyRel)
            if fm.fileExists(atPath: legacyURL.path) {
                try? fm.removeItem(at: legacyURL)
            }
        }

        let configURL = resolvedConfig.appendingPathComponent("config.json")
        var config: [String: Any] = [:]
        if fm.fileExists(atPath: configURL.path) {
            guard let decoded = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any] else {
                let detail = language == .en
                    ? "Antigravity config.json must be a JSON object; configuration left unchanged"
                    : "Antigravity config.json 必须是 JSON 对象，未改写配置"
                throw RewindError.ioError(detail)
            }
            config = decoded
        }
        guard config["sidecars"] == nil || config["sidecars"] is [String: Any] else {
            let detail = language == .en
                ? "Invalid Antigravity sidecars configuration type; configuration left unchanged"
                : "Antigravity sidecars 配置类型无效，未改写配置"
            throw RewindError.ioError(detail)
        }
        var sidecars = config["sidecars"] as? [String: Any] ?? [:]
        guard sidecars["coding-rewind/launcher"] == nil || sidecars["coding-rewind/launcher"] is [String: Any] else {
            let detail = language == .en
                ? "Invalid Antigravity launcher configuration type; configuration left unchanged"
                : "Antigravity launcher 配置类型无效，未改写配置"
            throw RewindError.ioError(detail)
        }
        if hasPane {
            guard sidecars["coding-rewind/pane"] == nil || sidecars["coding-rewind/pane"] is [String: Any] else {
                let detail = language == .en
                    ? "Invalid Antigravity pane configuration type; configuration left unchanged"
                    : "Antigravity pane 配置类型无效，未改写配置"
                throw RewindError.ioError(detail)
            }
        }

        try writePluginManifest(to: pluginDir, language: language)
        try writePluginLogo(to: pluginDir)
        try writeSkillFile(to: pluginDir)
        let sidecarDirectory = pluginDir.appendingPathComponent("sidecars/launcher", isDirectory: true)
        try fm.createDirectory(at: sidecarDirectory, withIntermediateDirectories: true)
        let sidecar: [String: Any] = [
            "command": destSidecar.path,
            "args": ["--data-dir", resolvedData.path],
            "restart_policy": "always",
            "display_name": "Coding Rewind"
        ]
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys]), to: sidecarDirectory.appendingPathComponent("sidecar.json"))

        if hasPane {
            let paneSidecarDirectory = pluginDir.appendingPathComponent("sidecars/pane", isDirectory: true)
            try fm.createDirectory(at: paneSidecarDirectory, withIntermediateDirectories: true)
            let trimmedNodeOverride = nodeCommandOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
            let paneCommand: String
            if let trimmedNodeOverride, !trimmedNodeOverride.isEmpty {
                paneCommand = trimmedNodeOverride
            } else if let resolvedRuntime = resolveNodeRuntime() {
                paneCommand = resolvedRuntime.executableURL.path
            } else {
                paneCommand = "node"
            }
            let paneSidecar: [String: Any] = [
                "command": paneCommand,
                "args": [
                    destPane.appendingPathComponent("main.mjs", isDirectory: false).path,
                    "--data-dir",
                    resolvedData.path,
                    "--cli-bin",
                    stableCLIBinaryURL(in: resolvedData).path
                ],
                "restart_policy": "always",
                "display_name": "Coding Rewind",
                "has_web_ui": true,
                "agent_permissions": [
                    "allows_user_interactions": false
                ],
                "ui_config": [
                    "display_name": "Coding Rewind",
                    "views": [
                        [
                            "path": "/",
                            "entrypoint": "SIDECAR_UI_ENTRYPOINT_AUX_PANE",
                            "title": "Coding Rewind"
                        ]
                    ]
                ]
            ]
            try AtomicFile.writeData(
                JSONSerialization.data(withJSONObject: paneSidecar, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                to: paneSidecarDirectory.appendingPathComponent("sidecar.json")
            )
            var pane = sidecars["coding-rewind/pane"] as? [String: Any] ?? [:]
            pane["enabled"] = true
            sidecars["coding-rewind/pane"] = pane
        }

        var launcher = sidecars["coding-rewind/launcher"] as? [String: Any] ?? [:]
        launcher["enabled"] = true
        sidecars["coding-rewind/launcher"] = launcher
        config["sidecars"] = sidecars
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]), to: configURL)
        let hooksURL = pluginDir.appendingPathComponent("hooks.json")
        if let migrated = hooksWithoutLegacyCapture(at: hooksURL, dataDirectory: resolvedData) {
            try AtomicFile.writeData(
                JSONSerialization.data(withJSONObject: migrated, options: [.prettyPrinted, .sortedKeys]),
                to: hooksURL,
                permissions: 0o644
            )
        }
        return pluginDir
    }

    private static func hooksWithoutLegacyCapture(at url: URL, dataDirectory: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var group = root[pluginName] as? [String: Any] else { return nil }

        func quoted(_ value: String) -> String {
            "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
        }
        let environment = quoted("CODING_REWIND_DATA_DIR=\(dataDirectory.path)")
        let path = dataDirectory.appendingPathComponent("bin/coding-rewind-hook").path
        let executable = quoted(path)
        let commands: Set<String> = [
            "/usr/bin/env \(environment) \(executable)",
            path.contains(" ") ? executable : path
        ]
        var changed = false
        for event in ["PostInvocation", "Stop"] {
            guard let handlers = group[event] as? [[String: Any]] else { continue }
            let remaining = handlers.filter {
                !commands.contains($0["command"] as? String ?? "")
                    || $0["type"] as? String != "command"
                    || $0["timeout"] as? Int != 5
                    || $0.count != 3
            }
            guard remaining.count < handlers.count else { continue }
            group[event] = remaining.isEmpty ? nil : remaining
            changed = true
        }
        guard changed else { return nil }
        root[pluginName] = group.isEmpty ? nil : group
        return root
    }

    public static func repairReasons(
        dataDirectoryURL: URL,
        configDirectoryURL: URL
    ) -> [PluginRepairReason] {
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let pluginDir = configDirectoryURL.standardizedFileURL
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        let pluginJSONURL = pluginDir.appendingPathComponent("plugin.json", isDirectory: false)
        let hooksJSONURL = pluginDir.appendingPathComponent("hooks.json", isDirectory: false)
        let skillURL = pluginDir.appendingPathComponent("skills/rewind/SKILL.md", isDirectory: false)

        var reasons: [PluginRepairReason] = []
        let allowedPluginKeys: Set<String> = [
            "name",
            "displayName",
            "version",
            "description",
            "logo",
            "suggestedPrompts"
        ]
        let logoURL = pluginDir.appendingPathComponent(pluginLogoRelativePath, isDirectory: false)

        if let pData = try? Data(contentsOf: pluginJSONURL),
           let pObj = try? JSONSerialization.jsonObject(with: pData) as? [String: Any] {
            if !Set(pObj.keys).isSubset(of: allowedPluginKeys) {
                reasons.append(.unsupportedManifestKeys)
            }
            if pObj["name"] as? String != pluginName {
                reasons.append(.manifestNameMismatch)
            }
            if pObj["version"] as? String != pluginVersion {
                reasons.append(.manifestVersionMismatch)
            }
            if let prompts = pObj["suggestedPrompts"] as? [String],
               prompts.count == 3,
               prompts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            } else {
                reasons.append(.invalidSuggestedPrompts)
            }
            if pObj["displayName"] as? String != pluginDisplayName
                || pObj["logo"] as? String != pluginLogoRelativePath
                || (try? String(contentsOf: logoURL, encoding: .utf8)) != pluginLogoSVG {
                reasons.append(.missingOrOutdatedLogo)
            }
        } else {
            reasons.append(.missingOrInvalidManifest)
        }

        if hooksWithoutLegacyCapture(at: hooksJSONURL, dataDirectory: resolvedData) != nil {
            reasons.append(.legacyCaptureHooksPresent)
        }

        if let skillText = try? String(contentsOf: skillURL, encoding: .utf8) {
            if !skillText.contains("list_snippets")
                || !skillText.contains("search_snippets")
                || !skillText.contains("get_snippet")
                || !skillText.contains("create_snippet")
                || !skillText.contains("update_snippet_metadata")
                || !skillText.contains("append_snippet_note")
                || !skillText.contains("archive_snippet")
                || !skillText.contains("list_places")
                || !skillText.contains("upsert_place")
                || !skillText.contains("apply_knowledge_graph")
                || !skillText.contains("list_knowledge_tensions")
                || !skillText.contains("conversation_id")
                || !skillText.contains("step_index")
                || !skillText.contains("clear_color")
                || !skillText.contains("CLI write/delete subcommands")
                || !skillText.contains("conversation://")
                || !skillText.contains("externalRef")
                || !skillText.contains("Session Opening")
                || !skillText.contains("Recent Turns")
                || !skillText.contains("window: \"all\"")
                || skillText.contains("memo_list_memos") {
                reasons.append(.skillMissingMemosGuidance)
            }
        } else {
            reasons.append(.missingSkillFile)
        }

        let expectedCLI = stableCLIBinaryURL(in: resolvedData)
        if !FileManager.default.isExecutableFile(atPath: expectedCLI.path) {
            reasons.append(.missingCLIBinary)
        }

        let expectedSidecar = stableSidecarBinaryURL(in: resolvedData)
        if !FileManager.default.isExecutableFile(atPath: expectedSidecar.path) {
            reasons.append(.missingSidecarBinary)
        }
        let sidecarURL = pluginDir.appendingPathComponent("sidecars/launcher/sidecar.json")
        if let data = try? Data(contentsOf: sidecarURL),
           let definition = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           definition["command"] as? String == expectedSidecar.path,
           definition["args"] as? [String] == ["--data-dir", resolvedData.path],
           definition["restart_policy"] as? String == "always" {
        } else {
            reasons.append(.invalidSidecarConfig)
        }
        if let data = try? Data(contentsOf: configDirectoryURL.appendingPathComponent("config.json")),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sidecars = config["sidecars"] as? [String: Any],
           let launcher = sidecars["coding-rewind/launcher"] as? [String: Any], launcher["enabled"] as? Bool == true {
        } else {
            reasons.append(.sidecarLauncherDisabled)
        }

        let fm = FileManager.default
        let expectedPane = stablePaneDirectoryURL(in: resolvedData)
        let paneSidecarURL = pluginDir.appendingPathComponent("sidecars/pane/sidecar.json")
        if fm.fileExists(atPath: expectedPane.path) || fm.fileExists(atPath: paneSidecarURL.path) {
            if !isValidSourcePaneDirectory(expectedPane, fileManager: fm) {
                reasons.append(.missingPaneAssets)
            }
            if let data = try? Data(contentsOf: paneSidecarURL),
               let definition = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let command = definition["command"] as? String,
               isAllowedPaneNodeCommand(command, fileManager: fm),
               definition["args"] as? [String] == [
                   expectedPane.appendingPathComponent("main.mjs", isDirectory: false).path,
                   "--data-dir",
                   resolvedData.path,
                   "--cli-bin",
                   expectedCLI.path
               ],
               definition["restart_policy"] as? String == "always",
               definition["has_web_ui"] as? Bool == true,
               let uiConfig = definition["ui_config"] as? [String: Any],
               let views = uiConfig["views"] as? [[String: Any]],
               views.contains(where: {
                   $0["path"] as? String == "/" && $0["entrypoint"] as? String == "SIDECAR_UI_ENTRYPOINT_AUX_PANE"
               }) {
            } else {
                reasons.append(.invalidPaneSidecarConfig)
            }
            if let data = try? Data(contentsOf: configDirectoryURL.appendingPathComponent("config.json")),
               let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sidecars = config["sidecars"] as? [String: Any],
               let pane = sidecars["coding-rewind/pane"] as? [String: Any],
               pane["enabled"] as? Bool == true {
            } else {
                reasons.append(.sidecarPaneDisabled)
            }
        }

        return reasons
    }

    public static func hasInstalledArtifacts(
        dataDirectoryURL: URL,
        configDirectoryURL: URL
    ) -> Bool {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let resolvedConfig = configDirectoryURL.standardizedFileURL
        let pluginDir = resolvedConfig
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        var info = stat()
        if lstat(pluginDir.path, &info) == 0
            || lstat(stableSidecarBinaryURL(in: resolvedData).path, &info) == 0
            || lstat(stablePaneDirectoryURL(in: resolvedData).path, &info) == 0 {
            return true
        }
        let configURL = resolvedConfig.appendingPathComponent("config.json", isDirectory: false)
        if fm.fileExists(atPath: configURL.path),
           let data = try? Data(contentsOf: configURL),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sidecars = config["sidecars"] as? [String: Any],
           sidecars["coding-rewind/launcher"] != nil || sidecars["coding-rewind/pane"] != nil {
            return true
        }
        return false
    }

    public static func uninstall(
        dataDirectoryURL: URL,
        configDirectoryURL: URL,
        purgeData: Bool = false
    ) throws {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let resolvedConfig = configDirectoryURL.standardizedFileURL

        let configURL = resolvedConfig.appendingPathComponent("config.json", isDirectory: false)
        if fm.fileExists(atPath: configURL.path) {
            guard var config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any] else {
                throw RewindError.ioError("Antigravity config.json must be a JSON object; configuration left unchanged")
            }
            if let rawSidecars = config["sidecars"] {
                guard var sidecars = rawSidecars as? [String: Any] else {
                    throw RewindError.ioError("Invalid Antigravity sidecars configuration type; configuration left unchanged")
                }
                var changed = false
                for key in ["coding-rewind/launcher", "coding-rewind/pane"] where sidecars.removeValue(forKey: key) != nil {
                    changed = true
                }
                if changed {
                    config["sidecars"] = sidecars
                    let updatedData = try JSONSerialization.data(
                        withJSONObject: config,
                        options: [.prettyPrinted, .sortedKeys]
                    )
                    try AtomicFile.writeData(updatedData, to: configURL)
                }
            }
        }

        let pluginDir = resolvedConfig
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        var removalTargets: [URL] = [
            pluginDir,
            stableSidecarBinaryURL(in: resolvedData),
            stablePaneDirectoryURL(in: resolvedData),
            resolvedData.appendingPathComponent("handoff", isDirectory: true),
            resolvedData.appendingPathComponent("antigravity-actions", isDirectory: true)
        ]

        if purgeData {
            removalTargets.append(contentsOf: [
                resolvedData.appendingPathComponent("config.json", isDirectory: false),
                resolvedData.appendingPathComponent("hot_cache.json", isDirectory: false),
                resolvedData.appendingPathComponent("outbox.jsonl", isDirectory: false),
                resolvedData.appendingPathComponent("outbox.jsonl.lock", isDirectory: false),
                resolvedData.appendingPathComponent("local_notes.json", isDirectory: false),
                resolvedData.appendingPathComponent("places_cache.json", isDirectory: false),
                resolvedData.appendingPathComponent("pending-remote-deletes.json", isDirectory: false),
                resolvedData.appendingPathComponent("conversation-host.json", isDirectory: false),
                resolvedData.appendingPathComponent("originals", isDirectory: true)
            ])
        }

        for target in removalTargets {
            var info = stat()
            if lstat(target.path, &info) == 0 {
                try fm.removeItem(at: target)
            }
        }
    }

    public static func verify(
        dataDirectoryURL: URL,
        configDirectoryURL: URL,
        language: AppLanguage = .zhHans
    ) -> Status {
        let pluginDir = configDirectoryURL.standardizedFileURL
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        let reasons = repairReasons(dataDirectoryURL: dataDirectoryURL, configDirectoryURL: configDirectoryURL)
        return reasons.isEmpty
            ? .installed(pluginDirectoryURL: pluginDir)
            : .needsInstallOrRepair(reasons: reasons.map { L10n.pluginRepairReason($0, in: language) })
    }

    public static func writePluginManifest(to pluginDirectoryURL: URL, language: AppLanguage) throws {
        let pluginManifest: [String: Any] = [
            "name": pluginName,
            "displayName": pluginDisplayName,
            "version": pluginVersion,
            "description": "Coding Rewind 72-hour hot-window context stash and Memos bridge for Antigravity 2.x.",
            "logo": pluginLogoRelativePath,
            "suggestedPrompts": suggestedPrompts(in: language)
        ]
        let pluginData = try JSONSerialization.data(
            withJSONObject: pluginManifest,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try AtomicFile.writeData(
            pluginData,
            to: pluginDirectoryURL.appendingPathComponent("plugin.json", isDirectory: false),
            permissions: 0o644
        )
    }

    public static func writePluginLogo(to pluginDirectoryURL: URL) throws {
        let logoURL = pluginDirectoryURL.appendingPathComponent(pluginLogoRelativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: logoURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try AtomicFile.writeUTF8(pluginLogoSVG, to: logoURL, permissions: 0o644)
    }

    public static func writeSkillFile(to pluginDirectoryURL: URL) throws {
        let skillDir = pluginDirectoryURL
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("rewind", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let skillMarkdown = """
        ---
        name: rewind
        description: Query, search, synthesize, annotate, and stash Coding Rewind highlights with full conversation provenance via coding-rewind MCP tools or CLI.
        ---

        # Coding Rewind (/rewind)

        Use the `coding-rewind` MCP tools (or `~/Library/Application Support/CodingRewind/bin/coding-rewind` CLI when MCP is not wired) to inspect, search, synthesize, annotate, and archive `#rewind/` snippets:

        1. Call `list_snippets` or `search_snippets` (`query`) to inspect highlights. Unfiltered `list_snippets` defaults to `window: "72h"`, `status: "active"`; `search_snippets` and `list_snippets` filtered by `place` or `conversation_id` automatically search full history (`window: "all"`) unless narrowed with `window` / `window_hours` (CLI `--window <N>h` or `--window all`). Pass `status: "synthesized"` or `"all"` (CLI `--status synthesized|all`) to include archived snippets. Search matches every whitespace-separated term across metadata, place aliases, and verbatim text. Both tools accept `place`, `unplaced`, `color`, `snippet_role`, `has_links`, and `conversation_id` (CLI `--place`, `--unplaced`, `--color`, `--snippet-role`, `--has-links`, and `--conversation-id`).
        2. **Cross-machine writing & project recall**: When working on a project, paper, or writing task on any machine—or when the user asks to recall prior discussions or stashed material for the current workspace—first call `list_places` (CLI `coding-rewind place list --all` for archived places) to match the current workspace path (`externalRef`) or project title/aliases, then pull the project's full-history snippets with `list_snippets(place: "<kind>/<slug>")` and/or `search_snippets(query: ...)`, and call `get_snippet(id, include_context: true)` on relevant hits to inspect the original discussion context (`Prompt`, `Session Opening`, `Recent Turns`) alongside unmodified `verbatimText`. Call `list_knowledge_tensions` (CLI `coding-rewind tensions`) to inspect deterministic contradictions, open/answered questions, unsupported claims, superseded clips, and expiring hot clips.
        3. Call `get_snippet` (`id`, `include_context: true`; CLI `~/Library/Application Support/CodingRewind/bin/coding-rewind get <id> --json`) to inspect a specific snippet, reading its `title`, `sessionTopic`, `contextSummary`, `keywords`, `tags`, `role`, `links`, `sourceTitle`, `sourceURL`, `conversationContext` (`Prompt`, `Session Opening`, `Recent Turns`, `Page Lead`), `notes`, and unmodified `verbatimText`.
        4. Preserve `verbatimText` word-for-word without alteration, keep AI summary fields and `notes` distinct from the original quote, and always cite provenance links (`[出处](conversation://<id>)` or web chat/page URLs).
        5. When write access is enabled (`read_write`), close the active-reading and synthesis loop when helpful or requested:
           - Call `apply_knowledge_graph` (`set_roles`, `add_links`, `remove_links`; CLI `coding-rewind link add|remove`) to atomically assign epistemic roles (`question`, `claim`, `evidence`, `decision`) and directed links (`supports`, `contradicts`, `answers`, `supersedes`, `derives-from`) across existing snippets you inspected. Never invent clip IDs or link unrelated snippets.
           - Call `append_snippet_note` (`id`, `note`, optional `author`; CLI `coding-rewind note <id> --text ...` or `--stdin`) using the card's Clip ID to attach conclusions back to the original card without touching `verbatimText`.
           - Call `create_snippet` (`text`, optional `title`, `session_topic`, `context_summary`, `keywords`, `tags`, `source_url`, `color`, `snippet_role`, `links`, `step_index`, `turn_index`, `role`; CLI `coding-rewind create --text ...` or `--stdin`) to stash a newly synthesized outline, claim, or multi-clip synthesis (`links` with `derives-from`) back into Coding Rewind (`#source/agent`).
           - Call `update_snippet_metadata` (`id`, optional `title`, `session_topic`, `context_summary`, `keywords`, `add_tags`, `remove_tags`, `archived`, `color`, `clear_color`, `snippet_role`, `clear_snippet_role`; CLI `coding-rewind update <id> ...`) to refine metadata headers, tags, role, or archive state while keeping `verbatimText` 100% byte-identical.
           - Call `archive_snippet` (`id`; CLI `~/Library/Application Support/CodingRewind/bin/coding-rewind archive <id>`) when asked to mark incorporated snippets as `#rewind/synthesized`.
           - Call `upsert_place` (`kind`, `slug`, `title`, optional `aliases`, `external_ref`, `archived`; CLI `coding-rewind place add`) to create or update a private place memo.
        6. Respect the permission boundary: physical deletion is never exposed via MCP, and when AI access is set to `read_only` (in Settings or via `CODING_REWIND_AI_ACCESS=read_only`), all mutating MCP tools (`create_snippet`, `update_snippet_metadata`, `append_snippet_note`, `archive_snippet`, `upsert_place`, `apply_knowledge_graph`) and CLI write/delete subcommands (`create`, `update`, `note`, `archive`, `delete`, `place add`, `link add`, `link remove`) are rejected while MCP read tools (`list_snippets`, `search_snippets`, `get_snippet`, `list_places`, `list_knowledge_tensions`) and CLI `list`/`search`/`get`/`place list`/`tensions` remain available.
        """
        try AtomicFile.writeUTF8(
            skillMarkdown + "\n",
            to: skillDir.appendingPathComponent("SKILL.md", isDirectory: false),
            permissions: 0o644
        )
    }
}

public struct AntigravityPluginInstaller: Sendable {
    public enum InspectionStatus: Equatable, Sendable {
        case installed
        case needsInstallOrRepair([PluginRepairReason])
    }

    public let dataDirectoryURL: URL
    public let configDirectoryURL: URL

    public init(dataDirectoryURL: URL, configDirectoryURL: URL) {
        self.dataDirectoryURL = dataDirectoryURL.standardizedFileURL
        self.configDirectoryURL = configDirectoryURL.standardizedFileURL
    }

    public init(paths: StoragePaths) {
        self.init(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
    }

    public func inspectStatus() -> InspectionStatus {
        let reasons = AntigravityIntegration.repairReasons(
            dataDirectoryURL: dataDirectoryURL,
            configDirectoryURL: configDirectoryURL
        )
        return reasons.isEmpty ? .installed : .needsInstallOrRepair(reasons)
    }

    public func refreshLocalizedMetadataIfInstalled(language: AppLanguage) throws {
        let pluginDir = configDirectoryURL
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(AntigravityIntegration.pluginName, isDirectory: true)
        switch inspectStatus() {
        case .installed:
            try AntigravityIntegration.writePluginManifest(to: pluginDir, language: language)
            try AntigravityIntegration.writePluginLogo(to: pluginDir)
        case .needsInstallOrRepair(let reasons):
            let reasonSet = Set(reasons)
            let autoMigratable: Set<PluginRepairReason> = [
                .manifestVersionMismatch,
                .skillMissingMemosGuidance,
                .invalidSuggestedPrompts,
                .missingOrOutdatedLogo
            ]
            guard !reasonSet.isEmpty, reasonSet.isSubset(of: autoMigratable) else { return }
            try AntigravityIntegration.writePluginManifest(to: pluginDir, language: language)
            try AntigravityIntegration.writePluginLogo(to: pluginDir)
            try AntigravityIntegration.writeSkillFile(to: pluginDir)
        }
    }
}
