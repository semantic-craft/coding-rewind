// SPDX-License-Identifier: MIT

import Foundation

public enum CaptureSourceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case geminiWeb = "gemini"
    case antigravity = "antigravity"
    case chatGPTApp = "chatgpt"
    case x = "x"

    public init?(sourcePlatform: String) {
        switch sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "gemini":
            self = .geminiWeb
        case "antigravity":
            self = .antigravity
        case "chatgpt":
            self = .chatGPTApp
        case "x", "twitter":
            self = .x
        default:
            return nil
        }
    }
}

public enum SearchHitSlot: String, Codable, Equatable, Hashable, Sendable {
    case metadata
    case verbatimBody
    case promptContext
    case agentNote
}

public enum LibraryScope: Equatable, Hashable, Sendable {
    case all
    case unplacedInbox
    case tensions
    case hot72Hours
    case archived
    case source(CaptureSourceKind)
    case place(PlaceRef)
}

public enum LibraryLayoutMode: String, CaseIterable, Codable, Hashable, Sendable {
    case bentoCards
    case sessionTimeline
    case readingStrip
}

public struct SessionGroupKey: Hashable, Codable, Sendable {
    public let rawValue: String
    public let isSyntheticFallback: Bool

    public init(rawValue: String, isSyntheticFallback: Bool) {
        self.rawValue = rawValue
        self.isSyntheticFallback = isSyntheticFallback
    }
}

public struct SuggestedPlaceCandidate: Equatable, Hashable, Sendable {
    public enum MatchReason: Equatable, Hashable, Sendable {
        case keywordAlias
        case sameSessionInherited
    }

    public let place: PlaceRecord
    public let reason: MatchReason

    public init(place: PlaceRecord, reason: MatchReason) {
        self.place = place
        self.reason = reason
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(place.ref)
        hasher.combine(place.title)
        hasher.combine(place.aliases)
        hasher.combine(place.externalRef)
        hasher.combine(place.archived)
        hasher.combine(reason)
    }
}

public struct LibraryClipItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let source: CaptureSourceKind?
    public let sourcePlatform: String
    public let sourceTitle: String
    public let sourceURL: String?
    public let sourceLocator: SourceLocator?
    public let sessionKey: SessionGroupKey
    public let sessionTopic: String?
    public let contextSummary: String?
    public let keywords: [String]
    public let title: String
    public let metadataTitle: String?
    public let precedingPromptEyebrow: String?
    public let verbatimMarkdown: String
    public let codePreviewLines: String
    public let isCodeDominant: Bool
    public let places: [PlaceRef]
    public let customTags: [String]
    public let color: SnippetColor?
    public let role: SnippetRole?
    public let links: [SnippetLink]
    public let resolvedLinks: [ResolvedSnippetLink]
    public let supersededBy: ResolvedSnippetLink?
    public let suggestedPlaces: [SuggestedPlaceCandidate]
    public let hitSlot: SearchHitSlot?
    public let status: SnippetStatus
    public let isQueuedOffline: Bool
    public let hasOriginal: Bool
    public let createdAt: Date
    public let messageAnchor: MessageAnchor?

    public init(
        id: String,
        source: CaptureSourceKind?,
        sourcePlatform: String,
        sourceTitle: String,
        sourceURL: String?,
        sourceLocator: SourceLocator?,
        sessionKey: SessionGroupKey,
        sessionTopic: String?,
        contextSummary: String?,
        keywords: [String],
        title: String,
        precedingPromptEyebrow: String?,
        verbatimMarkdown: String,
        codePreviewLines: String,
        isCodeDominant: Bool,
        places: [PlaceRef],
        customTags: [String],
        suggestedPlaces: [SuggestedPlaceCandidate],
        hitSlot: SearchHitSlot?,
        status: SnippetStatus,
        isQueuedOffline: Bool,
        createdAt: Date,
        hasOriginal: Bool = false,
        messageAnchor: MessageAnchor? = nil,
        metadataTitle: String? = nil,
        color: SnippetColor? = nil,
        role: SnippetRole? = nil,
        links: [SnippetLink] = [],
        resolvedLinks: [ResolvedSnippetLink] = [],
        supersededBy: ResolvedSnippetLink? = nil
    ) {
        self.id = id
        self.source = source
        self.sourcePlatform = sourcePlatform
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.sourceLocator = sourceLocator
        self.sessionKey = sessionKey
        self.sessionTopic = sessionTopic
        self.contextSummary = contextSummary
        self.keywords = keywords
        self.title = title
        self.metadataTitle = metadataTitle
        self.precedingPromptEyebrow = precedingPromptEyebrow
        self.verbatimMarkdown = verbatimMarkdown
        self.codePreviewLines = codePreviewLines
        self.isCodeDominant = isCodeDominant
        self.places = places
        self.customTags = customTags
        self.color = color
        self.role = role
        self.links = links
        self.resolvedLinks = resolvedLinks
        self.supersededBy = supersededBy
        self.suggestedPlaces = suggestedPlaces
        self.hitSlot = hitSlot
        self.status = status
        self.isQueuedOffline = isQueuedOffline
        self.hasOriginal = hasOriginal
        self.createdAt = createdAt
        self.messageAnchor = messageAnchor.flatMap { $0.isEmpty ? nil : $0 }
    }
}

public struct LibrarySessionBundle: Identifiable, Equatable, Sendable {
    public var id: SessionGroupKey { key }
    public let key: SessionGroupKey
    public let source: CaptureSourceKind?
    public let sourcePlatform: String
    public let sessionTitle: String
    public let sessionOpening: String?
    public let places: [PlaceRef]
    public let clips: [LibraryClipItem]
    public let latestClipAt: Date

    public init(
        key: SessionGroupKey,
        source: CaptureSourceKind?,
        sourcePlatform: String,
        sessionTitle: String,
        sessionOpening: String?,
        places: [PlaceRef],
        clips: [LibraryClipItem],
        latestClipAt: Date
    ) {
        self.key = key
        self.source = source
        self.sourcePlatform = sourcePlatform
        self.sessionTitle = sessionTitle
        self.sessionOpening = sessionOpening
        self.places = places
        self.clips = clips
        self.latestClipAt = latestClipAt
    }
}

public struct TriageProgressSnapshot: Equatable, Sendable {
    public let remainingUnplacedCount: Int
    public let triagedInSessionCount: Int

    public init(remainingUnplacedCount: Int, triagedInSessionCount: Int) {
        self.remainingUnplacedCount = remainingUnplacedCount
        self.triagedInSessionCount = triagedInSessionCount
    }
}

public struct LibraryBenchLink: Identifiable, Equatable, Hashable, Sendable {
    public var id: String {
        "\(sourceID):\(kind.rawValue):\(targetID)"
    }

    public let sourceID: String
    public let targetID: String
    public let kind: SnippetLinkKind
    public let rationale: String?

    public init(sourceID: String, targetID: String, kind: SnippetLinkKind, rationale: String? = nil) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.kind = kind
        self.rationale = rationale
    }
}

public struct LibraryCompareBenchProjection: Equatable, Sendable {
    public static let empty = LibraryCompareBenchProjection(items: [], internalLinks: [], sharedPlaces: [])

    public let items: [LibraryClipItem]
    public let internalLinks: [LibraryBenchLink]
    public let sharedPlaces: [PlaceRef]

    public var isActive: Bool {
        items.count >= 2
    }

    public init(
        items: [LibraryClipItem],
        internalLinks: [LibraryBenchLink] = [],
        sharedPlaces: [PlaceRef]? = nil
    ) {
        self.items = items
        self.internalLinks = internalLinks
        self.sharedPlaces = sharedPlaces ?? Self.computeSharedPlaces(for: items)
    }

    public static func computeSharedPlaces(for items: [LibraryClipItem]) -> [PlaceRef] {
        guard let first = items.first, !first.places.isEmpty else { return [] }
        var common = Set(first.places)
        for item in items.dropFirst() {
            common.formIntersection(item.places)
            if common.isEmpty { return [] }
        }
        var seen: Set<PlaceRef> = []
        return first.places.filter { common.contains($0) && seen.insert($0).inserted }
    }
}

public struct LibraryWorkspaceProjection: Equatable, Sendable {
    public let visibleItems: [LibraryClipItem]
    public let sessionBundles: [LibrarySessionBundle]
    public let inspectedItem: LibraryClipItem?
    public let inspectedDetailState: CardDetailLoadState
    public let relatedPlaceItems: [LibraryClipItem]
    public let tensions: [KnowledgeTension]
    public let highSeverityTensionCount: Int
    public let triageProgress: TriageProgressSnapshot
    public let scopeCounts: [LibraryScope: Int]
    public let compareBench: LibraryCompareBenchProjection

    public init(
        visibleItems: [LibraryClipItem],
        sessionBundles: [LibrarySessionBundle],
        inspectedItem: LibraryClipItem?,
        inspectedDetailState: CardDetailLoadState,
        relatedPlaceItems: [LibraryClipItem],
        tensions: [KnowledgeTension] = [],
        highSeverityTensionCount: Int = 0,
        triageProgress: TriageProgressSnapshot,
        scopeCounts: [LibraryScope: Int],
        compareBench: LibraryCompareBenchProjection = .empty
    ) {
        self.visibleItems = visibleItems
        self.sessionBundles = sessionBundles
        self.inspectedItem = inspectedItem
        self.inspectedDetailState = inspectedDetailState
        self.relatedPlaceItems = relatedPlaceItems
        self.tensions = tensions
        self.highSeverityTensionCount = highSeverityTensionCount
        self.triageProgress = triageProgress
        self.scopeCounts = scopeCounts
        self.compareBench = compareBench
    }
}

public enum LibraryUserIntent: Equatable, Sendable {
    case selectScope(LibraryScope)
    case setLayoutMode(LibraryLayoutMode)
    case focusClip(String?)
    case stepFocus(delta: Int)
    case toggleChecked(String)
    case clearChecked
    case acceptSuggestedPlaces(clipID: String, refs: [PlaceRef], advanceFocus: Bool)
    case openPlacePicker(clipIDs: [String])
    case removePlace(clipID: String, ref: PlaceRef)
    case addLink(sourceID: String, targetID: String, kind: SnippetLinkKind, rationale: String?)
    case removeLink(sourceID: String, targetID: String, kind: SnippetLinkKind)
    case openCompareBench([String])
    case closeCompareBench
    case addToCompareBench(String)
    case removeFromCompareBench(String)
    case createSynthesisClip(title: String?, text: String, role: SnippetRole, sourceClipIDs: [String])
    case archiveClips([String])
    case unarchiveClips([String])
    case requestDelete([String], immediate: Bool)
    case appendNote(clipID: String, text: String)
    case updateMetadata(clipID: String, patch: SnippetMetadataPatch)
    case triggerSourceAction(LibraryClipItem)
    case exportOriginal(clipID: String)
    case stageAndOpenHandoff(clipIDs: [String])
}
