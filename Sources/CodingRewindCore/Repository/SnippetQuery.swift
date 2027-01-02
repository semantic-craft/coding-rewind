// SPDX-License-Identifier: MIT

import Foundation
import os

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
    public let includesHotCards: Bool

    init(snippets: [SnippetRecord], places: [PlaceRecord], hotCards: [RewindCard],
         resolution: SnippetResolutionMode, pendingOutboxCount: Int, includesHotCards: Bool = true) {
        self.snippets = snippets
        self.places = places
        self.hotCards = hotCards
        self.resolution = resolution
        self.pendingOutboxCount = pendingOutboxCount
        self.includesHotCards = includesHotCards
    }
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
