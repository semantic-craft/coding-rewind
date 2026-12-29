// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

extension AppStrings {
    static func updaterStatusSummary(
        state: AppUpdater.State,
        lastCheckedAt: Date?,
        in language: AppLanguage
    ) -> String {
        let lastCheckedSuffix: String
        if let lastCheckedAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = language.locale
            formatter.unitsStyle = .full
            let relative = formatter.localizedString(for: lastCheckedAt, relativeTo: Date())
            switch language {
            case .zhHans: lastCheckedSuffix = "（上次检查：\(relative)）"
            case .en: lastCheckedSuffix = " (last checked \(relative))"
            }
        } else {
            lastCheckedSuffix = ""
        }

        switch state {
        case .idle:
            switch language {
            case .zhHans: return "尚未检查更新\(lastCheckedSuffix)"
            case .en: return "Not checked yet\(lastCheckedSuffix)"
            }
        case .checking:
            switch language {
            case .zhHans: return "正在从 GitHub Releases 检查更新…"
            case .en: return "Checking GitHub Releases for updates…"
            }
        case .upToDate(let ver):
            switch language {
            case .zhHans: return "已是最新版本（v\(ver.description)）\(lastCheckedSuffix)"
            case .en: return "Up to date (v\(ver.description))\(lastCheckedSuffix)"
            }
        case .updateAvailable(let candidate):
            switch language {
            case .zhHans: return "发现新版本 v\(candidate.version.description)"
            case .en: return "Update available: v\(candidate.version.description)"
            }
        case .downloading(let candidate):
            switch language {
            case .zhHans: return "正在下载 v\(candidate.version.description)…"
            case .en: return "Downloading v\(candidate.version.description)…"
            }
        case .verifying(let candidate):
            switch language {
            case .zhHans: return "正在校验 v\(candidate.version.description) 的校验和与签名…"
            case .en: return "Verifying checksum and code signature for v\(candidate.version.description)…"
            }
        case .readyToInstall(let staged):
            switch language {
            case .zhHans: return "新版本 v\(staged.candidate.version.description) 已通过校验，重启即可完成更新。"
            case .en: return "v\(staged.candidate.version.description) is verified and ready. Restart to finish updating."
            }
        case .manualDownloadRequired(let candidate, let reason):
            switch language {
            case .zhHans:
                switch reason {
                case .missingChecksum:
                    return "发现 v\(candidate.version.description)，但缺少 SHA256SUMS.txt 校验文件，请前往 GitHub 手动核验下载。"
                case .signatureDowngradeBlocked:
                    return "发现 v\(candidate.version.description)，但其签名权限与当前已安装版本不兼容（为保护辅助功能授权已拦截自动替换），请前往 GitHub 查看。"
                case .bundleIdentifierMismatch:
                    return "发现 v\(candidate.version.description)，但应用包标识符不匹配，请前往 GitHub 手动下载。"
                case .installLocationNotWritable:
                    return "发现 v\(candidate.version.description)，但当前安装目录不可写，请前往 GitHub 手动下载替换。"
                case .nonAppBundleInstall:
                    return "发现 v\(candidate.version.description)，当前未以 .app 应用包运行，请前往 GitHub 手动下载。"
                }
            case .en:
                switch reason {
                case .missingChecksum:
                    return "v\(candidate.version.description) is available, but SHA256SUMS.txt is missing. Download manually from GitHub."
                case .signatureDowngradeBlocked:
                    return "v\(candidate.version.description) has an incompatible code signature (blocked to preserve Accessibility permissions). View on GitHub."
                case .bundleIdentifierMismatch:
                    return "v\(candidate.version.description) bundle identifier does not match. Download manually from GitHub."
                case .installLocationNotWritable:
                    return "v\(candidate.version.description) is available, but the install folder is not writable. Download manually from GitHub."
                case .nonAppBundleInstall:
                    return "v\(candidate.version.description) is available. Running outside an .app bundle; download manually from GitHub."
                }
            }
        case .installing(let ver):
            switch language {
            case .zhHans: return "正在安装 v\(ver.description) 并重新启动…"
            case .en: return "Installing v\(ver.description) and restarting…"
            }
        case .failed(let message):
            return message
        }
    }

    static func checkForUpdatesButton(isBusy: Bool, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return isBusy ? "检查中…" : "检查更新"
        case .en: return isBusy ? "Checking…" : "Check for Updates"
        }
    }

    static func aboutVersionLine(version: String?, build: String?, in language: AppLanguage) -> String {
        let trimmedVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVersion = trimmedVersion.flatMap { $0.isEmpty ? nil : $0 }
        let trimmedBuild = build?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBuild = trimmedBuild.flatMap { $0.isEmpty ? nil : $0 }

        switch language {
        case .zhHans:
            guard let resolvedVersion else {
                return "MIT 许可证"
            }
            if let resolvedBuild {
                return "版本 \(resolvedVersion)（Build \(resolvedBuild)） · MIT 许可证"
            }
            return "版本 \(resolvedVersion) · MIT 许可证"
        case .en:
            guard let resolvedVersion else {
                return "MIT License"
            }
            if let resolvedBuild {
                return "Version \(resolvedVersion) (Build \(resolvedBuild)) · MIT License"
            }
            return "Version \(resolvedVersion) · MIT License"
        }
    }

    static func aboutSummary(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "跨 AI 对话与网页顺手暂存灵感片段，保留提问脉络并一键接聊。"
        case .en: return "Stash highlights across AI chats and the web with conversation context intact."
        }
    }

    static func aboutGitHubRepoButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "GitHub 仓库 ↗"
        case .en: return "GitHub Repository ↗"
        }
    }

    static func aboutReleaseNotesButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "发布版本与更新日志 ↗"
        case .en: return "Releases & Changelog ↗"
        }
    }

    static func aboutGitHubRepoAccessibilityLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "GitHub 仓库"
        case .en: return "GitHub Repository"
        }
    }

    static func aboutReleaseNotesAccessibilityLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "发布版本与更新日志"
        case .en: return "Releases & Changelog"
        }
    }

    static func restartToUpdateButton(version: SemanticVersion, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重启并更新至 v\(version.description)"
        case .en: return "Restart to Update (v\(version.description))"
        }
    }

    static func viewReleaseOnGitHubButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "前往 GitHub 查看…"
        case .en: return "View on GitHub…"
        }
    }

}

extension AppUpdater.FailureNotice {
    func message(in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            switch self {
            case .sha256Mismatch:
                return "安装包 SHA-256 校验不匹配，已拒绝安装。"
            case .missingAppInArchive:
                return "更新压缩包中未找到有效的应用包。"
            case .tamperedSignature:
                return "更新包代码签名校验失败，已拒绝安装。"
            case .httpStatus(let code, let detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty
                    ? "GitHub Releases 请求失败（HTTP \(code)）。"
                    : "GitHub Releases 请求失败（HTTP \(code)）：\(trimmed)"
            case .parse(let parseError):
                switch parseError {
                case .invalidJSON:
                    return "GitHub Releases 返回的数据格式无效。"
                case .draftOrPrerelease:
                    return "最新 GitHub Release 为草稿或预发布版本，已跳过自动更新。"
                case .invalidVersionTag(let tag):
                    return "GitHub Release 版本标签无效：\(tag)"
                case .invalidReleaseURL(let url):
                    return "GitHub Release 下载地址无效或不安全：\(url)"
                case .missingMacOSArchiveAsset:
                    return "最新 GitHub Release 中未找到 macOS 安装包。"
                }
            case .rewind(let err):
                return "检查更新失败：\(err.localizedDescription(in: .zhHans))"
            case .other(let detail):
                return "检查更新失败：\(detail)"
            }
        case .en:
            switch self {
            case .sha256Mismatch:
                return "Archive SHA-256 checksum mismatch; update was rejected."
            case .missingAppInArchive:
                return "No valid application bundle was found in the update archive."
            case .tamperedSignature:
                return "Code signature verification failed; update was rejected."
            case .httpStatus(let code, let detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty
                    ? "GitHub Releases request failed (HTTP \(code))."
                    : "GitHub Releases request failed (HTTP \(code)): \(trimmed)"
            case .parse(let parseError):
                switch parseError {
                case .invalidJSON:
                    return "Invalid release metadata returned from GitHub Releases."
                case .draftOrPrerelease:
                    return "Latest GitHub Release is a draft or prerelease; automatic update skipped."
                case .invalidVersionTag(let tag):
                    return "Invalid GitHub Release version tag: \(tag)"
                case .invalidReleaseURL(let url):
                    return "Invalid or insecure GitHub Release URL: \(url)"
                case .missingMacOSArchiveAsset:
                    return "No macOS archive asset found in the latest GitHub Release."
                }
            case .rewind(let err):
                return "Update check failed: \(err.localizedDescription(in: .en))"
            case .other(let detail):
                return "Update check failed: \(detail)"
            }
        }
    }
}
