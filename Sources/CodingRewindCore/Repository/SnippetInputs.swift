// SPDX-License-Identifier: MIT

import Foundation

public struct SnippetCreateInput: Equatable, Sendable {
    public var text: String
    public var title: String?
    public var sessionTopic: String?
    public var contextSummary: String?
    public var keywords: [String]
    public var tags: [String]
    public var color: SnippetColor?
    public var role: SnippetRole?
    public var links: [SnippetLink]
    public var sourcePlatform: String
    public var sourceTitle: String?
    public var sourceURL: String?
    public var messageAnchor: MessageAnchor?
    public var conversationContext: CaptureContext?

    public init(
        text: String,
        title: String? = nil,
        sessionTopic: String? = nil,
        contextSummary: String? = nil,
        keywords: [String] = [],
        tags: [String] = [],
        color: SnippetColor? = nil,
        role: SnippetRole? = nil,
        links: [SnippetLink] = [],
        sourcePlatform: String = "agent",
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        messageAnchor: MessageAnchor? = nil,
        conversationContext: CaptureContext? = nil
    ) {
        self.text = text
        self.title = title
        self.sessionTopic = sessionTopic
        self.contextSummary = contextSummary
        self.keywords = keywords
        self.tags = tags
        self.color = color
        self.role = role
        self.links = links
        self.sourcePlatform = sourcePlatform
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.messageAnchor = messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
        self.conversationContext = conversationContext.flatMap { $0.isEmpty ? nil : $0 }
    }
}

public struct SnippetMetadataPatch: Equatable, Sendable {
    public var title: String?
    public var sessionTopic: String?
    public var contextSummary: String?
    public var keywords: [String]?
    public var addTags: [String]
    public var removeTags: [String]
    public var addLinks: [SnippetLink]
    public var removeLinks: [SnippetLinkRemoval]
    public var archived: Bool?

    public init(
        title: String? = nil,
        sessionTopic: String? = nil,
        contextSummary: String? = nil,
        keywords: [String]? = nil,
        addTags: [String] = [],
        removeTags: [String] = [],
        addLinks: [SnippetLink] = [],
        removeLinks: [SnippetLinkRemoval] = [],
        archived: Bool? = nil
    ) {
        self.title = title
        self.sessionTopic = sessionTopic
        self.contextSummary = contextSummary
        self.keywords = keywords
        self.addTags = addTags
        self.removeTags = removeTags
        self.addLinks = addLinks
        self.removeLinks = removeLinks
        self.archived = archived
    }

    public var isEmpty: Bool {
        title == nil
            && sessionTopic == nil
            && contextSummary == nil
            && keywords == nil
            && addTags.isEmpty
            && removeTags.isEmpty
            && addLinks.isEmpty
            && removeLinks.isEmpty
            && archived == nil
    }
}

public struct SnippetMetadataDraft: Equatable, Sendable {
    public var title: String
    public var sessionTopic: String
    public var contextSummary: String
    public var keywordsText: String
    public var customTagsText: String
    public var color: SnippetColor?
    public var role: SnippetRole?

    public init(
        title: String = "",
        sessionTopic: String = "",
        contextSummary: String = "",
        keywords: [String] = [],
        customTags: [String] = [],
        color: SnippetColor? = nil,
        role: SnippetRole? = nil
    ) {
        self.title = title
        self.sessionTopic = sessionTopic
        self.contextSummary = contextSummary
        self.keywordsText = Self.normalizeKeywords(keywords).joined(separator: ", ")
        self.customTagsText = MemosWireFormat.extractUserCustomTags(fromTags: customTags).joined(separator: " ")
        self.color = color
        self.role = role
    }

    public init(card: RewindCard) {
        self.init(
            title: card.title ?? "",
            sessionTopic: card.sessionTopic ?? "",
            contextSummary: card.contextSummary ?? "",
            keywords: card.keywords,
            customTags: card.customTags,
            color: card.color,
            role: card.role
        )
    }

    public init(item: LibraryClipItem) {
        self.init(
            title: item.metadataTitle ?? "",
            sessionTopic: item.sessionTopic ?? "",
            contextSummary: item.contextSummary ?? "",
            keywords: item.keywords,
            customTags: item.customTags,
            color: item.color,
            role: item.role
        )
    }

    public var parsedKeywords: [String] {
        Self.normalizeKeywords([keywordsText])
    }

    public func parsedCustomTags() throws -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        let rawTokens = customTagsText
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }
        var result: [String] = []
        var seen: Set<String> = []
        for token in rawTokens {
            guard let cleaned = MemosWireFormat.sanitizeCustomTag(token) else {
                throw RewindError.invalidMetadataUpdate("Invalid or reserved tag '\(token)'.")
            }
            if MemosWireFormat.isPlaceNamespaceTag(cleaned) {
                throw RewindError.invalidMetadataUpdate("Place tag '#\(cleaned)' must be managed via Places, not custom tags.")
            }
            if SnippetColor.isColorNamespaceTag(cleaned) {
                throw RewindError.invalidMetadataUpdate("Color tag '#\(cleaned)' must be managed via the color selector, not custom tags.")
            }
            if SnippetRole.isRoleNamespaceTag(cleaned) {
                throw RewindError.invalidMetadataUpdate("Role tag '#\(cleaned)' must be managed via the role selector, not custom tags.")
            }
            if seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    public func diffPatch(against original: SnippetMetadataDraft) throws -> SnippetMetadataPatch? {
        let currentTitle = Self.normalizeSingleLine(title)
        let originalTitle = Self.normalizeSingleLine(original.title)
        let currentSession = Self.normalizeSingleLine(sessionTopic)
        let originalSession = Self.normalizeSingleLine(original.sessionTopic)
        let currentContext = Self.normalizeSingleLine(contextSummary)
        let originalContext = Self.normalizeSingleLine(original.contextSummary)
        let currentKeywords = parsedKeywords
        let originalKeywords = original.parsedKeywords
        let currentTags = try parsedCustomTags()
        let originalTags = try original.parsedCustomTags()

        let originalTagKeys = Set(originalTags.map { $0.lowercased() })
        let currentTagKeys = Set(currentTags.map { $0.lowercased() })
        var addTags = currentTags.filter { !originalTagKeys.contains($0.lowercased()) }
        var removeTags = originalTags.filter { !currentTagKeys.contains($0.lowercased()) }
        if color != original.color {
            let colorDelta = SnippetColor.replacementTags(setting: color)
            addTags.append(contentsOf: colorDelta.addTags)
            removeTags.append(contentsOf: colorDelta.removeTags)
        }
        if role != original.role {
            let roleDelta = SnippetRole.replacementTags(setting: role)
            addTags.append(contentsOf: roleDelta.addTags)
            removeTags.append(contentsOf: roleDelta.removeTags)
        }

        let patch = SnippetMetadataPatch(
            title: currentTitle != originalTitle ? currentTitle : nil,
            sessionTopic: currentSession != originalSession ? currentSession : nil,
            contextSummary: currentContext != originalContext ? currentContext : nil,
            keywords: currentKeywords != originalKeywords ? currentKeywords : nil,
            addTags: addTags,
            removeTags: removeTags,
            archived: nil
        )
        return patch.isEmpty ? nil : patch
    }

    private static func normalizeSingleLine(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeKeywords(_ rawItems: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for rawItem in rawItems {
            for piece in rawItem.split(separator: ",") {
                let cleaned = normalizeSingleLine(String(piece))
                if !cleaned.isEmpty, seen.insert(cleaned.lowercased()).inserted {
                    result.append(cleaned)
                }
            }
        }
        return result
    }
}

public struct SnippetNoteInput: Equatable, Sendable {
    public var note: String
    public var author: String?

    public init(note: String, author: String? = nil) {
        self.note = note
        self.author = author
    }
}
