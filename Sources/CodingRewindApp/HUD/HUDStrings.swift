// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

extension AppStrings {
    static func syncNowHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "立即同步 (⌘R)"
        case .en: return "Sync Now (⌘R)"
        }
    }

    static func settingsLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "设置"
        case .en: return "Settings"
        }
    }

    static func settingsShortcutHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "设置… (⌘,)"
        case .en: return "Settings… (⌘,)"
        }
    }

    static func closeHUDLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "关闭片段浮窗"
        case .en: return "Close Clips HUD"
        }
    }

    static func closeHUDHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "关闭片段浮窗 (Esc)"
        case .en: return "Close Clips HUD (Esc)"
        }
    }

    static func dismissBannerLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "关闭提示"
        case .en: return "Dismiss Notice"
        }
    }

    static func updateReadyHUDTitle(version: SemanticVersion, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "新版本 v\(version.description) 已通过校验"
        case .en: return "Update v\(version.description) verified and ready"
        }
    }

    static func restartToUpdateShortButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "重启更新"
        case .en: return "Restart to Update"
        }
    }

    static func searchPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "搜索标题、摘要或原文…"
        case .en: return "Search title, summary, or text…"
        }
    }

    static func searchAccessibilityLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "搜索标题、摘要或原文"
        case .en: return "Search title, summary, or text"
        }
    }

    static func keepClipsSkipArchiveButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "暂不归档，保留片段"
        case .en: return "Skip Archiving & Keep Clips"
        }
    }

    static func clearUnconfirmedButton(hostName: String, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已检查 \(hostName)，清除待确认请求"
        case .en: return "Checked \(hostName) — Clear Pending Request"
        }
    }

    static func selectedCountText(count: Int, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已选 \(count) 条"
        case .en: return "\(count) selected"
        }
    }

    static func archiveOnLaunchTitle(
        for host: ConversationHost = .antigravity,
        in language: AppLanguage
    ) -> String {
        switch (host, language) {
        case (.dsh, .zhHans): return "填入后归档"
        case (.dsh, .en): return "Archive after filling"
        case (.antigravity, .zhHans): return "发送后归档"
        case (.antigravity, .en): return "Archive After Send"
        }
    }

    static func archiveOnLaunchHelp(
        for host: ConversationHost = .antigravity,
        in language: AppLanguage
    ) -> String {
        switch (host, language) {
        case (.dsh, .zhHans):
            return "确认填入 DSH 新会话后，将所选片段从最近片段列表中移除。原文仍保留在 Memos 中。"
        case (.dsh, .en):
            return "Removes selected clips from the hot stream once confirmed filled into DSH. Original memos remain in Memos."
        case (.antigravity, .zhHans):
            return "成功发送后，将所选片段从最近片段列表中移除。原文仍保留在 Memos 中。"
        case (.antigravity, .en):
            return "Removes selected clips from the hot stream once sent. Original memos remain in Memos."
        }
    }

    static func conversationHostLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "对话应用"
        case .en: return "Chat App"
        }
    }

    static func emptyStateHeading(isAllCardsEmpty: Bool, in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            return isAllCardsEmpty ? "近 72 小时没有保存的片段" : "没有符合筛选条件的片段"
        case .en:
            return isAllCardsEmpty ? "No clips saved in the last 72 hours" : "No clips match the current filter"
        }
    }

    static func emptyBulletToggleAndLaunch(toggleInstruction: String, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "• \(toggleInstruction)，勾选片段后按 ⌘↵ 开始对话"
        case .en: return "• \(toggleInstruction), select clips, and press ⌘↵ to start a chat"
        }
    }

    static func emptyBulletMemosAndOffline(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "• 在设置中填写 Memos 服务地址和访问令牌后可同步，离线时也可保存片段"
        case .en: return "• Configure your Memos server URL and access token in Settings to sync; clips also save offline"
        }
    }

    static func clearFiltersButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "清除筛选"
        case .en: return "Clear Filters"
        }
    }

    static func pendingSyncBadge(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "待同步"
        case .en: return "Pending Sync"
        }
    }

    static func archiveClipLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "归档片段"
        case .en: return "Archive Clip"
        }
    }

    static func archiveClipHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "归档片段 (⌘E)，从最近片段中移除，原文仍保留在 Memos 中"
        case .en: return "Archive Clip (⌘E). Removes from hot stream; original remains in Memos."
        }
    }

    static func deleteClipLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "删除片段"
        case .en: return "Delete Clip"
        }
    }

    static func deleteClipHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "删除片段 (⌘⌫，按住 ⌥ 立即删除)"
        case .en: return "Delete Clip (⌘⌫, hold ⌥ to delete immediately)"
        }
    }

    static func copyClipTextMenu(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "拷贝原文"
        case .en: return "Copy Text"
        }
    }

    static func deleteClipMenuEllipsis(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "删除片段…"
        case .en: return "Delete Clip…"
        }
    }

    static func archiveSelectedShortButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "归档"
        case .en: return "Archive"
        }
    }

    static func archiveSelectedHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "归档已选片段 (⌘E)，原文仍保留在 Memos 中"
        case .en: return "Archive selected clips (⌘E). Originals remain in Memos."
        }
    }

    static func deleteSelectedShortButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "删除"
        case .en: return "Delete"
        }
    }

    static func deleteSelectedHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "删除已选片段 (⌘⌫，按住 ⌥ 立即删除)"
        case .en: return "Delete selected clips (⌘⌫, hold ⌥ to delete immediately)"
        }
    }

    static func deleteConfirmationMessage(count: Int, allOfflinePending: Bool, in language: AppLanguage) -> String {
        let noun = count == 1 ? "clip" : "clips"
        switch (language, allOfflinePending) {
        case (.zhHans, true):
            return "确定删除选中的 \(count) 条待同步片段？删除后将从本机移除。"
        case (.en, true):
            return "Delete \(count) pending \(noun)? This removes them from this Mac."
        case (.zhHans, false):
            return "确定彻底删除选中的 \(count) 条片段？将从 Memos 与本机永久移除且不可撤销。"
        case (.en, false):
            return "Permanently delete \(count) \(noun)? This removes them from Memos and cannot be undone."
        }
    }

    static func confirmDeleteButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "彻底删除"
        case .en: return "Delete"
        }
    }

    static func startupFailedAlertTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "Coding Rewind 未能启动"
        case .en: return "Coding Rewind Could Not Start"
        }
    }
}
