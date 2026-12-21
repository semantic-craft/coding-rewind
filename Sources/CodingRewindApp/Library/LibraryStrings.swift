// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

extension AppStrings {
    static func libraryWindowTitle(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "Coding Rewind 资料库"
        case .en: return "Coding Rewind Library"
        }
    }

    static func openLibraryMenu(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "打开资料库"
        case .en: return "Open Library"
        }
    }

    static func librarySearchPlaceholder(in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "搜索代码、提问、会话或笔记（⌘F）"
        case .en: return "Search code, prompts, sessions, or notes (⌘F)"
        }
    }

    static func libraryLayoutTitle(_ mode: LibraryLayoutMode, in language: AppLanguage) -> String {
        switch (mode, language) {
        case (.bentoCards, .zhHans): return "卡片墙"
        case (.bentoCards, .en): return "Cards"
        case (.sessionTimeline, .zhHans): return "会话时间轴"
        case (.sessionTimeline, .en): return "Sessions"
        case (.readingStrip, .zhHans): return "折叠串读"
        case (.readingStrip, .en): return "Reading Strip"
        }
    }

    static func libraryScopeTitle(
        _ scope: LibraryScope,
        placeTitle: (PlaceRef) -> String,
        in language: AppLanguage
    ) -> String {
        switch scope {
        case .all:
            return language == .zhHans ? "全部片段" : "All Clips"
        case .unplacedInbox:
            return language == .zhHans ? "未落位收件箱" : "Unplaced Inbox"
        case .tensions:
            return language == .zhHans ? "待消化张力" : "Tensions"
        case .hot72Hours:
            return language == .zhHans ? "最近 72 小时" : "Last 72 Hours"
        case .archived:
            return language == .zhHans ? "已归档" : "Archived"
        case .source(.geminiWeb):
            return language == .zhHans ? "Gemini 网页" : "Gemini Web"
        case .source(.antigravity):
            return "Antigravity"
        case .source(.chatGPTApp):
            return language == .zhHans ? "ChatGPT 客户端" : "ChatGPT App"
        case .source(.x):
            return language == .zhHans ? "X 帖子" : "X Posts"
        case .place(let ref):
            return placeTitle(ref)
        }
    }

    static func librarySidebarSectionViews(in language: AppLanguage) -> String {
        language == .zhHans ? "视图" : "Views"
    }

    static func librarySidebarSectionSources(in language: AppLanguage) -> String {
        language == .zhHans ? "采集源" : "Sources"
    }

    static func librarySidebarSectionPlaces(_ kind: PlaceKind, in language: AppLanguage) -> String {
        AppStrings.placeKindColumnTitle(kind, in: language)
    }

    static func libraryHitSlotBadge(_ slot: SearchHitSlot, in language: AppLanguage) -> String {
        switch (slot, language) {
        case (.metadata, .zhHans): return "标题/标签命中"
        case (.metadata, .en): return "Metadata Match"
        case (.verbatimBody, .zhHans): return "代码/正文命中"
        case (.verbatimBody, .en): return "Excerpt Match"
        case (.promptContext, .zhHans): return "提问脉络命中"
        case (.promptContext, .en): return "Prompt Match"
        case (.agentNote, .zhHans): return "笔记命中"
        case (.agentNote, .en): return "Note Match"
        }
    }

    static func librarySourceDisplayName(
        source: CaptureSourceKind?,
        platform: String,
        in language: AppLanguage
    ) -> String {
        switch source {
        case .geminiWeb:
            return language == .zhHans ? "Gemini 网页" : "Gemini Web"
        case .antigravity:
            return "Antigravity"
        case .chatGPTApp:
            return language == .zhHans ? "ChatGPT 客户端" : "ChatGPT App"
        case .x:
            return "X"
        case nil:
            return "#\(platform)"
        }
    }

    static func libraryTriageHeadline(remaining: Int, triaged: Int, in language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "待分拣 \(remaining) 条 · 本次已整理 \(triaged) 条"
        case .en: return "\(remaining) unplaced · \(triaged) triaged this session"
        }
    }

    static func librarySuggestionReason(
        _ reason: SuggestedPlaceCandidate.MatchReason,
        in language: AppLanguage
    ) -> String {
        switch (reason, language) {
        case (.sameSessionInherited, .zhHans): return "同会话继承"
        case (.sameSessionInherited, .en): return "Same Session"
        case (.keywordAlias, .zhHans): return "词表匹配"
        case (.keywordAlias, .en): return "Keyword Match"
        }
    }

    static func libraryAcceptAndNextButton(in language: AppLanguage) -> String {
        language == .zhHans ? "采纳并下一条 ↩" : "Accept & Next ↩"
    }

    static func libraryChoosePlaceButton(in language: AppLanguage) -> String {
        language == .zhHans ? "落位…" : "Place…"
    }

    static func libraryEmptyScopeTitle(in language: AppLanguage) -> String {
        language == .zhHans ? "当前范围暂无片段" : "No clips in this scope"
    }

    static func libraryHandoffSelectedCount(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "已暂存 \(count) 条片段" : "\(count) clips staged"
    }

    static func libraryBatchPlaceButton(in language: AppLanguage) -> String {
        language == .zhHans ? "落位…" : "Place…"
    }

    static func libraryClearSelectionButton(in language: AppLanguage) -> String {
        language == .zhHans ? "清空" : "Clear"
    }

    static func librarySessionClipsBadge(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "\(count) 条摘录" : "\(count) clips"
    }

    static func librarySessionOpeningLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "首轮开场" : "Session Opening"
    }

    static func libraryPrecedingPromptLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "紧邻提问" : "Preceding Prompt"
    }

    static func libraryVerbatimExcerptLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "原始摘录" : "Verbatim Excerpt"
    }

    static func libraryCopyExcerptButton(in language: AppLanguage) -> String {
        language == .zhHans ? "拷贝摘录" : "Copy Excerpt"
    }

    static func libraryRecentTurnsLabel(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "近期对话轮次 (\(count))" : "Recent Turns (\(count))"
    }

    static func libraryNotesSectionLabel(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "AI 与个人笔记 (\(count))" : "Notes (\(count))"
    }

    static func libraryNotePlaceholder(in language: AppLanguage) -> String {
        language == .zhHans ? "追加一条脉络笔记…" : "Append a note…"
    }

    static func libraryAddNoteButton(in language: AppLanguage) -> String {
        language == .zhHans ? "追加" : "Add"
    }

    static func libraryRelatedClipsLabel(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "同位置关联片段 (\(count))" : "Related Clips in Place (\(count))"
    }

    static func libraryMergeStartChatButton(in language: AppLanguage) -> String {
        language == .zhHans ? "合并开始对话" : "Merge & Start Chat"
    }

    static func libraryUnarchiveButton(in language: AppLanguage) -> String {
        language == .zhHans ? "取消归档" : "Unarchive"
    }

    static func libraryArchiveButton(in language: AppLanguage) -> String {
        language == .zhHans ? "归档" : "Archive"
    }

    static func libraryDeleteButton(in language: AppLanguage) -> String {
        language == .zhHans ? "删除" : "Delete"
    }

    static func libraryEmptyInspectorHint(in language: AppLanguage) -> String {
        language == .zhHans
            ? "选择一条片段查看完整对话脉络、原始代码与关联沉淀"
            : "Select a clip to inspect full provenance, verbatim code, and related clips"
    }

    static func libraryClearSearchLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "清空搜索" : "Clear search"
    }

    static func libraryInspectorToggleHelp(in language: AppLanguage) -> String {
        language == .zhHans ? "显示或隐藏右侧脉络栏 (⌘I)" : "Toggle Inspector (⌘I)"
    }

    static func libraryEditMetadataHelp(in language: AppLanguage) -> String {
        language == .zhHans
            ? "内联编辑标题、会话主题、摘要、关键词、角色与自定义标签"
            : "Edit title, session topic, summary, keywords, role, and custom tags"
    }

    static func libraryKnowledgeLinksLabel(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "知识脉络 (\(count))" : "Knowledge Links (\(count))"
    }

    static func libraryLinkDirectionLabel(
        kind: SnippetLinkKind,
        direction: SnippetLinkDirection,
        in language: AppLanguage
    ) -> String {
        switch (kind, direction, language) {
        case (.supports, .outgoing, .zhHans): return "支持"
        case (.supports, .outgoing, .en): return "Supports"
        case (.supports, .incoming, .zhHans): return "被支持"
        case (.supports, .incoming, .en): return "Supported by"
        case (.contradicts, .outgoing, .zhHans): return "反驳"
        case (.contradicts, .outgoing, .en): return "Contradicts"
        case (.contradicts, .incoming, .zhHans): return "被反驳"
        case (.contradicts, .incoming, .en): return "Contradicted by"
        case (.answers, .outgoing, .zhHans): return "回答"
        case (.answers, .outgoing, .en): return "Answers"
        case (.answers, .incoming, .zhHans): return "已获回答"
        case (.answers, .incoming, .en): return "Answered by"
        case (.supersedes, .outgoing, .zhHans): return "取代"
        case (.supersedes, .outgoing, .en): return "Supersedes"
        case (.supersedes, .incoming, .zhHans): return "已被取代"
        case (.supersedes, .incoming, .en): return "Superseded by"
        case (.derivesFrom, .outgoing, .zhHans): return "提炼自"
        case (.derivesFrom, .outgoing, .en): return "Derives from"
        case (.derivesFrom, .incoming, .zhHans): return "派生出"
        case (.derivesFrom, .incoming, .en): return "Derived into"
        }
    }

    static func libraryDanglingLinkTitle(_ id: String, in language: AppLanguage) -> String {
        language == .zhHans ? "未加载片段 (\(id))" : "Unloaded clip (\(id))"
    }

    static func libraryRemoveLinkHelp(in language: AppLanguage) -> String {
        language == .zhHans ? "移除这条关系" : "Remove this link"
    }

    static func librarySupersededBannerText(_ peerTitle: String, in language: AppLanguage) -> String {
        language == .zhHans ? "已被「\(peerTitle)」取代" : "Superseded by \"\(peerTitle)\""
    }

    static func libraryViewSupersedingClipButton(in language: AppLanguage) -> String {
        language == .zhHans ? "查看新卡" : "View Newer"
    }

    static func libraryTensionKindTitle(_ kind: KnowledgeTensionKind, in language: AppLanguage) -> String {
        switch (kind, language) {
        case (.contradiction, .zhHans): return "观点冲突"
        case (.contradiction, .en): return "Contradiction"
        case (.answeredOpenQuestion, .zhHans): return "已答待收口"
        case (.answeredOpenQuestion, .en): return "Answered Question"
        case (.openQuestion, .zhHans): return "待解问题"
        case (.openQuestion, .en): return "Open Question"
        case (.unsupportedClaim, .zhHans): return "缺证主张"
        case (.unsupportedClaim, .en): return "Unsupported Claim"
        case (.supersededActive, .zhHans): return "已被取代"
        case (.supersededActive, .en): return "Superseded"
        case (.expiringHot, .zhHans): return "临期未消化"
        case (.expiringHot, .en): return "Expiring Soon"
        }
    }

    static func libraryTensionsBannerHeadline(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans
            ? "检出 \(count) 项待消化张力 · 点击聚焦或带入宿主梳理"
            : "\(count) active knowledge tension\(count == 1 ? "" : "s") · click to focus or send to host"
    }

    static func libraryTensionSendToChatButton(in language: AppLanguage) -> String {
        language == .zhHans ? "带入梳理" : "Review in Chat"
    }

    static func libraryEmptyTensionsHint(in language: AppLanguage) -> String {
        language == .zhHans
            ? "当前没有待消化张力 · 在接聊时切换「主动阅读梳理」即可自动沉淀角色与关系"
            : "No active knowledge tensions · use Active Reading mode in chat handoff to synthesize roles and links"
    }

    static func libraryReadingStripExpandAll(in language: AppLanguage) -> String {
        language == .zhHans ? "全部展开" : "Expand All"
    }

    static func libraryReadingStripCollapseAll(in language: AppLanguage) -> String {
        language == .zhHans ? "全部折叠" : "Collapse All"
    }

    static func libraryReadingStripExpandExcerpt(in language: AppLanguage) -> String {
        language == .zhHans ? "展开摘录" : "Expand Excerpt"
    }

    static func libraryReadingStripCollapseExcerpt(in language: AppLanguage) -> String {
        language == .zhHans ? "折叠摘录" : "Collapse Excerpt"
    }

    static func libraryReadingStripFocusInspector(in language: AppLanguage) -> String {
        language == .zhHans ? "聚焦右侧" : "Inspect"
    }

    static func libraryReadingStripOpenSource(in language: AppLanguage) -> String {
        language == .zhHans ? "跳回原处" : "Open Source"
    }

    static func libraryReadingStripItemCount(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "共 \(count) 条片段" : "\(count) clip\(count == 1 ? "" : "s")"
    }

    static func libraryReadingStripTensionSummary(tensions: Int, clips: Int, in language: AppLanguage) -> String {
        language == .zhHans
            ? "\(tensions) 项张力 · 涉及 \(clips) 条片段"
            : "\(tensions) tension\(tensions == 1 ? "" : "s") · \(clips) clip\(clips == 1 ? "" : "s")"
    }

    static func libraryCompareWithFocusedButton(in language: AppLanguage) -> String {
        language == .zhHans ? "与当前卡对照" : "Compare with Focused"
    }

    static func libraryReadingStripOtherClipsHeading(in language: AppLanguage) -> String {
        language == .zhHans ? "其他张力片段" : "Other Clips"
    }

    static func libraryCompareBenchTitle(count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "并排对照 (\(count)/4)" : "Compare Bench (\(count)/4)"
    }

    static func libraryCompareButton(in language: AppLanguage) -> String {
        language == .zhHans ? "并排对照" : "Compare"
    }

    static func libraryCompareShortcutButton(in language: AppLanguage) -> String {
        language == .zhHans ? "并排对照 ⌥D" : "Compare ⌥D"
    }

    static func libraryCompareCloseButton(in language: AppLanguage) -> String {
        language == .zhHans ? "退出对照" : "Close Compare"
    }

    static func libraryCompareRemoveClipHelp(in language: AppLanguage) -> String {
        language == .zhHans ? "从对照台移除" : "Remove from Compare"
    }

    static func libraryCompareWithPeerHelp(in language: AppLanguage) -> String {
        language == .zhHans ? "并排对照此对片段" : "Compare pair side by side"
    }

    static func libraryCompareTabSynthesis(in language: AppLanguage) -> String {
        language == .zhHans ? "跨卡综合" : "Synthesize"
    }

    static func libraryCompareTabLinks(in language: AppLanguage) -> String {
        language == .zhHans ? "微调关系" : "Adjust Link"
    }

    static func libraryCompareSynthTitlePlaceholder(in language: AppLanguage) -> String {
        language == .zhHans ? "综合卡标题（可选）" : "Synthesis title (optional)"
    }

    static func libraryCompareSynthBodyPlaceholder(in language: AppLanguage) -> String {
        language == .zhHans
            ? "写下跨卡综合结论、裁决或待验证假设…"
            : "Write a cross-clip synthesis, decision, or open question…"
    }

    static func libraryCompareSynthCreateButton(in language: AppLanguage) -> String {
        language == .zhHans ? "生成综合卡" : "Create Synthesis"
    }

    static func libraryCompareLinkSourceLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "源卡" : "Source"
    }

    static func libraryCompareLinkKindLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "关系" : "Relation"
    }

    static func libraryCompareLinkTargetLabel(in language: AppLanguage) -> String {
        language == .zhHans ? "目标卡" : "Target"
    }

    static func libraryCompareLinkRationalePlaceholder(in language: AppLanguage) -> String {
        language == .zhHans ? "关系理由（可选）" : "Rationale (optional)"
    }

    static func libraryCompareLinkAddButton(in language: AppLanguage) -> String {
        language == .zhHans ? "添加关系" : "Add Link"
    }

    static func libraryCompareExistingLinksLabel(_ count: Int, in language: AppLanguage) -> String {
        language == .zhHans ? "台内已有关系 (\(count))" : "Bench Links (\(count))"
    }

    static func libraryCompareSendToChatButton(in language: AppLanguage) -> String {
        language == .zhHans ? "带入梳理 ⌘↩" : "Review in Chat ⌘↩"
    }
}
