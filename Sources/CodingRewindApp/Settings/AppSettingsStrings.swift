// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

extension AppStrings {
    static func dockSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "Dock 图标"
        case .en: return "Dock Icon"
        }
    }

    static func showInDockTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "在 Dock 中显示"
        case .en: return "Show Icon in Dock"
        }
    }

    static func showInDockHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "点击 Dock 图标或从 Finder 打开应用，可打开资料库。"
        case .en: return "Click the Dock icon or open the app from Finder to open the library."
        }
    }

    static func menuBarSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "菜单栏"
        case .en: return "Menu Bar"
        }
    }

    static func menuBarIconTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "菜单栏图标"
        case .en: return "Menu Bar Icon"
        }
    }

    static func menuBarIconHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "点击图标可打开托盘。若图标未显示，请在系统菜单栏设置中允许 Coding Rewind。"
        case .en: return "Click the menu bar icon to open the tray. Allow Coding Rewind in Control Center settings if hidden."
        }
    }

    static func openMenuBarSettingsButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "打开系统菜单栏设置…"
        case .en: return "Open Menu Bar Settings…"
        }
    }

    static func selectionPopupSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "划词暂存"
        case .en: return "Selection Stash Capsule"
        }
    }

    static func showSelectionPopupTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "选中文本时显示暂存胶囊"
        case .en: return "Show Stash Capsule on Selection"
        }
    }

    static func showSelectionPopupHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "在 Antigravity、ChatGPT 与 Gemini 桌面端选中对话文本后，自动在选区附近显示快捷暂存按钮。"
        case .en: return "Shows a non-activating Stash button near selected conversation text in Antigravity, ChatGPT, and Gemini desktop."
        }
    }

    static func memosServiceSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "自建 Memos 服务"
        case .en: return "Self-hosted Memos Server"
        }
    }

    static let deploymentGuideURL = URL(string: "https://github.com/semantic-craft/coding-rewind/tree/main/deploy/vps")!

    static func cloudSyncLocalOnlyIntro(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "不配置也能用。片段会先保存在本机，仍可在 Antigravity 或 DSH 中开始对话。"
        case .en: return "Works without setup. Clips stay on this Mac, and you can still start chats in Antigravity or DSH."
        }
    }

    static func cloudSyncServerIntro(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "配置自建 Memos 服务后，可跨设备同步片段，并自动生成 AI 摘要。"
        case .en: return "Connect a self-hosted Memos server to sync clips across devices and get automatic AI summaries."
        }
    }

    static func deploymentGuideLink(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "查看部署指南 ↗"
        case .en: return "Deployment Guide ↗"
        }
    }

    static func getTokenButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "打开后台拿令牌 ↗"
        case .en: return "Get Token ↗"
        }
    }

    static func verifyingConnection(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "正在验证连接…"
        case .en: return "Verifying connection…"
        }
    }

    static func serverURLTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "服务地址"
        case .en: return "Server URL"
        }
    }

    static func serverURLManagedHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "服务地址由启动配置提供，不能在此修改。"
        case .en: return "Managed by launch environment and cannot be edited here."
        }
    }

    static func accessTokenTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "访问令牌"
        case .en: return "Access Token"
        }
    }

    static func accessTokenHelp(isManaged: Bool, in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            return isManaged
                ? "访问令牌由启动配置提供，不能在此修改。"
                : "请填写在 Memos 中生成的访问令牌。令牌保存在 macOS 钥匙串中。"
        case .en:
            return isManaged
                ? "Managed by launch environment and cannot be edited here."
                : "Enter a personal access token generated in Memos. Stored securely in macOS Keychain."
        }
    }

    static func accessTokenPlaceholder(hasSavedToken: Bool, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return hasSavedToken ? "已保存，留空则保留现有令牌" : "请输入访问令牌"
        case .en: return hasSavedToken ? "Saved; leave blank to keep existing token" : "Enter access token"
        }
    }

    static func saveConnectionButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "保存连接设置"
        case .en: return "Save Connection"
        }
    }

    static func syncSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "同步与提示"
        case .en: return "Sync & Status"
        }
    }

    static func syncClipsRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "同步片段"
        case .en: return "Sync Clips"
        }
    }

    static func defaultSyncBannerHint(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "从 Memos 获取最新片段，并上传本机待同步的片段。"
        case .en: return "Fetches recent clips from Memos and uploads locally queued clips."
        }
    }

    static func globalShortcutsSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "全局快捷键"
        case .en: return "Global Shortcuts"
        }
    }

    static func shortcutsDescription(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "点击快捷键可修改，清空后停用。⌃ 是 Control，⌥ 是 Option，⇧ 是 Shift，⌘ 是 Command。"
        case .en: return "Click a shortcut to record a new combination, or clear to disable. ⌃ Control, ⌥ Option, ⇧ Shift, ⌘ Command."
        }
    }

    static func restoreDefaultButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "恢复默认"
        case .en: return "Restore Default"
        }
    }

    static func retryButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重试"
        case .en: return "Retry"
        }
    }

    static func antigravityPluginSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "Antigravity 插件"
        case .en: return "Antigravity Plugin"
        }
    }

    static func dshPluginSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "DSH 插件"
        case .en: return "DSH Plugin"
        }
    }

    static func pluginStatusRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "插件状态"
        case .en: return "Plugin Status"
        }
    }

    static func installOrRepairShortButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "安装或修复插件"
        case .en: return "Install or Repair Plugin"
        }
    }

    static func uninstallPluginShortButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "卸载插件"
        case .en: return "Uninstall"
        }
    }

    static func antigravityRuntimeDiagnosticsRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "运行时与调试端口"
        case .en: return "Runtime & Debug Port"
        }
    }

    static func copyCDPLaunchCommandButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "复制启动命令"
        case .en: return "Copy Launch Command"
        }
    }

    static func recheckDiagnosticsButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重新检测"
        case .en: return "Recheck"
        }
    }

    static func antigravityNodeRuntimeSummary(
        _ diagnostics: AntigravityRuntimeDiagnostics,
        in language: AppLanguage
    ) -> String {
        if let runtime = diagnostics.nodeRuntime {
            let label = runtime.source == .antigravityBundledAgyNode ? "agy-node" : "Node"
            let version = runtime.version.hasPrefix("v") || runtime.version.hasPrefix("V")
                ? runtime.version
                : "v\(runtime.version)"
            if diagnostics.nodeRequirementSatisfied {
                return "\(label) \(version)"
            }
            switch language {
            case .zhHans: return "\(label) \(version)（需 >= 22.13）"
            case .en: return "\(label) \(version) (requires >= 22.13)"
            }
        }
        switch language {
        case .zhHans: return "未检测到可用 Node 运行时（需 >= 22.13）"
        case .en: return "Node runtime not found (requires >= 22.13)"
        }
    }

    static func antigravityCDPPortSummary(
        _ diagnostics: AntigravityRuntimeDiagnostics,
        in language: AppLanguage
    ) -> String {
        switch (language, diagnostics.devToolsPortDetected) {
        case (.zhHans, true): return "调试端口已就绪"
        case (.zhHans, false): return "仅浏览模式（未检测到调试端口）"
        case (.en, true): return "Debug port ready"
        case (.en, false): return "Browse-only mode (debug port not detected)"
        }
    }

    static func usesSystemProtectionOverridePane(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        osVersion.majorVersion > 27 || (osVersion.majorVersion == 27 && osVersion.minorVersion >= 3)
    }

    static func accessibilitySectionTitle(
        in language: AppLanguage,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        let isOverridePane = usesSystemProtectionOverridePane(osVersion: osVersion)
        switch (language, isOverridePane) {
        case (.zhHans, true): return "辅助功能（系统与 App 保护覆盖）"
        case (.zhHans, false): return "辅助功能"
        case (.en, true): return "Accessibility (System & App Protection Override)"
        case (.en, false): return "Accessibility"
        }
    }

    static func readSelectedTextRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "读取所选文本"
        case .en: return "Read Selected Text"
        }
    }

    static func recheckPermissionButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重新核对权限"
        case .en: return "Recheck Permission"
        }
    }

    static func recheckPermissionAccessibilityLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重新核对辅助功能权限"
        case .en: return "Recheck Accessibility Permission"
        }
    }

    static func openSystemSettingsButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "前往系统设置…"
        case .en: return "Open System Settings…"
        }
    }

    static func openSystemSettingsAccessibilityLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "前往系统设置，允许读取所选文本"
        case .en: return "Open System Settings to allow reading selected text"
        }
    }

    static func resetStaleApprovalButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重置失效授权…"
        case .en: return "Reset Stale Approval…"
        }
    }

    static func accessibilityDescription(
        isTrusted: Bool,
        in language: AppLanguage,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        let isOverridePane = usesSystemProtectionOverridePane(osVersion: osVersion)
        switch language {
        case .zhHans:
            if isTrusted {
                return "已授权，可读取其他应用中所选的文本。"
            }
            if isOverridePane {
                return "未授权。macOS 27.3+ 已将此项更名为“隐私与安全性 → 系统与App保护覆盖”（英文：System & App Protection Override，并非“无障碍 / Accessibility”）。点击“前往系统设置…”可直达该页；若列表中没有 Coding Rewind，请点左下角“+”添加 /Applications/CodingRewind.app 并开启控制权限。"
            }
            return "未授权，需要在系统设置中允许读取其他应用的所选文本。若升级后系统设置中已开启但仍未生效，点击“重置失效授权…”可清除旧版本的失效签名记录。"
        case .en:
            if isTrusted {
                return "Granted. Coding Rewind can read selected text in supported apps."
            }
            if isOverridePane {
                return "Not granted. On macOS 27.3+, allow Coding Rewind under System Settings > Privacy & Security > System & App Protection Override (not Accessibility). Click \"Open System Settings…\" to jump directly; if Coding Rewind is missing, click \"+\" to add /Applications/CodingRewind.app."
            }
            return "Not granted. Allow Coding Rewind in System Settings > Accessibility. If already toggled on after an update, click \"Reset Stale Approval…\" to clear outdated code-signature entries."
        }
    }

    static func aiAccessSectionTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "AI 接入与权限"
        case .en: return "AI Access & Permissions"
        }
    }

    static func mcpServiceRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "MCP 服务状态"
        case .en: return "Local MCP Service"
        }
    }

    static func copyMCPConfigButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "复制 MCP JSON 配置"
        case .en: return "Copy MCP JSON Config"
        }
    }

    static func copiedMCPConfigFeedback(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已复制"
        case .en: return "Copied"
        }
    }

    static func mcpConfigCompatibilityCaption(in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            return "兼容 Claude Desktop、Cursor、DSH、Antigravity 等 MCP 客户端。访问令牌始终保存在 macOS 钥匙串中，不会写入 JSON 配置。"
        case .en:
            return "Compatible with Claude Desktop, Cursor, DSH, Antigravity, and other MCP clients. Access tokens stay in macOS Keychain and are never written to JSON."
        }
    }

    static func aiAccessPermissionRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "AI 写入权限"
        case .en: return "AI Access Permission"
        }
    }

    static func aiAccessModeOptionTitle(_ mode: AIAccessMode, in language: AppLanguage) -> String {
        switch (language, mode) {
        case (.zhHans, .readOnly):
            return "只读（仅检索）"
        case (.en, .readOnly):
            return "Read-Only"
        case (.zhHans, .readWrite):
            return "允许读写（批注与新建）"
        case (.en, .readWrite):
            return "Read & Write"
        }
    }

    static func aiAccessPermissionHelp(isManaged: Bool, in language: AppLanguage) -> String {
        switch (language, isManaged) {
        case (.zhHans, true):
            return "当前由启动环境变量 CODING_REWIND_AI_ACCESS 接管，不能在此修改。"
        case (.en, true):
            return "Managed by environment variable CODING_REWIND_AI_ACCESS and cannot be edited here."
        case (.zhHans, false):
            return "切换后立即生效，同步控制 coding-rewind MCP 写入工具、命令行写删子命令与开始对话提示词中的回写引导。"
        case (.en, false):
            return "Takes effect immediately for coding-rewind MCP write tools, CLI write/delete subcommands, and Start Chat write-back prompts."
        }
    }

    static func cliPathRowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "命令行工具（PATH）"
        case .en: return "CLI in PATH"
        }
    }

    static func cliPathStatusHelp(_ status: CLIPathInstallStatus, in language: AppLanguage) -> String {
        if status.conflict {
            switch language {
            case .zhHans:
                return "检测到路径冲突：\(status.symlinkPath) 已被其他文件占用，为安全起见未自动覆盖。"
            case .en:
                return "Conflict detected at \(status.symlinkPath): occupied by another file and left untouched."
            }
        }
        if status.installed && status.onPath {
            switch language {
            case .zhHans:
                return "已链接 \(status.symlinkPath) 且所在目录已在 PATH 中，可直接在终端或 Agent 中运行 coding-rewind。"
            case .en:
                return "Linked at \(status.symlinkPath) and on PATH. Run coding-rewind directly from terminals or agents."
            }
        }
        if status.installed {
            switch language {
            case .zhHans:
                return "已链接 \(status.symlinkPath)，但所在目录尚未加入 PATH。请在 Shell 配置中手动添加 export PATH=\"$HOME/.local/bin:$PATH\"。"
            case .en:
                return "Linked at \(status.symlinkPath), but ~/.local/bin is not in PATH. Add export PATH=\"$HOME/.local/bin:$PATH\" to your shell profile."
            }
        }
        switch language {
        case .zhHans:
            return "尚未链接到 \(status.symlinkPath)。一键创建符号链接（不修改 Shell 配置文件），方便终端与 Agent 直接调用 coding-rewind。"
        case .en:
            return "Not linked at \(status.symlinkPath). Creates a symlink without editing shell profiles so terminals and agents can run coding-rewind."
        }
    }

    static func cliPathInstallButton(status: CLIPathInstallStatus, in language: AppLanguage) -> String {
        if status.conflict {
            switch language {
            case .zhHans: return "重试安装"
            case .en: return "Retry Install"
            }
        }
        if status.installed {
            switch language {
            case .zhHans: return "修复链接"
            case .en: return "Repair Symlink"
            }
        }
        switch language {
        case .zhHans: return "安装到 ~/.local/bin"
        case .en: return "Install to ~/.local/bin"
        }
    }

    static func cliPathErrorMessage(_ error: CLIPathInstallError, in language: AppLanguage) -> String {
        switch (language, error) {
        case (.zhHans, .conflict(let path, let reason)):
            return "未覆盖已有文件（\(path)）：\(reason)"
        case (.en, .conflict(let path, let reason)):
            return "Refused to overwrite \(path): \(reason)"
        case (.zhHans, .missingSourceBinary(let path)):
            return "未找到可执行的 coding-rewind 程序（\(path)），请先安装或修复插件。"
        case (.en, .missingSourceBinary(let path)):
            return "Executable coding-rewind binary not found at \(path). Install or repair the plugin first."
        case (.zhHans, .invalidTargetDirectory(let raw)):
            return "目标目录无效：\(raw)"
        case (.en, .invalidTargetDirectory(let raw)):
            return "Invalid target directory: \(raw)"
        case (.zhHans, .ioError(let detail)):
            return "创建符号链接失败：\(detail)"
        case (.en, .ioError(let detail)):
            return "Failed to install symlink: \(detail)"
        }
    }
}
