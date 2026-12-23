// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

extension AXID.Settings {
    package static let selectionPopupScope = "settings.selectionPopup.scope"
    package static let chatGPTWebBacklink = "settings.capture.chatGPTWebBacklink"
}

extension AXID.SelectionPopup {
    package static let placeBadge = "selectionPopup.placeBadge"
    package static let placePopover = "selectionPopup.placePopover"
    package static let placeSearch = "selectionPopup.placePopover.search"
    package static let placeAuto = "selectionPopup.placePopover.auto"
    package static let placeCreate = "selectionPopup.placePopover.create"

    package static func placeOption(_ tag: String) -> String {
        "selectionPopup.placePopover.option.\(tag)"
    }
}

enum SelectionPopupStrings {
    static func autoBadge(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "自动"
        case .en: return "Auto"
        }
    }

    static func autoMenuOption(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "自动（AI 归类）"
        case .en: return "Auto (AI Categorize)"
        }
    }

    static func placeBadgeAccessibilityLabel(placeTitle: String?, in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            if let placeTitle {
                return "当前项目：\(placeTitle)，点击切换"
            }
            return "当前项目：自动归类，点击切换"
        case .en:
            if let placeTitle {
                return "Target project: \(placeTitle). Click to switch"
            }
            return "Target project: Auto. Click to switch"
        }
    }

    static func placeSearchPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "筛选或新建项目…"
        case .en: return "Filter or create project…"
        }
    }

    static func createProjectRow(title: String, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "+ 新建项目“\(title)”"
        case .en: return "+ New Project \"\(title)\""
        }
    }

    static func creatingProjectStatus(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "正在新建项目…"
        case .en: return "Creating project…"
        }
    }

    static func noMatchingPlaces(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "没有匹配的项目"
        case .en: return "No matching projects"
        }
    }

    static func scopeTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "生效范围"
        case .en: return "Active Scope"
        }
    }

    static func scopeOptionTitle(_ scope: SelectionPopupScope, in language: AppLanguage) -> String {
        switch (scope, language) {
        case (.recommendedApps, .zhHans): return "推荐的 AI 与阅读应用"
        case (.recommendedApps, .en): return "Recommended AI & Reading Apps"
        case (.allApps, .zhHans): return "全部应用（排除编辑器与输入框）"
        case (.allApps, .en): return "All Apps (Excludes Editors & Inputs)"
        }
    }

    static func scopeHelp(_ scope: SelectionPopupScope, in language: AppLanguage) -> String {
        switch (scope, language) {
        case (.recommendedApps, .zhHans):
            return "在 ChatGPT、Antigravity、Gemini 及常见阅读/聊天应用中生效；自动跳过自带胶囊的 DSH 与浏览器扩展覆盖的网页。"
        case (.recommendedApps, .en):
            return "Active in ChatGPT, Antigravity, Gemini, and common reading/chat apps. Automatically skips DSH and browsers handled by the Web Clipper."
        case (.allApps, .zhHans):
            return "在大多数 macOS 应用中生效，自动排除代码编辑器、终端、密码管理器、浏览器、DSH 与输入框。"
        case (.allApps, .en):
            return "Active across macOS apps while automatically excluding IDEs, terminals, password managers, browsers, DSH, and editable inputs."
        }
    }

    static func chatGPTWebBacklinkTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "ChatGPT 桌面端自动获取原会话链接"
        case .en: return "Fetch ChatGPT Web Session Link Automatically"
        }
    }

    static func chatGPTWebBacklinkHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans:
            return "默认关闭以避免切换标签和闪屏，仅使用窗口标题与被动回链。开启后会在首次暂存时模拟点击“Open on chatgpt.com”获取原链接。"
        case .en:
            return "Off by default to prevent tab flashes; uses window title and passive URLs only. When enabled, clicks \"Open on chatgpt.com\" on first capture to resolve the web URL."
        }
    }
}
