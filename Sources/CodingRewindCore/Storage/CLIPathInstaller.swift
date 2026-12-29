// SPDX-License-Identifier: MIT

import Darwin
import Foundation

public enum CLIPathInstallAction: String, Codable, Equatable, Sendable {
    case created
    case updated
    case unchanged
}

public struct CLIPathInstallStatus: Codable, Equatable, Sendable {
    public let installed: Bool
    public let symlinkPath: String
    public let targetPath: String?
    public let onPath: Bool
    public let conflict: Bool
    public let conflictReason: String?

    public init(
        installed: Bool,
        symlinkPath: String,
        targetPath: String?,
        onPath: Bool,
        conflict: Bool,
        conflictReason: String?
    ) {
        self.installed = installed
        self.symlinkPath = symlinkPath
        self.targetPath = targetPath
        self.onPath = onPath
        self.conflict = conflict
        self.conflictReason = conflictReason
    }
}

public struct CLIPathInstallResult: Codable, Equatable, Sendable {
    public let installed: Bool
    public let symlinkPath: String
    public let targetPath: String
    public let onPath: Bool
    public let action: CLIPathInstallAction

    public init(
        installed: Bool,
        symlinkPath: String,
        targetPath: String,
        onPath: Bool,
        action: CLIPathInstallAction
    ) {
        self.installed = installed
        self.symlinkPath = symlinkPath
        self.targetPath = targetPath
        self.onPath = onPath
        self.action = action
    }
}

public enum CLIPathInstallError: Error, LocalizedError, Equatable, Sendable {
    case conflict(path: String, reason: String)
    case missingSourceBinary(path: String)
    case invalidTargetDirectory(String)
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .conflict(let path, let reason):
            return "Refusing to overwrite \(path): \(reason)"
        case .missingSourceBinary(let path):
            return "Source coding-rewind binary is missing or not executable at \(path)."
        case .invalidTargetDirectory(let raw):
            return "Invalid target directory '\(raw)'."
        case .ioError(let detail):
            return "Failed to install coding-rewind symlink: \(detail)"
        }
    }
}

public enum CLIPathInstaller {
    public static let commandName = "coding-rewind"

    public static func defaultTargetDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(environment: environment)
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .standardizedFileURL
    }

    public static func resolveTargetDirectory(
        _ raw: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        guard let raw else {
            return defaultTargetDirectory(environment: environment)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.utf8.contains(0) else {
            throw CLIPathInstallError.invalidTargetDirectory(raw)
        }
        let expanded = expandHome(trimmed, environment: environment)
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    public static func isDirectoryOnPath(
        _ directoryURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let rawPath = environment["PATH"] ?? ""
        guard !rawPath.isEmpty else { return false }
        let stdTarget = directoryURL.standardizedFileURL.path
        let realTarget = directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        for rawEntry in rawPath.split(separator: ":") {
            let entry = String(rawEntry).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            let expanded = expandHome(entry, environment: environment)
            let entryURL = URL(fileURLWithPath: expanded, isDirectory: true)
            let stdEntry = entryURL.standardizedFileURL.path
            let realEntry = entryURL.resolvingSymlinksInPath().standardizedFileURL.path
            if stdEntry == stdTarget || realEntry == realTarget || stdEntry == realTarget || realEntry == stdTarget {
                return true
            }
        }
        return false
    }

    public static func status(
        targetDir: URL? = nil,
        allowedDataDirURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CLIPathInstallStatus {
        let dirURL = (targetDir ?? defaultTargetDirectory(environment: environment)).standardizedFileURL
        let symlinkURL = dirURL.appendingPathComponent(commandName, isDirectory: false)
        let onPath = isDirectoryOnPath(dirURL, environment: environment)

        var st = stat()
        if lstat(symlinkURL.path, &st) != 0 {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: nil,
                onPath: onPath,
                conflict: false,
                conflictReason: nil
            )
        }

        if (st.st_mode & S_IFMT) != S_IFLNK {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: nil,
                onPath: onPath,
                conflict: true,
                conflictReason: "Existing non-symlink entry occupies \(symlinkURL.path)."
            )
        }

        guard let rawDest = try? FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path) else {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: nil,
                onPath: onPath,
                conflict: true,
                conflictReason: "Unable to read symlink destination at \(symlinkURL.path)."
            )
        }
        let resolvedDest = resolveSymlinkDestination(rawDest, relativeTo: dirURL)
        let isRewindTarget = isCodingRewindBinaryPath(
            resolvedDest.path,
            expectedTargetPath: nil,
            allowedDataDirURL: allowedDataDirURL
        )
        if !isRewindTarget {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: resolvedDest.path,
                onPath: onPath,
                conflict: true,
                conflictReason: "Existing symlink points to non-CodingRewind target '\(resolvedDest.path)'."
            )
        }
        let executable = FileManager.default.isExecutableFile(atPath: resolvedDest.path)
        return CLIPathInstallStatus(
            installed: executable,
            symlinkPath: symlinkURL.path,
            targetPath: resolvedDest.path,
            onPath: onPath,
            conflict: false,
            conflictReason: nil
        )
    }

    public static func install(
        targetDir: URL? = nil,
        sourceBinary: URL? = nil,
        allowedDataDirURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> CLIPathInstallResult {
        let dirURL = (targetDir ?? defaultTargetDirectory(environment: environment)).standardizedFileURL
        let symlinkURL = dirURL.appendingPathComponent(commandName, isDirectory: false)
        let targetURL = try resolveSourceBinary(
            explicit: sourceBinary,
            allowedDataDirURL: allowedDataDirURL,
            environment: environment
        )

        guard targetURL.standardizedFileURL.path != symlinkURL.standardizedFileURL.path,
              targetURL.resolvingSymlinksInPath().standardizedFileURL.path != symlinkURL.standardizedFileURL.path else {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "Source binary path is the same as the symlink path."
            )
        }

        var dirStat = stat()
        if lstat(dirURL.path, &dirStat) == 0 {
            let modeType = dirStat.st_mode & S_IFMT
            if modeType != S_IFDIR && modeType != S_IFLNK {
                throw CLIPathInstallError.conflict(
                    path: dirURL.path,
                    reason: "Target directory path exists as a non-directory file."
                )
            }
            if modeType == S_IFLNK {
                var resolvedDirStat = stat()
                if stat(dirURL.path, &resolvedDirStat) != 0 {
                    throw CLIPathInstallError.conflict(
                        path: dirURL.path,
                        reason: "Target directory symlink is dangling or unreadable."
                    )
                }
                if (resolvedDirStat.st_mode & S_IFMT) != S_IFDIR {
                    throw CLIPathInstallError.conflict(
                        path: dirURL.path,
                        reason: "Target directory symlink points to a non-directory file."
                    )
                }
            }
        }
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let onPath = isDirectoryOnPath(dirURL, environment: environment)
        let action: CLIPathInstallAction

        var st = stat()
        if lstat(symlinkURL.path, &st) != 0 {
            guard errno == ENOENT else {
                throw CLIPathInstallError.ioError("lstat(\(symlinkURL.path)) errno=\(errno)")
            }
            if symlink(targetURL.path, symlinkURL.path) == 0 {
                action = .created
            } else if errno == EEXIST {
                action = try replaceExistingSymlink(
                    symlinkURL: symlinkURL,
                    dirURL: dirURL,
                    targetURL: targetURL,
                    allowedDataDirURL: allowedDataDirURL
                )
            } else {
                throw CLIPathInstallError.ioError("symlink errno=\(errno)")
            }
        } else {
            action = try replaceExistingSymlink(
                symlinkURL: symlinkURL,
                dirURL: dirURL,
                targetURL: targetURL,
                allowedDataDirURL: allowedDataDirURL
            )
        }

        return CLIPathInstallResult(
            installed: true,
            symlinkPath: symlinkURL.path,
            targetPath: targetURL.path,
            onPath: onPath,
            action: action
        )
    }

    private static func replaceExistingSymlink(
        symlinkURL: URL,
        dirURL: URL,
        targetURL: URL,
        allowedDataDirURL: URL?
    ) throws -> CLIPathInstallAction {
        var st = stat()
        guard lstat(symlinkURL.path, &st) == 0 else {
            throw CLIPathInstallError.ioError("lstat(\(symlinkURL.path)) errno=\(errno)")
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "An existing regular file or directory is present at \(symlinkURL.path)."
            )
        }
        let rawDest: String
        do {
            rawDest = try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path)
        } catch {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "Unable to read existing symlink target."
            )
        }
        let resolvedExisting = resolveSymlinkDestination(rawDest, relativeTo: dirURL)
        if resolvedExisting.path == targetURL.path {
            return .unchanged
        }
        guard isCodingRewindBinaryPath(
            resolvedExisting.path,
            expectedTargetPath: targetURL.path,
            allowedDataDirURL: allowedDataDirURL
        ) else {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "Existing symlink points to non-CodingRewind binary '\(resolvedExisting.path)'."
            )
        }
        let tempURL = dirURL.appendingPathComponent(".\(commandName).link-\(UUID().uuidString)", isDirectory: false)
        guard symlink(targetURL.path, tempURL.path) == 0 else {
            throw CLIPathInstallError.ioError("symlink temp errno=\(errno)")
        }
        if rename(tempURL.path, symlinkURL.path) != 0 {
            let code = errno
            unlink(tempURL.path)
            throw CLIPathInstallError.ioError("rename symlink errno=\(code)")
        }
        return .updated
    }

    private static func resolveSourceBinary(
        explicit: URL?,
        allowedDataDirURL: URL?,
        environment: [String: String]
    ) throws -> URL {
        if let explicit {
            let candidate = explicit.standardizedFileURL
            guard isExecutableRegularFile(candidate) else {
                throw CLIPathInstallError.missingSourceBinary(path: candidate.path)
            }
            return candidate
        }
        let stableBin: URL?
        if let allowedDataDirURL {
            stableBin = allowedDataDirURL
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent(commandName, isDirectory: false)
                .standardizedFileURL
        } else if let paths = try? StoragePaths.resolve(environment: environment) {
            stableBin = paths.binDirectoryURL
                .appendingPathComponent(commandName, isDirectory: false)
                .standardizedFileURL
        } else {
            stableBin = nil
        }
        if let stableBin, isExecutableRegularFile(stableBin) {
            return stableBin
        }
        if let running = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL {
            if running.lastPathComponent == commandName, isExecutableRegularFile(running) {
                return running
            }
            let parentDir = running.deletingLastPathComponent()
            let contentsDir = parentDir.deletingLastPathComponent()
            if parentDir.lastPathComponent == "MacOS", contentsDir.lastPathComponent == "Contents" {
                let bundledHelper = contentsDir
                    .appendingPathComponent("Helpers", isDirectory: true)
                    .appendingPathComponent(commandName, isDirectory: false)
                    .standardizedFileURL
                if isExecutableRegularFile(bundledHelper) {
                    return bundledHelper
                }
            }
        }
        throw CLIPathInstallError.missingSourceBinary(path: stableBin?.path ?? commandName)
    }

    private static func isExecutableRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard stat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func resolveSymlinkDestination(_ rawDest: String, relativeTo dirURL: URL) -> URL {
        if rawDest.hasPrefix("/") {
            return URL(fileURLWithPath: rawDest).standardizedFileURL
        }
        return dirURL.appendingPathComponent(rawDest).standardizedFileURL
    }

    private static func isCodingRewindBinaryPath(
        _ rawPath: String,
        expectedTargetPath: String?,
        allowedDataDirURL: URL?
    ) -> Bool {
        let normalized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        if let expectedTargetPath {
            let normalizedExpected = URL(fileURLWithPath: expectedTargetPath).standardizedFileURL.path
            if normalized == normalizedExpected {
                return true
            }
        }
        if let allowedDataDirURL {
            let dataBin = allowedDataDirURL
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent(commandName, isDirectory: false)
                .standardizedFileURL.path
            if normalized == dataBin {
                return true
            }
        }
        if normalized.hasSuffix("/CodingRewind/bin/\(commandName)")
            || normalized.hasSuffix("/CodingRewind.app/Contents/Helpers/\(commandName)") {
            return true
        }
        let components = URL(fileURLWithPath: normalized).pathComponents
        if components.last == commandName,
           components.contains(where: { $0 == "CodingRewind" || $0 == "CodingRewind.app" }) {
            return true
        }
        return false
    }

    private static func homeDirectory(environment: [String: String]) -> URL {
        if let rawHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHome.isEmpty,
           rawHome.hasPrefix("/") {
            return URL(fileURLWithPath: rawHome, isDirectory: true).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
    }

    private static func expandHome(_ raw: String, environment: [String: String]) -> String {
        if raw == "~" {
            return homeDirectory(environment: environment).path
        }
        if raw.hasPrefix("~/") {
            let rest = String(raw.dropFirst(2))
            return homeDirectory(environment: environment).appendingPathComponent(rest).path
        }
        return (raw as NSString).expandingTildeInPath
    }
}
