// SPDX-License-Identifier: MIT

import Foundation

public protocol SelectionCapturing: Sendable {
    func captureFrontmostSelection() async throws -> CapturedSelection
}

public enum SelectionCaptureOutcome: Equatable, Sendable {
    case ignoredBusy
    case saved(cardID: String, sourceTitle: String)
    case queuedOffline(cardID: String)
    case failed(RewindError)
}

public enum StatusFilter: String, CaseIterable, Equatable, Sendable {
    case all
    case ready
    case pending

    public func label(in language: AppLanguage) -> String {
        L10n.statusFilterLabel(self, in: language)
    }

    public var label: String {
        label(in: .zhHans)
    }
}

public struct MenuStatusSnapshot: Equatable, Sendable {
    public enum ConnectionState: Equatable, Sendable {
        case configured(hostSummary: String, baseURL: URL)
        case unconfigured
    }

    public enum AttentionIssue: Equatable, Hashable, Sendable {
        case accessibilityPermission
        case activeHostPlugin(ConversationHost)
    }

    public struct RecentCardItem: Equatable, Sendable, Identifiable {
        public let id: String
        public let titlePreview: String
        public let sourcePlatform: String
        public let isChecked: Bool

        public init(id: String, titlePreview: String, sourcePlatform: String, isChecked: Bool) {
            self.id = id
            self.titlePreview = titlePreview
            self.sourcePlatform = sourcePlatform
            self.isChecked = isChecked
        }
    }

    public let isHUDVisible: Bool
    public let hotCardCount: Int
    public let checkedCardCount: Int
    public let pendingOutboxCount: Int
    public let connection: ConnectionState
    public let isPluginReady: Bool
    public let isDSHPluginReady: Bool
    public let pluginSummary: String
    public let isAccessibilityTrusted: Bool
    public let recentCards: [RecentCardItem]
    public let conversationHost: ConversationHost
    public let language: AppLanguage

    public init(
        isHUDVisible: Bool,
        hotCardCount: Int,
        checkedCardCount: Int,
        pendingOutboxCount: Int,
        connection: ConnectionState,
        isPluginReady: Bool,
        isDSHPluginReady: Bool = false,
        pluginSummary: String,
        isAccessibilityTrusted: Bool,
        recentCards: [RecentCardItem],
        conversationHost: ConversationHost = .antigravity,
        language: AppLanguage = .zhHans
    ) {
        self.isHUDVisible = isHUDVisible
        self.hotCardCount = hotCardCount
        self.checkedCardCount = checkedCardCount
        self.pendingOutboxCount = pendingOutboxCount
        self.connection = connection
        self.isPluginReady = isPluginReady
        self.isDSHPluginReady = isDSHPluginReady
        self.pluginSummary = pluginSummary
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.recentCards = recentCards
        self.conversationHost = conversationHost
        self.language = language
    }

    public var headerTitle: String {
        L10n.menuHeaderTitle(hotCardCount: hotCardCount, pendingOutboxCount: pendingOutboxCount, in: language)
    }

    public var headerSubtitle: String {
        L10n.menuHeaderSubtitle(connection: connection, in: language)
    }

    public var toggleHUDTitle: String {
        L10n.menuToggleHUDTitle(isHUDVisible: isHUDVisible, in: language)
    }

    public var attentionIssues: [AttentionIssue] {
        var issues: [AttentionIssue] = []
        if !isAccessibilityTrusted {
            issues.append(.accessibilityPermission)
        }
        switch conversationHost {
        case .antigravity where !isPluginReady:
            issues.append(.activeHostPlugin(.antigravity))
        case .dsh where !isDSHPluginReady:
            issues.append(.activeHostPlugin(.dsh))
        case .antigravity, .dsh:
            break
        }
        return issues
    }

    public var attentionTitle: String? {
        L10n.menuAttentionTitle(issues: attentionIssues, in: language)
    }
}

public enum ConnectionCheckOutcome: Equatable, Sendable {
    case localOnly
    case missingToken
    case verified
    case failed(RewindError)
}

public struct PendingDeleteConfirmation: Equatable, Sendable {
    public let cardIDs: [String]
    public let allOfflinePending: Bool

    public init(cardIDs: [String], allOfflinePending: Bool) {
        self.cardIDs = cardIDs
        self.allOfflinePending = allOfflinePending
    }
}

public struct CardDetail: Equatable, Sendable {
    public let context: CaptureContext?
    public let notes: [SnippetNote]
    public let isCompleteFromServer: Bool

    public init(
        context: CaptureContext? = nil,
        notes: [SnippetNote] = [],
        isCompleteFromServer: Bool
    ) {
        self.context = context
        self.notes = notes
        self.isCompleteFromServer = isCompleteFromServer
    }
}

public enum CardDetailLoadState: Equatable, Sendable {
    case idle
    case loading(partial: CardDetail?)
    case loaded(CardDetail)
    case failed(partial: CardDetail?, message: String)
}

public struct ConversationDraft: Equatable, Sendable {
    public var cardIDs: [String]
    public var text: String
    public var isEdited: Bool
    public var targetHost: ConversationHost?
    public var mode: ConversationPromptMode

    public init(
        cardIDs: [String],
        text: String,
        isEdited: Bool = false,
        targetHost: ConversationHost? = nil,
        mode: ConversationPromptMode = .standard
    ) {
        self.cardIDs = cardIDs
        self.text = text
        self.isEdited = isEdited
        self.targetHost = targetHost
        self.mode = mode
    }
}
