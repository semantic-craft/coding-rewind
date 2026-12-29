// SPDX-License-Identifier: MIT

import Foundation

public enum AIAccessMode: String, Codable, CaseIterable, Equatable, Sendable {
    case readOnly = "read_only"
    case readWrite = "read_write"
}

public enum SnippetColor: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case amber
    case blue
    case green
    case purple
    case rose

    public var tag: String {
        "color/\(rawValue)"
    }

    public static let allTags: [String] = allCases.map(\.tag)

    public init?(tag: String) {
        var cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        let lowered = cleaned.lowercased()
        guard lowered.hasPrefix("color/") else {
            return nil
        }
        self.init(rawValue: String(lowered.dropFirst("color/".count)))
    }

    public static func isColorNamespaceTag(_ raw: String) -> Bool {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        let lowered = cleaned.lowercased()
        return lowered == "color" || lowered.hasPrefix("color/")
    }

    public static func first(inTags tags: [String]) -> SnippetColor? {
        for tag in tags {
            if let color = SnippetColor(tag: tag) {
                return color
            }
        }
        return nil
    }

    public static func replacementTags(setting color: SnippetColor?) -> (addTags: [String], removeTags: [String]) {
        guard let color else {
            return (addTags: [], removeTags: allTags)
        }
        return (
            addTags: [color.tag],
            removeTags: allCases.filter { $0 != color }.map(\.tag)
        )
    }
}

public struct SnippetNote: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let author: String
    public let content: String
    public let createdAt: Date

    public init(id: String, author: String, content: String, createdAt: Date) {
        self.id = id
        self.author = author
        self.content = content
        self.createdAt = createdAt
    }

    /// Later entries replace earlier ones with the same ID, including their original text.
    static func merged(_ notes: [SnippetNote]) -> [SnippetNote] {
        var byID: [String: SnippetNote] = [:]
        for note in notes {
            byID[note.id] = note
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }
}

public enum RewindError: Error, LocalizedError, Equatable, Sendable {
    case emptySelection
    case invalidOriginal
    case originalBusy
    case accessibilityPermissionDenied
    case noFrontmostApplication
    case invalidClipID(String)
    case snippetNotFound(String)
    case invalidMemosURL(String)
    case missingCredentials
    case aiWriteDisabled
    case invalidMetadataUpdate(String)
    case httpError(statusCode: Int, body: String)
    case invalidServerResponse
    case networkFailure(String)
    case ioError(String)
    case keychainError(OSStatus)

    public func localizedDescription(in language: AppLanguage) -> String {
        L10n.rewindError(self, in: language)
    }

    public var errorDescription: String? {
        localizedDescription(in: .zhHans)
    }
}

public struct ConversationTurn: Codable, Equatable, Hashable, Sendable {
    public let role: String
    public let text: String

    public init(role: String, text: String) {
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = text.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum CaptureContextLead: Equatable, Hashable, Sendable {
    case sessionOpening(String)
    case pageLead(String)
}

public enum MessageRole: String, Codable, Equatable, Hashable, Sendable {
    case user
    case assistant
}

public struct MessageAnchor: Codable, Equatable, Hashable, Sendable {
    public let stepIndex: Int?
    public let turnIndex: Int?
    public let role: MessageRole?

    private enum CodingKeys: String, CodingKey {
        case stepIndex
        case turnIndex
        case role
    }

    public init(
        stepIndex: Int? = nil,
        turnIndex: Int? = nil,
        role: MessageRole? = nil
    ) {
        self.stepIndex = stepIndex.flatMap { $0 >= 0 ? $0 : nil }
        self.turnIndex = turnIndex.flatMap { $0 >= 0 ? $0 : nil }
        self.role = role
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stepIndex = try container.decodeIfPresent(Int.self, forKey: .stepIndex)
        let turnIndex = try container.decodeIfPresent(Int.self, forKey: .turnIndex)
        let role = try container.decodeIfPresent(MessageRole.self, forKey: .role)
        self.init(stepIndex: stepIndex, turnIndex: turnIndex, role: role)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(stepIndex, forKey: .stepIndex)
        try container.encodeIfPresent(turnIndex, forKey: .turnIndex)
        try container.encodeIfPresent(role, forKey: .role)
    }

    public var isEmpty: Bool {
        stepIndex == nil && turnIndex == nil && role == nil
    }
}

public struct CaptureContext: Codable, Equatable, Hashable, Sendable {
    public let sessionTitle: String
    public let sessionID: String?
    public let lead: CaptureContextLead?
    public let prompt: String
    public let recentTurns: [ConversationTurn]
    public let messageAnchor: MessageAnchor?

    private enum CodingKeys: String, CodingKey {
        case sessionTitle
        case sessionID
        case sessionOpening
        case pageLead
        case prompt
        case recentTurns
        case messageAnchor
    }

    public init(
        sessionTitle: String,
        sessionID: String? = nil,
        lead: CaptureContextLead? = nil,
        prompt: String,
        recentTurns: [ConversationTurn] = [],
        messageAnchor: MessageAnchor? = nil
    ) {
        self.sessionTitle = Self.normalizeText(sessionTitle)
        let cleanedSessionID = sessionID.map(Self.normalizeText) ?? ""
        self.sessionID = cleanedSessionID.isEmpty ? nil : cleanedSessionID
        switch lead {
        case .sessionOpening(let raw):
            let cleaned = Self.normalizeText(raw)
            self.lead = cleaned.isEmpty ? nil : .sessionOpening(cleaned)
        case .pageLead(let raw):
            let cleaned = Self.normalizeText(raw)
            self.lead = cleaned.isEmpty ? nil : .pageLead(cleaned)
        case nil:
            self.lead = nil
        }
        self.prompt = Self.normalizeText(prompt)
        self.recentTurns = recentTurns.filter { !$0.text.isEmpty }
        self.messageAnchor = messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sessionTitle = try container.decodeIfPresent(String.self, forKey: .sessionTitle) ?? ""
        let sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        let rawOpening = try container.decodeIfPresent(String.self, forKey: .sessionOpening)
        let rawPageLead = try container.decodeIfPresent(String.self, forKey: .pageLead)
        let prompt = try container.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        let recentTurns = try container.decodeIfPresent([ConversationTurn].self, forKey: .recentTurns) ?? []
        let messageAnchor = try container.decodeIfPresent(MessageAnchor.self, forKey: .messageAnchor)

        let decodedLead: CaptureContextLead?
        if let rawOpening, !Self.normalizeText(rawOpening).isEmpty {
            decodedLead = .sessionOpening(rawOpening)
        } else if let rawPageLead, !Self.normalizeText(rawPageLead).isEmpty {
            decodedLead = .pageLead(rawPageLead)
        } else {
            decodedLead = nil
        }

        self.init(
            sessionTitle: sessionTitle,
            sessionID: sessionID,
            lead: decodedLead,
            prompt: prompt,
            recentTurns: recentTurns,
            messageAnchor: messageAnchor
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionTitle, forKey: .sessionTitle)
        try container.encodeIfPresent(sessionID, forKey: .sessionID)
        try container.encodeIfPresent(sessionOpening, forKey: .sessionOpening)
        try container.encodeIfPresent(pageLead, forKey: .pageLead)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(recentTurns, forKey: .recentTurns)
        try container.encodeIfPresent(messageAnchor, forKey: .messageAnchor)
    }

    public var sessionOpening: String? {
        if case .sessionOpening(let text) = lead {
            return text
        }
        return nil
    }

    public var pageLead: String? {
        if case .pageLead(let text) = lead {
            return text
        }
        return nil
    }

    public var isEmpty: Bool {
        sessionTitle.isEmpty && sessionID == nil && lead == nil && prompt.isEmpty && recentTurns.isEmpty && messageAnchor == nil
    }

    public func formattedCommentMarkdown() -> String {
        MemosWireFormat.formatContextComment(self)
    }

    private static func normalizeText(_ value: String) -> String {
        value.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum SourceLocator: Equatable, Hashable, Sendable {
    case web(url: URL, sessionID: String?)
    case antigravitySession(sessionID: String)
    case dshSession(sessionID: String)

    public var sessionID: String? {
        switch self {
        case .web(_, let sessionID):
            return sessionID
        case .antigravitySession(let sessionID), .dshSession(let sessionID):
            return sessionID
        }
    }

    public static func parse(sourceURL: String?) -> SourceLocator? {
        guard let raw = sourceURL?.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "conversation":
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let combined = ((components?.host ?? url.host ?? "") + (components?.path ?? url.path))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else { return nil }
            return .antigravitySession(sessionID: combined)
        case "dsh-session":
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let combined = ((components?.host ?? url.host ?? "") + (components?.path ?? url.path))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else { return nil }
            return .dshSession(sessionID: combined)
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return nil }
            return .web(url: url, sessionID: extractChatSessionID(from: url))
        default:
            return nil
        }
    }

    public static func extractChatSessionID(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let segments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        switch rawHost {
        case "chatgpt.com", "www.chatgpt.com", "chat.openai.com":
            if segments.count >= 2 && segments[0] == "c" {
                return segments[1]
            }
            if segments.count >= 4 && segments[0] == "g" && segments[2] == "c" {
                return segments[3]
            }
            return nil
        case "claude.ai", "www.claude.ai":
            if segments.count >= 2 && segments[0] == "chat" {
                return segments[1]
            }
            if segments.count >= 4 && segments[0] == "project" && segments[2] == "chat" {
                return segments[3]
            }
            return nil
        case "gemini.google.com":
            if segments.count >= 2 && segments[0] == "app" {
                return segments[1]
            }
            if segments.count >= 4 && segments[0] == "u" && segments[1].allSatisfy(\.isNumber) && segments[2] == "app" {
                return segments[3]
            }
            return nil
        default:
            return nil
        }
    }
}

public struct CapturedSelection: Equatable, Sendable {
    public static let antigravityBundleIdentifier = "com.google.antigravity"
    public static let dshBundleIdentifier = "com.deepseek.dsh"

    public let text: String
    public let bundleIdentifier: String
    public let appName: String
    public let windowTitle: String?
    public let documentURL: String?
    public let antigravityConversationID: AntigravityConversationID?
    public let nativeChat: NativeChatCapture?
    public let capturedAt: Date

    public init(
        text: String,
        bundleIdentifier: String,
        appName: String,
        windowTitle: String? = nil,
        documentURL: String? = nil,
        antigravityConversationID: AntigravityConversationID? = nil,
        nativeChat: NativeChatCapture? = nil,
        capturedAt: Date = Date()
    ) {
        self.text = text
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.windowTitle = windowTitle
        self.documentURL = documentURL
        self.antigravityConversationID = antigravityConversationID
        self.nativeChat = nativeChat
        self.capturedAt = capturedAt
    }
}

public enum CardStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case ready

    public func badgeText(in language: AppLanguage) -> String {
        L10n.cardStatusBadge(self, in: language)
    }

    public var badgeText: String {
        badgeText(in: .zhHans)
    }
}

public struct RewindCard: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let hotWindowSeconds: TimeInterval = 72 * 3600

    public let id: String
    public let rawContent: String
    public let status: CardStatus
    public let sourcePlatform: String
    public let title: String?
    public let sessionTopic: String?
    public let contextSummary: String?
    public let keywords: [String]
    public let places: [PlaceRef]
    public let customTags: [String]
    public let color: SnippetColor?
    public let role: SnippetRole?
    public let links: [SnippetLink]
    public let hasOriginal: Bool
    public let sourceTitle: String
    public let sourceURL: String?
    public let verbatimText: String
    public let createdAt: Date
    public var isOfflinePending: Bool
    public let messageAnchor: MessageAnchor?

    enum CodingKeys: String, CodingKey {
        case id, rawContent, status, sourcePlatform, title, sessionTopic, contextSummary, keywords
        case places, customTags, color, role, links, hasOriginal
        case sourceTitle, sourceURL, verbatimText, createdAt, isOfflinePending, messageAnchor
    }

    public init(
        id: String,
        rawContent: String,
        status: CardStatus,
        sourcePlatform: String,
        title: String? = nil,
        sessionTopic: String? = nil,
        contextSummary: String? = nil,
        keywords: [String] = [],
        places: [PlaceRef]? = nil,
        customTags: [String]? = nil,
        color: SnippetColor? = nil,
        role: SnippetRole? = nil,
        links: [SnippetLink]? = nil,
        hasOriginal: Bool? = nil,
        sourceTitle: String,
        sourceURL: String? = nil,
        verbatimText: String,
        createdAt: Date,
        isOfflinePending: Bool = false,
        messageAnchor: MessageAnchor? = nil
    ) {
        let hasExplicitMetadata = places != nil && customTags != nil && links != nil && hasOriginal != nil
        let parsed = (!hasExplicitMetadata && !rawContent.isEmpty)
            ? MemosWireFormat.parseCardMetadata(from: rawContent)
            : nil
        self.id = id
        self.rawContent = rawContent
        self.status = status
        self.sourcePlatform = sourcePlatform
        self.title = title
        self.sessionTopic = sessionTopic
        self.contextSummary = contextSummary
        self.keywords = keywords
        self.places = places ?? parsed?.places ?? []
        self.customTags = customTags ?? parsed?.customTags ?? []
        self.color = color ?? parsed?.color
        self.role = role ?? parsed?.role
        self.links = links ?? parsed?.links ?? []
        self.hasOriginal = hasOriginal ?? parsed?.hasOriginal ?? false
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.verbatimText = verbatimText
        self.createdAt = createdAt
        self.isOfflinePending = isOfflinePending
        self.messageAnchor = messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
    }

    init(
        from record: SnippetRecord,
        rawContent: String,
        status: CardStatus,
        isOfflinePending: Bool,
        messageAnchor: MessageAnchor? = nil
    ) {
        self.init(
            id: record.id,
            rawContent: rawContent,
            status: status,
            sourcePlatform: record.sourcePlatform,
            title: record.title,
            sessionTopic: record.sessionTopic,
            contextSummary: record.contextSummary,
            keywords: record.keywords,
            places: record.places,
            customTags: MemosWireFormat.extractUserCustomTags(fromTags: record.tags),
            color: record.color,
            role: record.role,
            links: record.links,
            hasOriginal: record.hasOriginal,
            sourceTitle: record.sourceTitle,
            sourceURL: record.sourceURL,
            verbatimText: record.verbatimText,
            createdAt: record.createdAt,
            isOfflinePending: isOfflinePending,
            messageAnchor: messageAnchor ?? record.messageAnchor
        )
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            rawContent: try c.decode(String.self, forKey: .rawContent),
            status: try c.decode(CardStatus.self, forKey: .status),
            sourcePlatform: try c.decode(String.self, forKey: .sourcePlatform),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            sessionTopic: try c.decodeIfPresent(String.self, forKey: .sessionTopic),
            contextSummary: try c.decodeIfPresent(String.self, forKey: .contextSummary),
            keywords: try c.decodeIfPresent([String].self, forKey: .keywords) ?? [],
            places: try c.decodeIfPresent([PlaceRef].self, forKey: .places),
            customTags: try c.decodeIfPresent([String].self, forKey: .customTags),
            color: try c.decodeIfPresent(SnippetColor.self, forKey: .color),
            role: try c.decodeIfPresent(SnippetRole.self, forKey: .role),
            links: try c.decodeIfPresent([SnippetLink].self, forKey: .links),
            hasOriginal: try c.decodeIfPresent(Bool.self, forKey: .hasOriginal),
            sourceTitle: try c.decode(String.self, forKey: .sourceTitle),
            sourceURL: try c.decodeIfPresent(String.self, forKey: .sourceURL),
            verbatimText: try c.decode(String.self, forKey: .verbatimText),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            isOfflinePending: try c.decodeIfPresent(Bool.self, forKey: .isOfflinePending) ?? false,
            messageAnchor: try c.decodeIfPresent(MessageAnchor.self, forKey: .messageAnchor)
        )
    }

    public var sourceLocator: SourceLocator? {
        SourceLocator.parse(sourceURL: sourceURL)
    }

    public func effectiveSessionID(context: CaptureContext? = nil) -> String? {
        sourceLocator?.sessionID ?? context?.sessionID
    }
}
