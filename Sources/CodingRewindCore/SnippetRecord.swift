// SPDX-License-Identifier: MIT

import Foundation

public enum SnippetStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending
    case ready
    case synthesized
}

public enum SnippetStatusFilter: String, Codable, CaseIterable, Equatable, Sendable {
    case active
    case ready
    case pending
    case synthesized
    case all
}

public enum SnippetDataOrigin: String, Codable, Equatable, Hashable, Sendable {
    case remote
    case localCache
    case offlinePending
}

public enum SnippetResolutionMode: Codable, Equatable, Sendable {
    case online
    case localOnly
    case offlineFallback(reason: String)
}

public struct SnippetRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let status: SnippetStatus
    public let sourcePlatform: String
    public let title: String?
    public let sessionTopic: String?
    public let contextSummary: String?
    public let keywords: [String]
    public let tags: [String]
    public let places: [PlaceRef]
    public let color: SnippetColor?
    public let role: SnippetRole?
    public let links: [SnippetLink]
    public let sourceTitle: String
    public let sourceURL: String?
    public let verbatimText: String
    public let createdAt: Date
    public let dataOrigin: SnippetDataOrigin
    public let conversationContext: CaptureContext?
    public let notes: [SnippetNote]
    public let hasOriginal: Bool
    public let messageAnchor: MessageAnchor?

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case sourcePlatform
        case title
        case sessionTopic
        case contextSummary
        case keywords
        case tags
        case places
        case color
        case role
        case links
        case sourceTitle
        case sourceURL
        case verbatimText
        case createdAt
        case dataOrigin
        case conversationContext
        case notes
        case hasOriginal
        case messageAnchor
    }

    public init(
        id: String,
        status: SnippetStatus,
        sourcePlatform: String,
        title: String? = nil,
        sessionTopic: String? = nil,
        contextSummary: String? = nil,
        keywords: [String] = [],
        sourceTitle: String,
        sourceURL: String? = nil,
        verbatimText: String,
        createdAt: Date,
        dataOrigin: SnippetDataOrigin,
        conversationContext: CaptureContext? = nil,
        tags: [String] = [],
        links: [SnippetLink] = [],
        notes: [SnippetNote] = [],
        hasOriginal: Bool = false,
        messageAnchor: MessageAnchor? = nil
    ) {
        self.id = id
        self.status = status
        self.sourcePlatform = sourcePlatform
        self.title = title
        self.sessionTopic = sessionTopic
        self.contextSummary = contextSummary
        self.keywords = keywords
        self.tags = tags
        self.places = PlaceRef.refs(inTags: tags)
        self.color = SnippetColor.first(inTags: tags)
        self.role = SnippetRole.first(inTags: tags)
        self.links = links
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.verbatimText = verbatimText
        self.createdAt = createdAt
        self.dataOrigin = dataOrigin
        self.conversationContext = conversationContext
        self.notes = notes
        self.hasOriginal = hasOriginal
        self.messageAnchor = messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.status = try container.decode(SnippetStatus.self, forKey: .status)
        self.sourcePlatform = try container.decode(String.self, forKey: .sourcePlatform)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.sessionTopic = try container.decodeIfPresent(String.self, forKey: .sessionTopic)
        self.contextSummary = try container.decodeIfPresent(String.self, forKey: .contextSummary)
        self.keywords = try container.decodeIfPresent([String].self, forKey: .keywords) ?? []
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.places = PlaceRef.refs(inTags: tags)
        let decodedColor = try container.decodeIfPresent(SnippetColor.self, forKey: .color)
        self.color = SnippetColor.first(inTags: tags) ?? decodedColor
        let decodedRole = try container.decodeIfPresent(SnippetRole.self, forKey: .role)
        self.role = SnippetRole.first(inTags: tags) ?? decodedRole
        self.links = try container.decodeIfPresent([SnippetLink].self, forKey: .links) ?? []
        self.sourceTitle = try container.decode(String.self, forKey: .sourceTitle)
        self.sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
        self.verbatimText = try container.decode(String.self, forKey: .verbatimText)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.dataOrigin = try container.decode(SnippetDataOrigin.self, forKey: .dataOrigin)
        self.conversationContext = try container.decodeIfPresent(CaptureContext.self, forKey: .conversationContext)
        self.notes = try container.decodeIfPresent([SnippetNote].self, forKey: .notes) ?? []
        self.hasOriginal = try container.decodeIfPresent(Bool.self, forKey: .hasOriginal) ?? false
        let decodedAnchor = try container.decodeIfPresent(MessageAnchor.self, forKey: .messageAnchor)
        self.messageAnchor = decodedAnchor.flatMap { $0.isEmpty ? nil : $0 }
    }

    public var isUnplaced: Bool {
        (status == .ready || status == .synthesized) && places.isEmpty
    }

    public func withConversationContext(_ conversationContext: CaptureContext?) -> SnippetRecord {
        withAttachments(conversationContext: conversationContext, notes: notes)
    }

    public func withAttachments(
        conversationContext: CaptureContext?,
        notes: [SnippetNote]
    ) -> SnippetRecord {
        SnippetRecord(
            id: id,
            status: status,
            sourcePlatform: sourcePlatform,
            title: title,
            sessionTopic: sessionTopic,
            contextSummary: contextSummary,
            keywords: keywords,
            sourceTitle: sourceTitle,
            sourceURL: sourceURL,
            verbatimText: verbatimText,
            createdAt: createdAt,
            dataOrigin: dataOrigin,
            conversationContext: conversationContext,
            tags: tags,
            links: links,
            notes: notes,
            hasOriginal: hasOriginal,
            messageAnchor: messageAnchor ?? conversationContext?.messageAnchor
        )
    }
}
