// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

extension AppStrings {
    static func hudSectionTitle(_ section: HUDSection, unplacedCount: Int?, in language: AppLanguage) -> String {
        switch (section, language) {
        case (.allHistory, .zhHans): return "全部历史"
        case (.allHistory, .en): return "All History"
        case (.hot, .zhHans): return "近 72h"
        case (.hot, .en): return "Last 72h"
        case (.unplaced, .zhHans): return unplacedCount.map { "未落位 · \($0)" } ?? "未落位"
        case (.unplaced, .en): return unplacedCount.map { "Unplaced · \($0)" } ?? "Unplaced"
        case (.map, .zhHans), (.place, .zhHans): return "地图"
        case (.map, .en), (.place, .en): return "Map"
        }
    }

    static func placeKindColumnTitle(_ kind: PlaceKind, in language: AppLanguage) -> String {
        switch (kind, language) {
        case (.project, .zhHans): return "项目"
        case (.topic, .zhHans): return "主题"
        case (.person, .zhHans): return "人物"
        case (.project, .en): return "Projects"
        case (.topic, .en): return "Topics"
        case (.person, .en): return "People"
        }
    }

    static func placeMapEmpty(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "还没有位置。点击上方「+ 新建项目」即可创建。"
        case .en: return "No places yet. Click \"+ New Project\" above to create one."
        }
    }

    static func backToMapButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "← 地图"
        case .en: return "← Map"
        }
    }

    static func browseEmpty(_ section: HUDSection, in language: AppLanguage) -> String {
        switch (section, language) {
        case (.place, .zhHans): return "该位置还没有片段。"
        case (.place, .en): return "No clips in this place yet."
        case (_, .zhHans): return "没有未落位的片段。"
        case (_, .en): return "No unplaced clips."
        }
    }

    static func placePickerPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "落位到或输入新项目名…（回车确认，Esc 取消）"
        case .en: return "Place into or type new project… (Return to apply, Esc to cancel)"
        }
    }

    static func placePickerNoMatch(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "没有匹配的位置。"
        case .en: return "No matching place."
        }
    }

    static func placePickerCreateRow(query: String, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "+ 新建项目「\(query)」"
        case .en: return "+ Create project \"\(query)\""
        }
    }

    static func placePickerOptionsToggle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "别名 / 路径"
        case .en: return "Aliases / Ref"
        }
    }

    static func placePickerAliasesPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "别名（逗号分隔，可选）"
        case .en: return "Aliases (comma-separated, optional)"
        }
    }

    static func placePickerRefPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "工作区路径或引用，如 ~/Writing/paper（可选）"
        case .en: return "Workspace path or ref, e.g. ~/Writing/paper (optional)"
        }
    }

    static func createProjectChipTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "+ 新建项目"
        case .en: return "+ New Project"
        }
    }

    static func placeCreateTitlePlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "项目名称（如 著作权论文）"
        case .en: return "Project title (e.g. Copyright Paper)"
        }
    }

    static func placeCreateSubmitButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "创建项目"
        case .en: return "Create Project"
        }
    }

    static func placeCreatingButton(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "创建中…"
        case .en: return "Creating…"
        }
    }

    static func paletteSearchPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "搜索全部历史、项目、标签或原文…"
        case .en: return "Search all history, places, tags, or verbatim…"
        }
    }

    static func paletteSearchClearLabel(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "清空搜索"
        case .en: return "Clear search"
        }
    }

    static func paletteSearchAllHistoryBadge(count: Int, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "全库 \(count) 条"
        case .en: return "\(count) in all"
        }
    }

    static func paletteContextCardHeading(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "当时在讨论什么"
        case .en: return "What was being discussed"
        }
    }

    static func paletteEmptyInspectorText(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "在左侧选中一条片段，即可查看当时讨论语境与完整原文。"
        case .en: return "Select a clip on the left to inspect its context and full verbatim text."
        }
    }

    static func paletteShortcutBarHint(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "↑↓ 切换 · ⏎ 复制带脉络 · ⌘O 来源 · ⌘P 落位 · ⌘⏎ 接聊 · ⌘E 归档 · Esc 收起"
        case .en: return "↑↓ Move · ⏎ Copy w/ Context · ⌘O Source · ⌘P Place · ⌘⏎ Chat · ⌘E Archive · Esc Dismiss"
        }
    }

    static func addPlaceHelp(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "落位 (⌘P)"
        case .en: return "Place (⌘P)"
        }
    }

    static func removePlaceLabel(title: String, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "移除位置 \(title)"
        case .en: return "Remove place \(title)"
        }
    }

    static func snippetStatusBadge(_ status: SnippetStatus, in language: AppLanguage) -> String {
        switch status {
        case .pending: return CardStatus.pending.badgeText(in: language)
        case .ready: return CardStatus.ready.badgeText(in: language)
        case .synthesized:
            switch language {
            case .zhHans: return "已归档"
            case .en: return "Archived"
            }
        }
    }
}
