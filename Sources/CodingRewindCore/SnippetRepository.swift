// SPDX-License-Identifier: MIT

import Foundation
import os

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

public enum SnippetResultLimit: Equatable, Hashable, Sendable {
    case bounded(Int)
    case unbounded

    public static func clamped(_ raw: Int) -> SnippetResultLimit {
        .bounded(min(max(raw, 1), 500))
    }
}

public struct SnippetQuery: Equatable, Sendable {
    public var windowHours: Double?
    public var status: SnippetStatusFilter
    public var sourcePlatform: String?
    public var searchText: String?
    public var place: PlaceRef?
    public var unplaced: Bool
    public var color: SnippetColor?
    public var role: SnippetRole?
    public var hasLinks: Bool?
    public let conversationID: String?
    public var interval: SnippetInterval?
    public var resultLimit: SnippetResultLimit
    public var fresh: Bool

    public init(
        windowHours: Double? = 72,
        status: SnippetStatusFilter = .active,
        sourcePlatform: String? = nil,
        searchText: String? = nil,
        place: PlaceRef? = nil,
        unplaced: Bool = false,
        color: SnippetColor? = nil,
        role: SnippetRole? = nil,
        hasLinks: Bool? = nil,
        conversationID: String? = nil,
        resultLimit: SnippetResultLimit = .clamped(50),
        fresh: Bool = false
    ) {
        self.windowHours = windowHours
        self.status = status
        self.sourcePlatform = sourcePlatform
        self.searchText = searchText
        self.place = place
        self.unplaced = unplaced
        self.color = color
        self.role = role
        self.hasLinks = hasLinks
        self.conversationID = conversationID
        switch resultLimit {
        case .bounded(let count):
            self.resultLimit = .clamped(count)
        case .unbounded:
            self.resultLimit = .unbounded
        }
        self.fresh = fresh
    }

    public init(
        windowHours: Double? = 72,
        status: SnippetStatusFilter = .active,
        sourcePlatform: String? = nil,
        searchText: String? = nil,
        place: PlaceRef? = nil,
        unplaced: Bool = false,
        color: SnippetColor? = nil,
        role: SnippetRole? = nil,
        hasLinks: Bool? = nil,
        conversationID: String? = nil,
        limit: Int,
        fresh: Bool = false
    ) {
        self.init(
            windowHours: windowHours,
            status: status,
            sourcePlatform: sourcePlatform,
            searchText: searchText,
            place: place,
            unplaced: unplaced,
            color: color,
            role: role,
            hasLinks: hasLinks,
            conversationID: conversationID,
            resultLimit: .clamped(limit),
            fresh: fresh
        )
    }
}

public struct LibrarySnapshot: Equatable, Sendable {
    public let snippets: [SnippetRecord]
    public let places: [PlaceRecord]
    public let hotCards: [RewindCard]
    public let resolution: SnippetResolutionMode
    public let pendingOutboxCount: Int
}

package typealias LibrarySnapshotCache = OSAllocatedUnfairLock<(snapshot: LibrarySnapshot, expires: ContinuousClock.Instant)?>

public struct SnippetQueryResult: Codable, Equatable, Sendable {
    public internal(set) var sourceInstance: String?
    public internal(set) var hasMore: Bool?
    public internal(set) var nextCursor: String?
    public internal(set) var coverage: String?
    public let snippets: [SnippetRecord]
    public let resolution: SnippetResolutionMode
    public let pendingOutboxCount: Int

    public init(snippets: [SnippetRecord], resolution: SnippetResolutionMode, pendingOutboxCount: Int) {
        self.snippets = snippets
        self.resolution = resolution
        self.pendingOutboxCount = pendingOutboxCount
    }
}

public enum SnippetDeletionDisposition: String, Codable, Equatable, Sendable {
    case remoteAndLocal
    case localPendingOnly
    case alreadyAbsent
}

public struct SnippetDeletionResult: Codable, Equatable, Sendable {
    public let id: String
    public let deleted: Bool
    public let disposition: SnippetDeletionDisposition

    public init(id: String, deleted: Bool, disposition: SnippetDeletionDisposition) {
        self.id = id
        self.deleted = deleted
        self.disposition = disposition
    }
}

public protocol SnippetQuerying: Sendable {
    func listSnippets(_ query: SnippetQuery, now: Date) async throws -> SnippetQueryResult
    func getSnippet(id: String, includeContext: Bool, now: Date) async throws -> SnippetRecord
    func createSnippet(_ input: SnippetCreateInput, now: Date) async throws -> SnippetRecord
    func updateSnippetMetadata(id: String, patch: SnippetMetadataPatch, now: Date) async throws -> SnippetRecord
    func appendSnippetNote(id: String, input: SnippetNoteInput, now: Date) async throws -> SnippetRecord
    func archiveSnippet(id: String) async throws -> SnippetRecord
    func deleteSnippet(id: String) async throws -> SnippetDeletionResult
    func listPlaces(includeArchived: Bool) async throws -> PlaceListResult
    func listPlaces(includeArchived: Bool, fresh: Bool) async throws -> PlaceListResult
    func upsertPlace(_ place: PlaceRecord) async throws -> PlaceRecord
    func applyKnowledgeGraph(_ input: KnowledgeGraphApplyInput, now: Date) async throws -> KnowledgeGraphApplyResult
    func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        now: Date
    ) async throws -> KnowledgeTensionsResult
    func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        fresh: Bool,
        now: Date
    ) async throws -> KnowledgeTensionsResult
    func triageDuplicates(_ config: MemorySleepConfig, now: Date) async throws -> MemorySleepReport
    func applyDuplicateTriage(_ config: MemorySleepConfig, now: Date) async throws -> MemorySleepApplyResult
    func undoDuplicateTriage(batchID: String, now: Date) async throws -> MemorySleepUndoResult
    func listSleepBatches(now: Date) throws -> [MemorySleepBatchRecord]
}

public extension SnippetQuerying {
    func listPlaces(includeArchived: Bool, fresh: Bool) async throws -> PlaceListResult {
        _ = fresh
        return try await listPlaces(includeArchived: includeArchived)
    }

    func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        fresh: Bool,
        now: Date
    ) async throws -> KnowledgeTensionsResult {
        _ = fresh
        return try await listKnowledgeTensions(place: place, windowHours: windowHours, kinds: kinds, now: now)
    }

    func triageDuplicates(
        _ config: MemorySleepConfig = MemorySleepConfig(),
        now: Date = Date()
    ) async throws -> MemorySleepReport {
        _ = config
        _ = now
        throw RewindError.invalidMetadataUpdate("Sleep triage is not supported by this backend.")
    }

    func applyDuplicateTriage(
        _ config: MemorySleepConfig = MemorySleepConfig(),
        now: Date = Date()
    ) async throws -> MemorySleepApplyResult {
        _ = config
        _ = now
        throw RewindError.invalidMetadataUpdate("Sleep triage is not supported by this backend.")
    }

    func undoDuplicateTriage(
        batchID: String,
        now: Date = Date()
    ) async throws -> MemorySleepUndoResult {
        _ = batchID
        _ = now
        throw RewindError.invalidMetadataUpdate("Sleep triage is not supported by this backend.")
    }

    func listSleepBatches(now: Date = Date()) throws -> [MemorySleepBatchRecord] {
        _ = now
        return []
    }
}

// Hold a slot across suspension, including the GET preceding a PATCH. Only
// live queues retain aliases, so unrelated stores and snippets stay independent.
private actor SnippetMutationQueue {
    static let shared = SnippetMutationQueue()

    private struct Key: Hashable {
        let directory: String
        let id: String
    }

    private final class Queue {
        var target: Key
        var keys: Set<Key>
        var waiters: ArraySlice<CheckedContinuation<Void, Never>> = []

        init(_ key: Key) {
            target = key
            keys = [key]
        }
    }

    private var queues: [Key: Queue] = [:]

    func run<T: Sendable>(
        directory: String, id: String, operation: @Sendable (String) async throws -> T
    ) async throws -> T {
        let key = Key(directory: directory, id: id)
        if let queue = queues[key] {
            await withCheckedContinuation { queue.waiters.append($0) }
        } else {
            queues[key] = Queue(key)
        }
        // Delivery can replace the queue while this caller is waiting.
        defer { release(key) }
        try Task.checkCancellation()
        return try await operation(queues[key]!.target.id)
    }

    private func release(_ key: Key) {
        guard let queue = queues[key] else { return }
        if let next = queue.waiters.popFirst() {
            next.resume()
        } else {
            for alias in queue.keys { queues.removeValue(forKey: alias) }
        }
    }

    // Move the current writer and its followers together before reading the
    // delivered memo. If the server ID is busy, join it without holding a second slot.
    func redirect(directory: String, from id: String, to targetID: String) async {
        let key = Key(directory: directory, id: id)
        let target = Key(directory: directory, id: targetID)
        guard let source = queues[key], !source.keys.contains(target) else { return }
        if let destination = queues[target] {
            destination.keys.formUnion(source.keys)
            for alias in source.keys { queues[alias] = destination }
            await withCheckedContinuation {
                destination.waiters.append($0)
                destination.waiters.append(contentsOf: source.waiters)
            }
        } else {
            source.target = target
            source.keys.insert(target)
            queues[target] = source
        }
    }
}

public struct SnippetRepository: SnippetQuerying, Sendable {
    private let provider: MemosCredentialProvider
    private let snapshotCache: LibrarySnapshotCache?
    public var paths: StoragePaths { provider.paths }
    public var environment: [String: String] { provider.environment }
    public var bundledDeveloperCredentialsURL: URL? { provider.bundledURL }
    public var credentialTimeoutSeconds: TimeInterval { provider.timeoutSeconds }
    public let client: MemosClient

    private var pendingRemoteDeletes: PendingRemoteDeleteStore {
        PendingRemoteDeleteStore(paths: paths)
    }

    private var outbox: OfflineOutbox {
        OfflineOutbox(fileURL: paths.outboxFileURL)
    }

    private var hotCache: HotCache {
        HotCache(fileURL: paths.hotCacheFileURL)
    }

    private var localNotesStore: LocalNotesStore {
        LocalNotesStore(fileURL: paths.localNotesFileURL)
    }

    private var placesCache: PlacesCache {
        PlacesCache(fileURL: paths.placesCacheFileURL)
    }

    private var libraryCache: LibraryCache {
        LibraryCache(fileURL: paths.libraryCacheFileURL)
    }

    private var sleepLedger: MemorySleepLedger {
        MemorySleepLedger(fileURL: paths.sleepBatchesFileURL)
    }

    private var isQAMode: Bool {
        environment[StoragePaths.qaEnvironmentKey] == "1"
    }

    public init(
        paths: StoragePaths,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundledDeveloperCredentialsURL: URL? = nil,
        client: MemosClient = MemosClient()
    ) {
        self.init(
            provider: MemosCredentialProvider(
                paths: paths, environment: environment, bundledURL: bundledDeveloperCredentialsURL
            ),
            client: client
        )
    }

    init(
        paths: StoragePaths,
        environment: [String: String],
        bundledDeveloperCredentialsURL: URL? = nil,
        client: MemosClient,
        credentialTimeoutSeconds: TimeInterval = 10,
        executableValidator: @escaping DeveloperCredentialsResolver.ExecutableValidator
    ) {
        self.init(
            provider: MemosCredentialProvider(
                paths: paths, environment: environment, bundledURL: bundledDeveloperCredentialsURL,
                timeoutSeconds: credentialTimeoutSeconds, executableValidator: executableValidator
            ),
            client: client
        )
    }

    package init(
        provider: MemosCredentialProvider,
        client: MemosClient = MemosClient(),
        snapshotCache: LibrarySnapshotCache? = nil
    ) {
        self.provider = provider
        self.client = client
        self.snapshotCache = snapshotCache
    }

    var hasRemoteCredentials: Bool {
        guard case .resolved = provider.request()?.resolution else { return false }
        return true
    }

    public func listSnippets(_ query: SnippetQuery = SnippetQuery(), now: Date = Date()) async throws -> SnippetQueryResult {
        if let interval = query.interval {
            // Pin the endpoint across suspension. A later configuration change must
            // never relabel this response or invalidate another endpoint's gap.
            let request = provider.request()
            let reader = SnippetRepository(provider: provider.fixed(request), client: client)
            let snapshot = try await reader.loadLibrarySnapshot(now: now, allowCachedSnapshot: false)
            var selection = query
            selection.windowHours = nil
            selection.resultLimit = .unbounded
            let limit: Int
            if case let .bounded(count) = query.resultLimit { limit = count } else { limit = 500 }
            return try interval.page(Self.applyQuery(selection, to: snapshot.snippets, places: snapshot.places, now: now),
                                     limit: limit, status: query.status, resolution: snapshot.resolution,
                                     pending: snapshot.pendingOutboxCount, baseURL: request?.baseURL)
        }
        let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: !query.fresh)
        return SnippetQueryResult(
            snippets: Self.applyQuery(query, to: snapshot.snippets, places: snapshot.places, now: now),
            resolution: snapshot.resolution,
            pendingOutboxCount: snapshot.pendingOutboxCount
        )
    }

    public func fetchLibrarySnapshot(includeArchivedPlaces: Bool = true, now: Date = Date()) async throws -> LibrarySnapshot {
        let snapshot = try await loadLibrarySnapshot(now: now, updateHotCache: true, allowCachedSnapshot: false)
        guard !includeArchivedPlaces else { return snapshot }
        return LibrarySnapshot(
            snippets: snapshot.snippets, places: snapshot.places.filter { !$0.archived },
            hotCards: snapshot.hotCards, resolution: snapshot.resolution, pendingOutboxCount: snapshot.pendingOutboxCount
        )
    }

    func loadLibrarySnapshot(
        now: Date = Date(),
        updateHotCache: Bool = false,
        allowCachedSnapshot: Bool = true
    ) async throws -> LibrarySnapshot {
        guard let request = provider.request() else {
            return try buildLibrarySnapshot(now: now, resolution: .localOnly)
        }
        let baseURL = request.baseURL
        let token: String
        switch request.resolution {
        case .resolved(let resolvedToken):
            token = resolvedToken
        case .developerCredentialsFailed(let failure):
            return try buildLibrarySnapshot(now: now, resolution: .offlineFallback(reason: failure.localizedDescription(in: .en)))
        case .missing:
            if isQAMode { throw RewindError.missingCredentials }
            let resolution: SnippetResolutionMode = environment[KeychainTokenStore.disableKeychainFallbackEnvironmentKey] == "1"
                ? .offlineFallback(reason: "Developer credentials unavailable; Keychain fallback disabled.") : .localOnly
            return try buildLibrarySnapshot(now: now, resolution: resolution)
        }

        if allowCachedSnapshot {
            let pending = try pendingRemoteDeletes.load()
            if pending.isEmpty {
                if let cached = snapshotCache?.withLock({ $0 }), ContinuousClock.now < cached.expires {
                    return cached.snapshot
                }
                if let diskCached = libraryCache.loadFresh(baseURL: baseURL, token: token) {
                    let snapshot = try buildLibrarySnapshot(
                        now: now,
                        resolution: .online,
                        cachedEntry: diskCached
                    )
                    snapshotCache?.withLock { $0 = (snapshot, ContinuousClock.now + .seconds(5)) }
                    return snapshot
                }
            } else {
                invalidateSnapshotCache()
            }
        }
        let previousPlaces = try? SidecarFile.read(at: paths.placesCacheFileURL)
        let previousLibraryCache = try? SidecarFile.read(at: paths.libraryCacheFileURL)
        let hotCacheBaseline = updateHotCache ? hotCache.loadSnapshot(now: now) : nil
        do {
            let memos = try await client.listAllMemos(baseURL: baseURL, token: token)
            let snapshot = try buildLibrarySnapshot(now: now, resolution: .online, memos: memos)
            try? placesCache.saveSnapshot(snapshot.places, replacing: previousPlaces)
            let syncedSnippets = snapshot.snippets.filter { $0.dataOrigin == .remote }
            try? libraryCache.saveSnapshot(
                snippets: syncedSnippets,
                places: snapshot.places,
                baseURL: baseURL,
                token: token,
                replacing: previousLibraryCache
            )
            if let hotCacheBaseline {
                let removedIDs = (try? pendingRemoteDeletes.load()) ?? []
                _ = try? hotCache.mergeSnapshot(
                    snapshot.hotCards,
                    replacing: hotCacheBaseline,
                    removing: removedIDs,
                    preferIncomingOnConflict: false,
                    now: now
                )
            }
            snapshotCache?.withLock { $0 = (snapshot, ContinuousClock.now + .seconds(5)) }
            return snapshot
        } catch {
            if case RewindError.httpError(statusCode: 401, _) = error {
                invalidateSnapshotCache()
                try? libraryCache.clear()
                return try buildLibrarySnapshot(
                    now: now,
                    resolution: .offlineFallback(reason: Self.describeFallbackReason(error))
                )
            }
            let fallbackEntry = libraryCache.loadOfflineFallback(baseURL: baseURL, token: token)
            return try buildLibrarySnapshot(
                now: now,
                resolution: .offlineFallback(reason: Self.describeFallbackReason(error)),
                cachedEntry: fallbackEntry,
                markCachedAsLocalCache: true
            )
        }
    }

    public func getSnippet(id: String, includeContext: Bool = true, now: Date = Date()) async throws -> SnippetRecord {
        let normalizedID = try MemosWireFormat.normalizeSnippetID(id)

        guard try !pendingRemoteDeletes.load().contains(normalizedID) else {
            throw RewindError.snippetNotFound(normalizedID)
        }
        guard let request = provider.request() else {
            return try loadLocalSnippet(id: normalizedID, includeContext: includeContext, now: now)
        }

        let baseURL = request.baseURL
        let token: String
        switch request.resolution {
        case .resolved(let resolvedToken):
            token = resolvedToken
        case .developerCredentialsFailed(let failure):
            if let local = try? loadLocalSnippet(id: normalizedID, includeContext: includeContext, now: now) {
                return local
            }
            throw failure
        case .missing:
            if isQAMode {
                throw RewindError.missingCredentials
            }
            return try loadLocalSnippet(id: normalizedID, includeContext: includeContext, now: now)
        }

        let dto: MemoWireDTO
        do {
            dto = try await client.getMemo(id: normalizedID, baseURL: baseURL, token: token)
        } catch let error as RewindError {
            if case .httpError(let statusCode, _) = error, statusCode == 401 {
                invalidateSnapshotCache()
                try? libraryCache.clear()
                throw error
            }
            if case .httpError(let statusCode, _) = error, statusCode == 404 {
                if let outboxRecord = loadOutboxSnippet(id: normalizedID, includeContext: includeContext) {
                    return outboxRecord
                }
                throw error
            }
            if let local = try? loadLocalSnippet(id: normalizedID, includeContext: includeContext, now: now) {
                return local
            }
            throw error
        } catch {
            if let local = try? loadLocalSnippet(id: normalizedID, includeContext: includeContext, now: now) {
                return local
            }
            throw RewindError.networkFailure(error.localizedDescription)
        }

        let createdAt = dto.createTime.flatMap(MemosWireFormat.parseISO8601)
            ?? dto.updateTime.flatMap(MemosWireFormat.parseISO8601)
            ?? now
        let resolvedName = dto.name.isEmpty ? normalizedID : dto.name

        guard let baseRecord = MemosWireFormat.parseSnippetRecord(
            id: resolvedName,
            rawContent: dto.content,
            createdAt: createdAt,
            dataOrigin: .remote
        ) else {
            throw RewindError.snippetNotFound(normalizedID)
        }

        let parsedComments = try await loadSnippetComments(
            id: normalizedID, baseURL: baseURL, token: token, includeContext: includeContext, now: now
        )
        return baseRecord.withAttachments(
            conversationContext: parsedComments.context,
            notes: parsedComments.notes
        )
    }

    struct CardDetailPlan: Sendable {
        let localDetail: CardDetail
        let partial: CardDetail?
        let localContext: CaptureContext?
        let recordNotes: [SnippetNote]
        let remoteCredentials: (baseURL: URL, token: String)?

        var needsRemoteFetch: Bool { remoteCredentials != nil }
    }

    func prepareCardDetail(
        id: String, isOfflinePending: Bool, inFlightEntry: OutboxEntry? = nil,
        recordContext: CaptureContext? = nil, recordNotes: [SnippetNote] = [],
        existingCached: CardDetail? = nil
    ) -> CardDetailPlan {
        let outboxEntry = inFlightEntry ?? outbox.loadEntries().first(where: { $0.clientClipId == id })
        let localContext = outboxEntry?.commentContent.flatMap(MemosWireFormat.parseContextComment) ?? recordContext
        let mergedContext = localContext ?? existingCached?.context
        let mergedNotes = LocalNotesStore.sortAndDeduplicate(
            (existingCached?.notes ?? []) + localNotesStore.loadNotes(for: id) + recordNotes
        )
        let localDetail = CardDetail(context: mergedContext, notes: mergedNotes, isCompleteFromServer: false)
        let remoteCredentials: (baseURL: URL, token: String)?
        if !isOfflinePending, outboxEntry == nil,
           let request = provider.request(), case .resolved(let token) = request.resolution {
            remoteCredentials = (request.baseURL, token)
        } else {
            remoteCredentials = nil
        }
        let partial = (existingCached != nil || mergedContext != nil || !mergedNotes.isEmpty) ? localDetail : nil
        return CardDetailPlan(
            localDetail: localDetail, partial: partial, localContext: localContext,
            recordNotes: recordNotes, remoteCredentials: remoteCredentials
        )
    }

    func loadCardDetail(id: String, plan: CardDetailPlan, now: Date = Date()) async throws -> CardDetail {
        guard let (baseURL, token) = plan.remoteCredentials else { return plan.localDetail }
        let parsed = try await loadSnippetComments(id: id, baseURL: baseURL, token: token, includeContext: true, now: now)
        return CardDetail(
            context: parsed.context ?? plan.localContext,
            notes: LocalNotesStore.sortAndDeduplicate(parsed.notes + plan.recordNotes),
            isCompleteFromServer: true
        )
    }

    private func loadSnippetComments(
        id: String, baseURL: URL, token: String, includeContext: Bool = true, now: Date
    ) async throws -> (context: CaptureContext?, notes: [SnippetNote]) {
        let comments = try await client.listMemoComments(id: id, baseURL: baseURL, token: token)
        return MemosWireFormat.parseMemoComments(
            comments, localNotes: localNotesStore.loadNotes(for: id), includeContext: includeContext, now: now
        )
    }

    public func createSnippet(_ input: SnippetCreateInput, now: Date = Date()) async throws -> SnippetRecord {
        let clientClipId = MemosWireFormat.makeClientClipID(now: now)
        var validatedLinks: [SnippetLink] = []
        if !input.links.isEmpty {
            let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: false)
            let knownIDs = Set(snapshot.snippets.map(\.id))
            for link in input.links {
                let targetID = try MemosWireFormat.normalizeSnippetID(link.targetID)
                guard MemosWireFormat.isValidMemoID(targetID) else {
                    throw RewindError.invalidClipID(link.targetID)
                }
                guard targetID != clientClipId else {
                    throw RewindError.invalidMetadataUpdate("Snippet cannot link to itself ('\(targetID)').")
                }
                guard knownIDs.contains(targetID) else {
                    throw RewindError.snippetNotFound(targetID)
                }
                validatedLinks.append(SnippetLink(kind: link.kind, targetID: targetID, rationale: link.rationale))
            }
        }
        let effectiveContext = input.conversationContext.flatMap { $0.isEmpty ? nil : $0 }
        let contextComment = effectiveContext?.formattedCommentMarkdown()
        let explicitAnchor = input.messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
        let effectiveAnchor = Self.mergeMessageAnchor(
            explicit: explicitAnchor,
            context: effectiveContext?.messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
        )
        let rawContent = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: input.text,
            sourcePlatform: input.sourcePlatform,
            sourceTitle: input.sourceTitle ?? "AI Synthesis",
            sourceURL: input.sourceURL,
            capturedAt: now,
            title: input.title,
            sessionTopic: input.sessionTopic,
            contextSummary: input.contextSummary,
            keywords: input.keywords,
            tags: input.tags,
            color: input.color,
            role: input.role,
            links: validatedLinks,
            messageAnchor: effectiveAnchor,
            hasContext: contextComment != nil
        )
        invalidateSnapshotCache()
        try? libraryCache.markStale()

        guard let request = provider.request() else {
            return try enqueueLocalCreatedClip(
                clientClipId: clientClipId,
                rawContent: rawContent,
                conversationContext: effectiveContext,
                contextComment: contextComment,
                now: now
            )
        }

        let baseURL = request.baseURL
        let token: String
        switch request.resolution {
        case .resolved(let resolvedToken):
            token = resolvedToken
        case .developerCredentialsFailed(let failure):
            throw failure
        case .missing:
            if isQAMode {
                throw RewindError.missingCredentials
            }
            return try enqueueLocalCreatedClip(
                clientClipId: clientClipId,
                rawContent: rawContent,
                conversationContext: effectiveContext,
                contextComment: contextComment,
                now: now
            )
        }

        let createdRemoteIDBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        do {
            let savedCard = try await client.createClip(
                clientClipId: clientClipId,
                content: rawContent,
                contextComment: contextComment,
                baseURL: baseURL,
                token: token,
                fallbackCreatedAt: now,
                onRemoteMemoCreated: { serverID in
                    createdRemoteIDBox.withLock { $0 = serverID }
                }
            )
            if let hotCard = MemosWireFormat.parseMemo(
                id: savedCard.id,
                rawContent: savedCard.rawContent,
                createdAt: savedCard.createdAt,
                now: now,
                isOfflinePending: false
            ) {
                try? hotCache.upsertCard(hotCard, now: now)
            }
            invalidateSnapshotCache()
            try? libraryCache.markStale()
            guard let record = MemosWireFormat.parseSnippetRecord(
                id: savedCard.id,
                rawContent: savedCard.rawContent,
                createdAt: savedCard.createdAt,
                dataOrigin: .remote,
                conversationContext: effectiveContext
            ) else {
                throw RewindError.invalidServerResponse
            }
            return record
        } catch is URLError {
            return try enqueueLocalCreatedClip(
                clientClipId: clientClipId,
                rawContent: rawContent,
                conversationContext: effectiveContext,
                contextComment: contextComment,
                remoteMemoID: createdRemoteIDBox.withLock { $0 },
                now: now
            )
        } catch RewindError.networkFailure {
            return try enqueueLocalCreatedClip(
                clientClipId: clientClipId,
                rawContent: rawContent,
                conversationContext: effectiveContext,
                contextComment: contextComment,
                remoteMemoID: createdRemoteIDBox.withLock { $0 },
                now: now
            )
        }
    }

    private var mutationDirectory: String {
        paths.dataDirectoryURL.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func mutate<T: Sendable>(
        id: String, operation: @Sendable (String) async throws -> T
    ) async throws -> T {
        try await SnippetMutationQueue.shared.run(
            directory: mutationDirectory, id: MemosWireFormat.normalizeSnippetID(id), operation: operation
        )
    }

    public func updateSnippetMetadata(
        id: String,
        patch: SnippetMetadataPatch,
        now: Date = Date()
    ) async throws -> SnippetRecord {
        try await mutate(id: id) { targetID in
            try await updateMetadataUnlocked(normalizedID: targetID, patch: patch, now: now)
        }
    }

    private func updateMetadataUnlocked(
        normalizedID: String, patch: SnippetMetadataPatch, now: Date
    ) async throws -> SnippetRecord {
        guard !patch.isEmpty else {
            throw RewindError.invalidMetadataUpdate("At least one metadata field or tag change is required.")
        }
        for rawTag in patch.addTags {
            guard let cleaned = MemosWireFormat.sanitizeCustomTag(rawTag) else {
                throw RewindError.invalidMetadataUpdate("Invalid custom tag '\(rawTag)'.")
            }
            if SnippetColor.isColorNamespaceTag(cleaned), SnippetColor(tag: cleaned) == nil {
                throw RewindError.invalidMetadataUpdate("Invalid color tag '\(rawTag)'.")
            }
            if SnippetRole.isRoleNamespaceTag(cleaned), SnippetRole(tag: cleaned) == nil {
                throw RewindError.invalidMetadataUpdate("Invalid role tag '\(rawTag)'.")
            }
        }
        for rawTag in patch.removeTags where MemosWireFormat.sanitizeCustomTag(rawTag) == nil {
            throw RewindError.invalidMetadataUpdate("Invalid custom tag '\(rawTag)'.")
        }
        var normalizedAddLinks: [SnippetLink] = []
        for link in patch.addLinks {
            let targetID = try MemosWireFormat.normalizeSnippetID(link.targetID)
            guard MemosWireFormat.isValidMemoID(targetID) else {
                throw RewindError.invalidClipID(link.targetID)
            }
            guard targetID != normalizedID else {
                throw RewindError.invalidMetadataUpdate("Snippet '\(normalizedID)' cannot link to itself.")
            }
            normalizedAddLinks.append(SnippetLink(kind: link.kind, targetID: targetID, rationale: link.rationale))
        }
        var normalizedRemoveLinks: [SnippetLinkRemoval] = []
        for removal in patch.removeLinks {
            let targetID = try MemosWireFormat.normalizeSnippetID(removal.targetID)
            normalizedRemoveLinks.append(SnippetLinkRemoval(kind: removal.kind, targetID: targetID))
        }
        var effectivePatch = patch
        effectivePatch.addLinks = normalizedAddLinks
        effectivePatch.removeLinks = normalizedRemoveLinks

        invalidateSnapshotCache()
        try? libraryCache.markStale()

        guard let request = provider.request() else {
            return try updateLocalSnippetMetadata(id: normalizedID, patch: effectivePatch, now: now)
        }

        let baseURL = request.baseURL
        let token = try request.requiredToken()

        let (targetID, content, record, _) = try await loadSnippetForMutation(
            id: normalizedID, baseURL: baseURL, token: token, now: now
        )
        if effectivePatch.addLinks.contains(where: { $0.targetID == targetID }) {
            throw RewindError.invalidMetadataUpdate("Snippet '\(targetID)' cannot link to itself.")
        }

        let updatedContent = MemosWireFormat.updatingSnippetMetadata(
            rawContent: content,
            title: effectivePatch.title,
            sessionTopic: effectivePatch.sessionTopic,
            contextSummary: effectivePatch.contextSummary,
            keywords: effectivePatch.keywords,
            addTags: effectivePatch.addTags,
            removeTags: effectivePatch.removeTags,
            addLinks: effectivePatch.addLinks,
            removeLinks: effectivePatch.removeLinks,
            selfID: targetID,
            archived: effectivePatch.archived
        )
        async let remoteComments = try? loadSnippetComments(
            id: targetID, baseURL: baseURL, token: token, includeContext: false, now: now
        )
        let patchedDTO = try await client.updateMemoContent(
            id: targetID,
            content: updatedContent,
            baseURL: baseURL,
            token: token
        )
        let notes = await remoteComments?.notes ?? localNotesStore.loadNotes(for: targetID)

        let finalContent = (patchedDTO?.content.isEmpty == false) ? patchedDTO!.content : updatedContent
        let finalCreatedAt = patchedDTO?.createTime.flatMap(MemosWireFormat.parseISO8601) ?? record.createdAt
        let finalName = (patchedDTO?.name.isEmpty == false) ? patchedDTO!.name : record.id

        if let activeCard = MemosWireFormat.parseMemo(
            id: targetID,
            rawContent: finalContent,
            createdAt: finalCreatedAt,
            now: now,
            isOfflinePending: false
        ) {
            try? hotCache.upsertCard(activeCard, now: now)
        } else {
            _ = try? hotCache.removeCard(id: targetID)
        }
        invalidateSnapshotCache()
        try? libraryCache.markStale()

        guard let updatedRecord = MemosWireFormat.parseSnippetRecord(
            id: finalName,
            rawContent: finalContent,
            createdAt: finalCreatedAt,
            dataOrigin: .remote,
            notes: notes
        ) else {
            throw RewindError.invalidServerResponse
        }
        return updatedRecord
    }

    public func appendSnippetNote(
        id: String,
        content: String,
        author: String? = nil,
        now: Date = Date()
    ) async throws -> SnippetRecord {
        try await appendSnippetNote(id: id, input: SnippetNoteInput(note: content, author: author), now: now)
    }

    public func appendSnippetNote(
        id: String,
        input: SnippetNoteInput,
        now: Date = Date()
    ) async throws -> SnippetRecord {
        try await mutate(id: id) { targetID in
            try await appendNoteUnlocked(normalizedID: targetID, input: input, now: now)
        }
    }

    private func appendNoteUnlocked(
        normalizedID: String, input: SnippetNoteInput, now: Date
    ) async throws -> SnippetRecord {
        let commentMarkdown = try MemosWireFormat.formatNoteComment(
            note: input.note,
            author: input.author,
            createdAt: now
        )
        let commentID = MemosWireFormat.makeNoteCommentID(snippetID: normalizedID, now: now)

        guard let request = provider.request() else {
            _ = try loadLocalSnippet(id: normalizedID, includeContext: true, now: now)
            guard let localNote = MemosWireFormat.parseNoteComment(
                id: commentID,
                rawComment: commentMarkdown,
                fallbackCreatedAt: now
            ) else {
                throw RewindError.invalidMetadataUpdate("Failed to construct note payload.")
            }
            try localNotesStore.appendNote(localNote, for: normalizedID)
            return try loadLocalSnippet(id: normalizedID, includeContext: true, now: now)
        }

        let baseURL = request.baseURL
        let token = try request.requiredToken()

        let (targetID, _, record, _) = try await loadSnippetForMutation(
            id: normalizedID, baseURL: baseURL, token: token, now: now
        )
        let comments = try await loadSnippetComments(id: targetID, baseURL: baseURL, token: token, now: now)

        let postedDTO = try await client.postMemoComment(
            memoID: targetID,
            commentID: commentID,
            content: commentMarkdown,
            baseURL: baseURL,
            token: token
        )
        let postedNote = MemosWireFormat.parseNoteComment(
            id: postedDTO.name,
            rawComment: postedDTO.content.isEmpty ? commentMarkdown : postedDTO.content,
            fallbackCreatedAt: postedDTO.createTime.flatMap(MemosWireFormat.parseISO8601) ?? now
        )

        let notes = LocalNotesStore.sortAndDeduplicate(comments.notes + [postedNote].compactMap { $0 })
        return record.withAttachments(conversationContext: comments.context, notes: notes)
    }

    public func archiveSnippet(id: String) async throws -> SnippetRecord {
        try await archiveSnippet(id: id, pendingCapture: nil).record
    }

    func archiveSnippet(
        id: String, pendingCapture: OutboxEntry?
    ) async throws -> (record: SnippetRecord, deliveredCapture: OutboxEntry?) {
        try await mutate(id: id) { targetID in
            try await archiveUnlocked(
                normalizedID: targetID, pendingCapture: pendingCapture?.clientClipId == targetID ? pendingCapture : nil
            )
        }
    }

    private func archiveUnlocked(
        normalizedID: String, pendingCapture: OutboxEntry?
    ) async throws -> (record: SnippetRecord, deliveredCapture: OutboxEntry?) {
        guard let request = provider.request() else {
            throw RewindError.missingCredentials
        }

        let baseURL = request.baseURL
        let token = try request.requiredToken()

        let (targetID, content, record, deliveredCapture) = try await loadSnippetForMutation(
            id: normalizedID, baseURL: baseURL, token: token, now: Date(), pendingCapture: pendingCapture
        )

        let updatedContent = MemosWireFormat.replacingWithSynthesizedTag(content)
        let patchedDTO = try await client.updateMemoContent(
            id: targetID,
            content: updatedContent,
            baseURL: baseURL,
            token: token
        )

        let finalContent = (patchedDTO?.content.isEmpty == false) ? patchedDTO!.content : updatedContent
        let finalCreatedAt = patchedDTO?.createTime.flatMap(MemosWireFormat.parseISO8601) ?? record.createdAt
        let finalName = (patchedDTO?.name.isEmpty == false) ? patchedDTO!.name : record.id

        _ = try? hotCache.removeCard(id: targetID)
        invalidateSnapshotCache()
        try? libraryCache.markStale()

        guard let updatedRecord = MemosWireFormat.parseSnippetRecord(
            id: finalName,
            rawContent: finalContent,
            createdAt: finalCreatedAt,
            dataOrigin: .remote
        ) else {
            throw RewindError.invalidServerResponse
        }
        return (updatedRecord, deliveredCapture)
    }

    private func loadSnippetForMutation(
        id: String, baseURL: URL, token: String, now: Date, pendingCapture: OutboxEntry? = nil
    ) async throws -> (targetID: String, content: String, record: SnippetRecord, deliveredCapture: OutboxEntry?) {
        let queued = outbox.loadEntries().first { $0.clientClipId == id }
        let capture = queued == nil ? pendingCapture : nil
        var targetID = id
        if let pending = queued ?? capture {
            let delivered = try await outbox.deliver(pending, using: client, baseURL: baseURL, token: token)
            try? outbox.removeEntry(matching: delivered.entry)
            targetID = delivered.card.id
            if targetID != id {
                await SnippetMutationQueue.shared.redirect(directory: mutationDirectory, from: id, to: targetID)
                try? localNotesStore.remapCardID(from: id, to: targetID)
                _ = try? hotCache.removeCard(id: id)
            }
        }
        let dto = try await client.getMemo(id: targetID, baseURL: baseURL, token: token)
        let createdAt = dto.createTime.flatMap(MemosWireFormat.parseISO8601)
            ?? dto.updateTime.flatMap(MemosWireFormat.parseISO8601)
            ?? now
        guard let record = MemosWireFormat.parseSnippetRecord(
            id: dto.name.isEmpty ? targetID : dto.name, rawContent: dto.content, createdAt: createdAt, dataOrigin: .remote
        ) else {
            throw RewindError.snippetNotFound(targetID)
        }
        return (targetID, dto.content, record, capture)
    }

    public func deleteSnippet(id: String) async throws -> SnippetDeletionResult {
        try await deleteSnippet(id: id, isOfflinePending: false)
    }

    func deleteSnippet(id: String, isOfflinePending: Bool) async throws -> SnippetDeletionResult {
        let normalizedID = try MemosWireFormat.normalizeSnippetID(id)
        // A provisional capture can be visible before it has an outbox entry; keep fast delete outside the mutation queue.
        if isOfflinePending || outbox.loadEntries().contains(where: { $0.clientClipId == normalizedID }) {
            if let pendingResult = try await deletePendingSnippetIfPresent(
                normalizedID: normalizedID,
                allowMissingOutboxEntry: isOfflinePending
            ) {
                return pendingResult
            }
        }

        return try await mutate(id: normalizedID) { targetID in
            let lease = try outbox.beginOriginalOperation(clipID: targetID)
            defer { lease.release() }
            try Task.checkCancellation()
            if let entry = outbox.loadEntries().first(where: { $0.clientClipId == targetID }) {
                return try await deletePendingSnippet(normalizedID: targetID, entry: entry)
            }
            return try await deleteSyncedSnippet(normalizedID: targetID)
        }
    }

    private func deletePendingSnippetIfPresent(
        normalizedID: String,
        allowMissingOutboxEntry: Bool
    ) async throws -> SnippetDeletionResult? {
        let lease = try outbox.beginOriginalOperation(clipID: normalizedID)
        defer { lease.release() }
        try Task.checkCancellation()
        let entry = outbox.loadEntries().first { $0.clientClipId == normalizedID }
        guard allowMissingOutboxEntry || entry != nil else { return nil }
        return try await deletePendingSnippet(normalizedID: normalizedID, entry: entry)
    }

    private func deletePendingSnippet(
        normalizedID: String,
        entry: OutboxEntry?
    ) async throws -> SnippetDeletionResult {
        let requiresRemoteDelete = entry?.originalUploadAttempted == true || entry?.remoteMemoCreated == true
        let remoteDeleteID = entry?.remoteMemoID ?? normalizedID
        guard let request = provider.request() else {
            if requiresRemoteDelete { throw RewindError.missingCredentials }
            return try finalizePendingDeletion(id: normalizedID)
        }

        let baseURL = request.baseURL
        let token: String
        switch request.resolution {
        case .resolved(let resolvedToken):
            token = resolvedToken
        case .developerCredentialsFailed(let failure):
            throw failure
        case .missing:
            if requiresRemoteDelete || isQAMode {
                throw RewindError.missingCredentials
            }
            return try finalizePendingDeletion(id: normalizedID)
        }

        do {
            let existedRemote = try await client.deleteMemo(id: remoteDeleteID, baseURL: baseURL, token: token)
            return try finalizePendingDeletion(
                id: normalizedID,
                remoteID: remoteDeleteID,
                disposition: existedRemote ? .remoteAndLocal : .localPendingOnly
            )
        } catch let error as RewindError {
            guard case .networkFailure = error, !requiresRemoteDelete else { throw error }
            try Task.checkCancellation()
            return try finalizePendingDeletion(id: normalizedID)
        }
    }

    private func deleteSyncedSnippet(normalizedID: String) async throws -> SnippetDeletionResult {
        guard let request = provider.request() else {
            throw RewindError.missingCredentials
        }

        let baseURL = request.baseURL
        let token = try request.requiredToken()

        let existedRemote = try await client.deleteMemo(id: normalizedID, baseURL: baseURL, token: token)
        try outbox.removeEntry(clientClipId: normalizedID)
        invalidateSnapshotCache()
        try? libraryCache.markStale(removingSnippetIDs: [normalizedID])
        _ = try? localNotesStore.removeNotes(for: normalizedID)
        let removedCache = (try? hotCache.removeCard(id: normalizedID)) ?? false
        return SnippetDeletionResult(
            id: normalizedID,
            deleted: existedRemote || removedCache,
            disposition: existedRemote ? .remoteAndLocal : .alreadyAbsent
        )
    }

    public func listPlaces(includeArchived: Bool = false) async throws -> PlaceListResult {
        try await listPlaces(includeArchived: includeArchived, fresh: false)
    }

    public func listPlaces(includeArchived: Bool, fresh: Bool) async throws -> PlaceListResult {
        let snapshot = try await loadLibrarySnapshot(now: Date(), allowCachedSnapshot: !fresh)
        return PlaceListResult(
            places: snapshot.places.filter { includeArchived || !$0.archived },
            resolution: snapshot.resolution
        )
    }

    public func upsertPlace(_ place: PlaceRecord) async throws -> PlaceRecord {
        guard let request = provider.request() else {
            throw RewindError.missingCredentials
        }
        let baseURL = request.baseURL
        let token = try request.requiredToken()
        invalidateSnapshotCache()
        try? libraryCache.markStale()

        let memoID = place.ref.memoID
        let savedContent: String
        if let created = try await client.createMemo(
            memoID: memoID,
            content: MemosWireFormat.formatPlaceMemo(place),
            baseURL: baseURL,
            token: token
        ) {
            savedContent = created.content
        } else {
            let existing = try await client.getMemo(id: memoID, baseURL: baseURL, token: token)
            guard let parsed = MemosWireFormat.parsePlaceMemo(existing.content), parsed.place.ref == place.ref else {
                throw RewindError.invalidMetadataUpdate("Memo '\(memoID)' exists but is not the place record #\(place.ref.tag).")
            }
            let updatedContent = MemosWireFormat.formatPlaceMemo(place, body: parsed.body)
            let patched = try await client.updateMemoContent(id: memoID, content: updatedContent, baseURL: baseURL, token: token)
            savedContent = (patched?.content.isEmpty == false) ? patched!.content : updatedContent
        }
        guard let saved = MemosWireFormat.parsePlaceMemo(savedContent)?.place else {
            throw RewindError.invalidServerResponse
        }
        try? placesCache.upsert(saved)
        try? libraryCache.markStale(upsertingPlace: saved)
        invalidateSnapshotCache()
        return saved
    }

    public func applyKnowledgeGraph(
        _ input: KnowledgeGraphApplyInput,
        now: Date = Date()
    ) async throws -> KnowledgeGraphApplyResult {
        guard !input.isEmpty else {
            throw RewindError.invalidMetadataUpdate("At least one role assignment or link change is required.")
        }
        invalidateSnapshotCache()
        try? libraryCache.markStale()
        let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: false)
        let knownIDs = Set(snapshot.snippets.map(\.id))

        var roleByClipID: [String: SnippetRole?] = [:]
        var addLinksBySource: [String: [SnippetLink]] = [:]
        var removeLinksBySource: [String: [SnippetLinkRemoval]] = [:]

        for assignment in input.setRoles {
            let clipID = try MemosWireFormat.normalizeSnippetID(assignment.clipID)
            guard knownIDs.contains(clipID) else {
                throw RewindError.snippetNotFound(clipID)
            }
            roleByClipID[clipID] = assignment.role
        }

        for addition in input.addLinks {
            let sourceID = try MemosWireFormat.normalizeSnippetID(addition.sourceID)
            let targetID = try MemosWireFormat.normalizeSnippetID(addition.targetID)
            guard MemosWireFormat.isValidMemoID(targetID) else {
                throw RewindError.invalidClipID(addition.targetID)
            }
            guard sourceID != targetID else {
                throw RewindError.invalidMetadataUpdate("Snippet '\(sourceID)' cannot link to itself.")
            }
            guard knownIDs.contains(sourceID) else {
                throw RewindError.snippetNotFound(sourceID)
            }
            guard knownIDs.contains(targetID) else {
                throw RewindError.snippetNotFound(targetID)
            }
            addLinksBySource[sourceID, default: []].append(
                SnippetLink(kind: addition.kind, targetID: targetID, rationale: addition.rationale)
            )
        }

        for removal in input.removeLinks {
            let sourceID = try MemosWireFormat.normalizeSnippetID(removal.sourceID)
            let targetID = try MemosWireFormat.normalizeSnippetID(removal.targetID)
            guard knownIDs.contains(sourceID) else {
                throw RewindError.snippetNotFound(sourceID)
            }
            removeLinksBySource[sourceID, default: []].append(
                SnippetLinkRemoval(kind: removal.kind, targetID: targetID)
            )
        }

        let affectedIDs = Set(roleByClipID.keys)
            .union(addLinksBySource.keys)
            .union(removeLinksBySource.keys)
            .sorted()

        var updatedIDs: [String] = []
        for clipID in affectedIDs {
            var addTags: [String] = []
            var removeTags: [String] = []
            if let roleBox = roleByClipID[clipID] {
                let delta = SnippetRole.replacementTags(setting: roleBox)
                addTags.append(contentsOf: delta.addTags)
                removeTags.append(contentsOf: delta.removeTags)
            }
            let patch = SnippetMetadataPatch(
                addTags: addTags,
                removeTags: removeTags,
                addLinks: addLinksBySource[clipID] ?? [],
                removeLinks: removeLinksBySource[clipID] ?? []
            )
            guard !patch.isEmpty else { continue }
            let updated = try await updateSnippetMetadata(id: clipID, patch: patch, now: now)
            updatedIDs.append(updated.id)
        }
        invalidateSnapshotCache()
        try? libraryCache.markStale()
        return KnowledgeGraphApplyResult(
            updatedClipIDs: updatedIDs,
            appliedRoles: input.setRoles.count,
            addedLinks: input.addLinks.count,
            removedLinks: input.removeLinks.count
        )
    }

    public func listKnowledgeTensions(
        place: PlaceRef? = nil,
        windowHours: Double? = nil,
        kinds: Set<KnowledgeTensionKind>? = nil,
        now: Date = Date()
    ) async throws -> KnowledgeTensionsResult {
        try await listKnowledgeTensions(place: place, windowHours: windowHours, kinds: kinds, fresh: false, now: now)
    }

    public func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        fresh: Bool,
        now: Date
    ) async throws -> KnowledgeTensionsResult {
        let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: !fresh)
        let nodes = snapshot.snippets.map(KnowledgeNodeSnapshot.init(record:))
        let analysis = KnowledgeTensionDetector.analyze(nodes: nodes, now: now)
        let recordsByID = Dictionary(uniqueKeysWithValues: snapshot.snippets.map { ($0.id, $0) })
        let cutoff = windowHours.map { now.addingTimeInterval(-max(0, $0) * 3600) }

        let filtered = analysis.tensions.filter { tension in
            if let kinds, !kinds.isEmpty, !kinds.contains(tension.kind) {
                return false
            }
            let involved = tension.involvedClipIDs.compactMap { recordsByID[$0] }
            if let place, !involved.contains(where: { $0.places.contains(place) }) {
                return false
            }
            if let cutoff, !involved.contains(where: { $0.createdAt >= cutoff }) {
                return false
            }
            return true
        }
        return KnowledgeTensionsResult(
            tensions: filtered,
            resolution: snapshot.resolution,
            pendingOutboxCount: snapshot.pendingOutboxCount
        )
    }

    public func triageDuplicates(
        _ config: MemorySleepConfig = MemorySleepConfig(),
        now: Date = Date()
    ) async throws -> MemorySleepReport {
        guard MemorySleepEngine.isTriageEnabled(environment: environment) else {
            return MemorySleepEngine.disabledReport(config: config, scannedTotal: 0, now: now)
        }
        try config.validate()

        guard let request = provider.request() else {
            return try buildLocalSleepReport(config: config, now: now, cachedEntry: nil, dataTrust: "local_cache")
        }
        let baseURL = request.baseURL
        let token: String
        switch request.resolution {
        case .resolved(let resolvedToken):
            token = resolvedToken
        case .developerCredentialsFailed(let failure):
            return try buildLocalSleepReport(
                config: config,
                now: now,
                cachedEntry: nil,
                dataTrust: "offline_cache: \(failure.localizedDescription(in: .en))"
            )
        case .missing:
            if isQAMode {
                throw RewindError.missingCredentials
            }
            return try buildLocalSleepReport(config: config, now: now, cachedEntry: nil, dataTrust: "local_cache")
        }

        do {
            return try await runOnlineTriage(config, baseURL: baseURL, token: token, now: now)
        } catch {
            if case RewindError.httpError(statusCode: 401, _) = error {
                invalidateSnapshotCache()
                try? libraryCache.clear()
                return try buildLocalSleepReport(
                    config: config,
                    now: now,
                    cachedEntry: nil,
                    dataTrust: "offline_cache: \(Self.describeFallbackReason(error))"
                )
            }
            let fallbackEntry = libraryCache.loadOfflineFallback(baseURL: baseURL, token: token)
            return try buildLocalSleepReport(
                config: config,
                now: now,
                cachedEntry: fallbackEntry,
                dataTrust: "offline_cache: \(Self.describeFallbackReason(error))"
            )
        }
    }

    public func applyDuplicateTriage(
        _ config: MemorySleepConfig = MemorySleepConfig(),
        now: Date = Date()
    ) async throws -> MemorySleepApplyResult {
        guard MemorySleepEngine.isTriageEnabled(environment: environment) else {
            throw RewindError.invalidMetadataUpdate(
                "Sleep triage is disabled via \(MemorySleepEngine.disableTriageEnvironmentKey)=1."
            )
        }
        try config.validate()
        guard !config.includeArchived else {
            throw RewindError.invalidMetadataUpdate(
                "Cannot combine includeArchived with apply; only NORMAL memos may be archived into an undoable batch."
            )
        }
        guard let request = provider.request() else {
            throw RewindError.missingCredentials
        }
        let baseURL = request.baseURL
        let token = try request.requiredToken()
        let report = try await runOnlineTriage(config, baseURL: baseURL, token: token, now: now)

        var targets: [(id: String, memoName: String)] = []
        var seenMemoNames: Set<String> = []
        for cluster in report.clusters {
            for duplicate in cluster.duplicates where seenMemoNames.insert(duplicate.memoName).inserted {
                targets.append((id: duplicate.id, memoName: duplicate.memoName))
            }
        }
        guard !targets.isEmpty else {
            return MemorySleepApplyResult(batchID: nil, archivedMemoNames: [], failed: [], report: report)
        }

        var archivedMemoNames: [String] = []
        var archivedIDs: Set<String> = []
        var failed: [MemorySleepItemFailure] = []
        for target in targets {
            do {
                _ = try await client.updateMemoState(
                    id: target.memoName,
                    state: "ARCHIVED",
                    baseURL: baseURL,
                    token: token
                )
                archivedMemoNames.append(target.memoName)
                archivedIDs.insert(target.id)
            } catch {
                failed.append(
                    MemorySleepItemFailure(
                        memoName: target.memoName,
                        reason: Self.describeFallbackReason(error)
                    )
                )
            }
        }

        var recordedBatchID: String?
        if !archivedMemoNames.isEmpty {
            let batch = try sleepLedger.recordBatch(
                memoNames: archivedMemoNames,
                clusterCount: report.clusters.count,
                olderThanHours: config.olderThanHours,
                similarityThreshold: config.similarityThreshold,
                now: now
            )
            recordedBatchID = batch.batchID
            for id in archivedIDs {
                _ = try? hotCache.removeCard(id: id)
            }
            invalidateSnapshotCache()
            try? libraryCache.markStale(removingSnippetIDs: archivedIDs)
        }

        return MemorySleepApplyResult(
            batchID: recordedBatchID,
            archivedMemoNames: archivedMemoNames,
            failed: failed,
            report: report
        )
    }

    public func undoDuplicateTriage(
        batchID: String,
        now: Date = Date()
    ) async throws -> MemorySleepUndoResult {
        guard let request = provider.request() else {
            throw RewindError.missingCredentials
        }
        let baseURL = request.baseURL
        let token = try request.requiredToken()
        guard let batch = try sleepLedger.findBatch(id: batchID, now: now) else {
            throw RewindError.snippetNotFound(batchID)
        }
        if batch.undoneAt != nil {
            return MemorySleepUndoResult(
                batchID: batch.batchID,
                restoredMemoNames: [],
                alreadyRestored: true,
                failed: []
            )
        }

        var restoredMemoNames: [String] = []
        var failed: [MemorySleepItemFailure] = []
        for memoName in batch.memoNames {
            do {
                _ = try await client.updateMemoState(
                    id: memoName,
                    state: "NORMAL",
                    baseURL: baseURL,
                    token: token
                )
                restoredMemoNames.append(memoName)
            } catch {
                failed.append(
                    MemorySleepItemFailure(
                        memoName: memoName,
                        reason: Self.describeFallbackReason(error)
                    )
                )
            }
        }

        if failed.isEmpty {
            _ = try sleepLedger.markUndone(batchID: batch.batchID, now: now)
        }
        if !restoredMemoNames.isEmpty {
            invalidateSnapshotCache()
            try? libraryCache.markStale()
        }

        return MemorySleepUndoResult(
            batchID: batch.batchID,
            restoredMemoNames: restoredMemoNames,
            alreadyRestored: false,
            failed: failed
        )
    }

    public func listSleepBatches(now: Date = Date()) throws -> [MemorySleepBatchRecord] {
        try sleepLedger.loadBatches(now: now)
    }

    private func runOnlineTriage(
        _ config: MemorySleepConfig,
        baseURL: URL,
        token: String,
        now: Date
    ) async throws -> MemorySleepReport {
        var rawMemos: [(dto: MemoWireDTO, fallbackState: String)] = []
        var seenIDs: Set<String> = []

        func appendUnique(_ memos: [MemoWireDTO], fallbackState: String) {
            for dto in memos {
                let key = (try? MemosWireFormat.normalizeSnippetID(dto.name)) ?? dto.name
                if seenIDs.insert(key).inserted {
                    rawMemos.append((dto: dto, fallbackState: fallbackState))
                }
            }
        }

        let normalMemos = try await client.listMemos(baseURL: baseURL, token: token, state: "NORMAL")
        appendUnique(normalMemos, fallbackState: "NORMAL")

        if config.includeArchived {
            let archivedMemos = try await client.listMemos(baseURL: baseURL, token: token, state: "ARCHIVED")
            appendUnique(archivedMemos, fallbackState: "ARCHIVED")
        }

        var inputs: [MemorySleepInput] = []
        inputs.reserveCapacity(rawMemos.count)
        for item in rawMemos {
            let dto = item.dto
            let createdAt = dto.createTime.flatMap(MemosWireFormat.parseISO8601)
                ?? dto.updateTime.flatMap(MemosWireFormat.parseISO8601)
                ?? now
            let effectiveState = dto.state ?? item.fallbackState
            if let place = MemosWireFormat.parsePlaceMemo(dto.content)?.place {
                let placeID = (try? MemosWireFormat.normalizeSnippetID(dto.name)) ?? place.ref.memoID
                let memoName = dto.name.hasPrefix("memos/") ? dto.name : "memos/\(placeID)"
                inputs.append(
                    MemorySleepInput(
                        id: placeID,
                        memoName: memoName,
                        title: place.title,
                        sourcePlatform: "place",
                        sourceURL: nil,
                        verbatimText: dto.content,
                        createdAt: createdAt,
                        noteCount: 0,
                        hasMetadata: true,
                        state: effectiveState,
                        isPlace: true
                    )
                )
                continue
            }
            guard let record = MemosWireFormat.parseSnippetRecord(
                id: dto.name,
                rawContent: dto.content,
                createdAt: createdAt,
                dataOrigin: .remote
            ) else {
                continue
            }
            let memoName = dto.name.hasPrefix("memos/") ? dto.name : "memos/\(record.id)"
            let localNoteCount = localNotesStore.loadNotes(for: record.id).count
            inputs.append(
                MemorySleepInput(
                    id: record.id,
                    memoName: memoName,
                    title: record.title,
                    sourcePlatform: record.sourcePlatform,
                    sourceURL: record.sourceURL,
                    verbatimText: record.verbatimText,
                    createdAt: record.createdAt,
                    noteCount: localNoteCount,
                    hasMetadata: Self.snippetHasRichMetadata(record),
                    state: effectiveState,
                    isPlace: false
                )
            )
        }

        let initialReport = try MemorySleepEngine.analyze(
            inputs: inputs,
            config: config,
            now: now,
            environment: environment
        )
        guard !initialReport.clusters.isEmpty else {
            return initialReport
        }

        var clusterMemberIDs: Set<String> = []
        for cluster in initialReport.clusters {
            clusterMemberIDs.insert(cluster.anchor.id)
            for duplicate in cluster.duplicates {
                clusterMemberIDs.insert(duplicate.id)
            }
        }

        var noteCountsByID: [String: Int] = [:]
        for memberID in clusterMemberIDs.sorted() {
            if let comments = try? await client.listMemoComments(id: memberID, baseURL: baseURL, token: token) {
                let parsed = MemosWireFormat.parseMemoComments(
                    comments,
                    localNotes: localNotesStore.loadNotes(for: memberID),
                    includeContext: false,
                    now: now
                )
                noteCountsByID[memberID] = parsed.notes.count
            }
        }
        return MemorySleepEngine.reElectAnchors(in: initialReport, noteCountsByID: noteCountsByID)
    }

    private func buildLocalSleepReport(
        config: MemorySleepConfig,
        now: Date,
        cachedEntry: LibraryCache.Entry?,
        dataTrust: String
    ) throws -> MemorySleepReport {
        var inputsByID: [String: MemorySleepInput] = [:]
        if let cachedEntry {
            for record in cachedEntry.snippets {
                let noteCount = max(record.notes.count, localNotesStore.loadNotes(for: record.id).count)
                inputsByID[record.id] = MemorySleepInput(
                    id: record.id,
                    memoName: "memos/\(record.id)",
                    title: record.title,
                    sourcePlatform: record.sourcePlatform,
                    sourceURL: record.sourceURL,
                    verbatimText: record.verbatimText,
                    createdAt: record.createdAt,
                    noteCount: noteCount,
                    hasMetadata: Self.snippetHasRichMetadata(record),
                    state: nil,
                    isPlace: false
                )
            }
        }
        for card in hotCache.loadCards(now: now) where inputsByID[card.id] == nil {
            guard let record = MemosWireFormat.parseSnippetRecord(
                id: card.id,
                rawContent: card.rawContent,
                createdAt: card.createdAt,
                dataOrigin: card.isOfflinePending ? .offlinePending : .localCache
            ) else {
                continue
            }
            let noteCount = localNotesStore.loadNotes(for: record.id).count
            inputsByID[record.id] = MemorySleepInput(
                id: record.id,
                memoName: "memos/\(record.id)",
                title: record.title,
                sourcePlatform: record.sourcePlatform,
                sourceURL: record.sourceURL,
                verbatimText: record.verbatimText,
                createdAt: record.createdAt,
                noteCount: noteCount,
                hasMetadata: Self.snippetHasRichMetadata(record),
                state: nil,
                isPlace: false
            )
        }
        let report = try MemorySleepEngine.analyze(
            inputs: Array(inputsByID.values),
            config: config,
            now: now,
            environment: environment
        )
        return MemorySleepReport(
            generatedAt: report.generatedAt,
            olderThanHours: report.olderThanHours,
            similarityThreshold: report.similarityThreshold,
            maxClusterSize: report.maxClusterSize,
            summary: report.summary,
            clusters: report.clusters,
            dataTrust: dataTrust,
            readOnly: true
        )
    }

    private static func snippetHasRichMetadata(_ record: SnippetRecord) -> Bool {
        let hasTextMeta = [record.title, record.sessionTopic, record.contextSummary]
            .contains { !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        return hasTextMeta
            || !record.keywords.isEmpty
            || !record.tags.isEmpty
            || !record.places.isEmpty
            || !record.links.isEmpty
            || record.color != nil
            || record.role != nil
    }

    private func invalidateSnapshotCache() {
        snapshotCache?.withLock { $0 = nil }
    }

    private func finalizePendingDeletion(
        id normalizedID: String,
        remoteID: String? = nil,
        disposition: SnippetDeletionDisposition = .localPendingOnly
    ) throws -> SnippetDeletionResult {
        try outbox.removeEntry(clientClipId: normalizedID)
        invalidateSnapshotCache()
        var removedIDs: Set<String> = [normalizedID]
        if let remoteID { removedIDs.insert(remoteID) }
        try? libraryCache.markStale(removingSnippetIDs: removedIDs)
        _ = try? hotCache.removeCard(id: normalizedID)
        _ = try? localNotesStore.removeNotes(for: normalizedID)
        if let remoteID, remoteID != normalizedID {
            _ = try? hotCache.removeCard(id: remoteID)
            _ = try? localNotesStore.removeNotes(for: remoteID)
        }
        return SnippetDeletionResult(id: normalizedID, deleted: true, disposition: disposition)
    }

    private func enqueueLocalCreatedClip(
        clientClipId: String,
        rawContent: String,
        conversationContext: CaptureContext?,
        contextComment: String?,
        remoteMemoID: String? = nil,
        now: Date
    ) throws -> SnippetRecord {
        let baseEntry = OutboxEntry(
            clientClipId: clientClipId,
            memoContent: rawContent,
            commentContent: contextComment,
            createdAt: now
        )
        let entry = remoteMemoID.map { baseEntry.markingRemoteMemoCreated(id: $0) } ?? baseEntry
        try outbox.enqueue(entry)
        if let hotCard = MemosWireFormat.parseMemo(
            id: clientClipId,
            rawContent: rawContent,
            createdAt: now,
            now: now,
            isOfflinePending: true
        ) {
            try hotCache.upsertCard(hotCard, now: now)
        }
        guard let record = MemosWireFormat.parseSnippetRecord(
            id: clientClipId,
            rawContent: rawContent,
            createdAt: now,
            dataOrigin: .offlinePending,
            conversationContext: conversationContext,
            notes: localNotesStore.loadNotes(for: clientClipId)
        ) else {
            throw RewindError.ioError("Failed to parse created local snippet")
        }
        return record
    }

    private func updateLocalSnippetMetadata(
        id normalizedID: String,
        patch: SnippetMetadataPatch,
        now: Date
    ) throws -> SnippetRecord {
        if let existingEntry = outbox.loadEntries().first(where: { $0.clientClipId == normalizedID }) {
            guard MemosWireFormat.parseSnippetRecord(
                id: existingEntry.clientClipId,
                rawContent: existingEntry.memoContent,
                createdAt: existingEntry.createdAt,
                dataOrigin: .offlinePending
            ) != nil else {
                throw RewindError.snippetNotFound(normalizedID)
            }
            let updatedContent = MemosWireFormat.updatingSnippetMetadata(
                rawContent: existingEntry.memoContent,
                title: patch.title,
                sessionTopic: patch.sessionTopic,
                contextSummary: patch.contextSummary,
                keywords: patch.keywords,
                addTags: patch.addTags,
                removeTags: patch.removeTags,
                addLinks: patch.addLinks,
                removeLinks: patch.removeLinks,
                selfID: normalizedID,
                archived: patch.archived
            )
            let updatedEntry = OutboxEntry(
                clientClipId: existingEntry.clientClipId,
                memoContent: updatedContent,
                commentContent: existingEntry.commentContent,
                createdAt: existingEntry.createdAt,
                original: existingEntry.original
            )
            try outbox.replaceEntry(existingEntry, with: updatedEntry)
            if let hotCard = MemosWireFormat.parseMemo(
                id: existingEntry.clientClipId,
                rawContent: updatedContent,
                createdAt: existingEntry.createdAt,
                now: now,
                isOfflinePending: true
            ) {
                try hotCache.upsertCard(hotCard, now: now)
            } else {
                _ = try? hotCache.removeCard(id: normalizedID)
            }
            guard let updatedRecord = MemosWireFormat.parseSnippetRecord(
                id: existingEntry.clientClipId,
                rawContent: updatedContent,
                createdAt: existingEntry.createdAt,
                dataOrigin: .offlinePending,
                notes: localNotesStore.loadNotes(for: normalizedID)
            ) else {
                throw RewindError.ioError("Failed to parse updated local snippet")
            }
            return updatedRecord
        }

        let cachedCards = hotCache.loadCards(now: now)
        if let card = cachedCards.first(where: { $0.id == normalizedID }),
           MemosWireFormat.parseSnippetRecord(
               id: card.id,
               rawContent: card.rawContent,
               createdAt: card.createdAt,
               dataOrigin: card.isOfflinePending ? .offlinePending : .localCache
           ) != nil {
            guard !MemosWireFormat.hasOriginal(in: card.rawContent) else {
                throw RewindError.missingCredentials
            }
            let updatedContent = MemosWireFormat.updatingSnippetMetadata(
                rawContent: card.rawContent,
                title: patch.title,
                sessionTopic: patch.sessionTopic,
                contextSummary: patch.contextSummary,
                keywords: patch.keywords,
                addTags: patch.addTags,
                removeTags: patch.removeTags,
                addLinks: patch.addLinks,
                removeLinks: patch.removeLinks,
                selfID: card.id,
                archived: patch.archived
            )
            let updatedEntry = OutboxEntry(
                clientClipId: card.id,
                memoContent: updatedContent,
                commentContent: nil,
                createdAt: card.createdAt
            )
            try outbox.enqueue(updatedEntry)
            if let hotCard = MemosWireFormat.parseMemo(
                id: card.id,
                rawContent: updatedContent,
                createdAt: card.createdAt,
                now: now,
                isOfflinePending: true
            ) {
                try hotCache.upsertCard(hotCard, now: now)
            } else {
                _ = try? hotCache.removeCard(id: normalizedID)
            }
            guard let updatedRecord = MemosWireFormat.parseSnippetRecord(
                id: card.id,
                rawContent: updatedContent,
                createdAt: card.createdAt,
                dataOrigin: .offlinePending,
                notes: localNotesStore.loadNotes(for: normalizedID)
            ) else {
                throw RewindError.ioError("Failed to parse updated cached snippet")
            }
            return updatedRecord
        }

        throw RewindError.snippetNotFound(normalizedID)
    }

    private func buildLibrarySnapshot(
        now: Date,
        resolution: SnippetResolutionMode,
        memos: [MemoWireDTO]? = nil,
        cachedEntry: LibraryCache.Entry? = nil,
        markCachedAsLocalCache: Bool = false
    ) throws -> LibrarySnapshot {
        let pending = try pendingRemoteDeletes.load()
        var snippets: [String: SnippetRecord] = [:]
        var places: [PlaceRef: PlaceRecord] = [:]
        var cards: [String: RewindCard] = [:]
        let cutoff = now.addingTimeInterval(-RewindCard.hotWindowSeconds)
        func addSnippet(id: String, content: String, createdAt: Date, origin: SnippetDataOrigin, canBeHot: Bool = true) {
            guard let record = MemosWireFormat.parseSnippetRecord(
                id: id, rawContent: content, createdAt: createdAt, dataOrigin: origin
            ) else { return }
            guard !pending.contains(record.id) else { return }
            snippets[record.id] = record
            cards[record.id] = nil
            guard canBeHot, createdAt >= cutoff, record.status != .synthesized else { return }
            cards[record.id] = RewindCard(
                from: record, rawContent: content,
                status: record.status == .ready ? .ready : .pending,
                isOfflinePending: origin == .offlinePending
            )
        }
        func addCachedRecord(_ record: SnippetRecord) {
            guard !pending.contains(record.id) else { return }
            let effectiveRecord: SnippetRecord
            if markCachedAsLocalCache, record.dataOrigin == .remote {
                effectiveRecord = SnippetRecord(
                    id: record.id,
                    status: record.status,
                    sourcePlatform: record.sourcePlatform,
                    title: record.title,
                    sessionTopic: record.sessionTopic,
                    contextSummary: record.contextSummary,
                    keywords: record.keywords,
                    sourceTitle: record.sourceTitle,
                    sourceURL: record.sourceURL,
                    verbatimText: record.verbatimText,
                    createdAt: record.createdAt,
                    dataOrigin: .localCache,
                    conversationContext: record.conversationContext,
                    tags: record.tags,
                    links: record.links,
                    notes: record.notes,
                    hasOriginal: record.hasOriginal,
                    messageAnchor: record.messageAnchor
                )
            } else {
                effectiveRecord = record
            }
            snippets[effectiveRecord.id] = effectiveRecord
            cards[effectiveRecord.id] = nil
            guard effectiveRecord.createdAt >= cutoff, effectiveRecord.status != .synthesized else { return }
            cards[effectiveRecord.id] = LibraryProjector.synthesizeRewindCard(from: effectiveRecord)
        }
        if let memos {
            for dto in memos {
                if let place = MemosWireFormat.parsePlaceMemo(dto.content)?.place {
                    if places[place.ref] == nil || [place.ref.memoID, "memos/\(place.ref.memoID)"].contains(dto.name) {
                        places[place.ref] = place
                    }
                } else {
                    let created = dto.createTime.flatMap(MemosWireFormat.parseISO8601)
                    if let date = created ?? dto.updateTime.flatMap(MemosWireFormat.parseISO8601) {
                        addSnippet(id: dto.name, content: dto.content, createdAt: date, origin: .remote, canBeHot: created != nil)
                    }
                }
            }
        } else if let cachedEntry {
            for place in cachedEntry.places { places[place.ref] = place }
            if markCachedAsLocalCache {
                for place in placesCache.load() { places[place.ref] = place }
            }
            for record in cachedEntry.snippets {
                addCachedRecord(record)
            }
            if markCachedAsLocalCache {
                for card in hotCache.loadCards(now: now) where snippets[card.id] == nil {
                    addSnippet(
                        id: card.id, content: card.rawContent, createdAt: card.createdAt,
                        origin: card.isOfflinePending ? .offlinePending : .localCache
                    )
                }
            }
        } else {
            for place in placesCache.load() { places[place.ref] = place }
            for card in hotCache.loadCards(now: now) {
                addSnippet(
                    id: card.id, content: card.rawContent, createdAt: card.createdAt,
                    origin: card.isOfflinePending ? .offlinePending : .localCache
                )
            }
        }
        let entries = outbox.loadEntries().filter { !pending.contains($0.clientClipId) }
        for entry in entries where snippets[entry.clientClipId]?.dataOrigin != .remote {
            addSnippet(id: entry.clientClipId, content: entry.memoContent, createdAt: entry.createdAt, origin: .offlinePending)
        }
        return LibrarySnapshot(
            snippets: snippets.values.sorted(by: Self.newestFirst),
            places: places.values.sorted { $0.ref < $1.ref },
            hotCards: cards.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt },
            resolution: resolution, pendingOutboxCount: entries.count
        )
    }

    private func loadOutboxSnippet(
        id normalizedID: String,
        includeContext: Bool
    ) -> SnippetRecord? {
        guard let entry = outbox.loadEntries().first(where: { $0.clientClipId == normalizedID }) else {
            return nil
        }
        let context = includeContext
            ? entry.commentContent.flatMap(MemosWireFormat.parseContextComment)
            : nil
        return MemosWireFormat.parseSnippetRecord(
            id: entry.clientClipId,
            rawContent: entry.memoContent,
            createdAt: entry.createdAt,
            dataOrigin: .offlinePending,
            conversationContext: context,
            notes: localNotesStore.loadNotes(for: normalizedID)
        )
    }

    private func loadLocalSnippet(
        id normalizedID: String,
        includeContext: Bool,
        now: Date
    ) throws -> SnippetRecord {
        if let outboxRecord = loadOutboxSnippet(id: normalizedID, includeContext: includeContext) {
            return outboxRecord
        }
        return try loadCachedSnippet(id: normalizedID, now: now)
    }

    private func loadCachedSnippet(id normalizedID: String, now: Date) throws -> SnippetRecord {
        let cachedCards = hotCache.loadCards(now: now)
        if let card = cachedCards.first(where: { $0.id == normalizedID }),
           let record = MemosWireFormat.parseSnippetRecord(
               id: card.id,
               rawContent: card.rawContent,
               createdAt: card.createdAt,
               dataOrigin: card.isOfflinePending ? .offlinePending : .localCache,
               notes: localNotesStore.loadNotes(for: normalizedID)
           ) {
            return record
        }
        throw RewindError.snippetNotFound(normalizedID)
    }

    private static func newestFirst(_ lhs: SnippetRecord, _ rhs: SnippetRecord) -> Bool {
        lhs.createdAt == rhs.createdAt ? lhs.id < rhs.id : lhs.createdAt > rhs.createdAt
    }

    private static func applyQuery(
        _ query: SnippetQuery, to records: [SnippetRecord], places: [PlaceRecord], now: Date
    ) -> [SnippetRecord] {
        let cutoff = query.windowHours.map { now.addingTimeInterval(-max(0, $0) * 3600) }
        let platform = query.sourcePlatform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let conversationID = query.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let terms = (query.searchText ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        let placesByRef = Dictionary(uniqueKeysWithValues: places.map { ($0.ref, $0) })

        let ranked = records.compactMap { record -> (record: SnippetRecord, score: Int)? in
            if let cutoff, record.createdAt < cutoff { return nil }
            switch query.status {
            case .active where record.status == .synthesized: return nil
            case .ready where record.status != .ready: return nil
            case .pending where record.status != .pending: return nil
            case .synthesized where record.status != .synthesized: return nil
            default: break
            }
            if !platform.isEmpty, record.sourcePlatform.lowercased() != platform { return nil }
            if let place = query.place, !record.places.contains(place) { return nil }
            if query.unplaced, !record.isUnplaced { return nil }
            if let color = query.color, record.color != color { return nil }
            if let role = query.role, record.role != role { return nil }
            if let hasLinks = query.hasLinks, (!record.links.isEmpty) != hasLinks { return nil }
            if !conversationID.isEmpty {
                let parsedID = SourceLocator.parse(sourceURL: record.sourceURL)?.sessionID?.lowercased()
                let rawSource = record.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let contextID = record.conversationContext?.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard parsedID == conversationID || rawSource == conversationID || contextID == conversationID else { return nil }
            }
            guard !terms.isEmpty else { return (record, 0) }

            let primary = ([record.title ?? ""] + record.keywords + record.tags).map { $0.lowercased() }
            let secondary = [record.sessionTopic ?? "", record.contextSummary ?? "", record.sourceTitle, record.sourceURL ?? ""]
                .map { $0.lowercased() }
            let body = record.verbatimText.lowercased()
            var score = 0
            for term in terms {
                if primary.contains(where: { $0.contains(term) }) || record.places.contains(where: {
                    $0.tag.contains(term) || placesByRef[$0]?.matches(String(term)) == true
                }) {
                    score += terms.count + 1
                } else if secondary.contains(where: { $0.contains(term) }) {
                    score += 1
                } else if !body.contains(term) {
                    return nil
                }
            }
            return (record, score)
        }.sorted { lhs, rhs in
            lhs.score == rhs.score ? newestFirst(lhs.record, rhs.record) : lhs.score > rhs.score
        }

        switch query.resultLimit {
        case .bounded(let count):
            return ranked.prefix(min(max(count, 1), 500)).map(\.record)
        case .unbounded:
            return ranked.map(\.record)
        }
    }

    private static func mergeMessageAnchor(
        explicit explicitAnchor: MessageAnchor?,
        context contextAnchor: MessageAnchor?
    ) -> MessageAnchor? {
        guard let ctxAnchor = contextAnchor else {
            return explicitAnchor
        }
        guard let explicitAnchor else {
            return ctxAnchor
        }
        if let explicitStep = explicitAnchor.stepIndex,
           let ctxStep = ctxAnchor.stepIndex,
           explicitStep != ctxStep {
            return ctxAnchor
        }
        let merged = MessageAnchor(
            stepIndex: explicitAnchor.stepIndex ?? ctxAnchor.stepIndex,
            turnIndex: explicitAnchor.turnIndex ?? ctxAnchor.turnIndex,
            role: explicitAnchor.role ?? ctxAnchor.role
        )
        return merged.isEmpty ? nil : merged
    }

    private static func describeFallbackReason(_ error: any Error) -> String {
        if let rewindError = error as? RewindError {
            return rewindError.localizedDescription(in: .en)
        }
        return error.localizedDescription
    }
}
