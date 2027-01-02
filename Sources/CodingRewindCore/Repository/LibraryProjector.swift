// SPDX-License-Identifier: MIT

import Foundation

public struct ParsedLibraryQuery: Equatable, Sendable {
    public var sourceFilter: CaptureSourceKind?
    public var rawSourceFilter: String?
    public var placeFilter: String?
    public var statusFilter: SnippetStatus?
    public var hasInvalidStatusFilter: Bool = false
    public var roleFilter: SnippetRole?
    public var hasInvalidRoleFilter: Bool = false
    public var tensionFilter: KnowledgeTensionKind?
    public var hasInvalidTensionFilter: Bool = false
    public var hasLinksOnly: Bool = false
    public var isUnplacedOnly: Bool = false
    public var isArchivedOnly: Bool = false
    public var isCodeOnly: Bool = false
    public var freeTextTerms: [String] = []

    public init() {}
}

public enum LibraryProjector {
    private struct RawClipEntry {
        var id: String
        var status: SnippetStatus
        var sourcePlatform: String
        var title: String?
        var sessionTopic: String?
        var contextSummary: String?
        var keywords: [String]
        var places: [PlaceRef]
        var customTags: [String]
        var color: SnippetColor?
        var role: SnippetRole?
        var links: [SnippetLink]
        var sourceTitle: String
        var sourceURL: String?
        var verbatimMarkdown: String
        var hasOriginal: Bool
        var createdAt: Date
        var isQueuedOffline: Bool
        var isInHotCards: Bool
        var recordContext: CaptureContext?
        var recordNotes: [SnippetNote]
        var messageAnchor: MessageAnchor?
    }

    public static func parseQuery(_ raw: String) -> ParsedLibraryQuery {
        var parsed = ParsedLibraryQuery()
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        for token in tokens {
            let lowered = token.lowercased()
            if lowered.hasPrefix("source:") {
                let value = String(lowered.dropFirst("source:".count))
                if value.isEmpty {
                    parsed.freeTextTerms.append(lowered)
                } else {
                    parsed.rawSourceFilter = value
                    parsed.sourceFilter = CaptureSourceKind(sourcePlatform: value)
                }
            } else if lowered.hasPrefix("place:") {
                let value = String(lowered.dropFirst("place:".count))
                if value.isEmpty {
                    parsed.freeTextTerms.append(lowered)
                } else {
                    parsed.placeFilter = value
                }
            } else if lowered.hasPrefix("status:") {
                let value = String(lowered.dropFirst("status:".count))
                switch value {
                case "ready":
                    parsed.statusFilter = .ready
                case "pending":
                    parsed.statusFilter = .pending
                case "synthesized", "archived":
                    parsed.statusFilter = .synthesized
                case "":
                    parsed.freeTextTerms.append(lowered)
                default:
                    parsed.hasInvalidStatusFilter = true
                }
            } else if lowered.hasPrefix("role:") {
                let value = String(lowered.dropFirst("role:".count))
                if value.isEmpty {
                    parsed.freeTextTerms.append(lowered)
                } else if let role = SnippetRole(rawValue: value) {
                    parsed.roleFilter = role
                } else {
                    parsed.hasInvalidRoleFilter = true
                }
            } else if lowered.hasPrefix("tension:") {
                let value = String(lowered.dropFirst("tension:".count))
                switch value {
                case "contradiction", "contradicted", "conflict":
                    parsed.tensionFilter = .contradiction
                case "answered", "answered_open_question":
                    parsed.tensionFilter = .answeredOpenQuestion
                case "open", "open_question", "question":
                    parsed.tensionFilter = .openQuestion
                case "unsupported", "unsupported_claim":
                    parsed.tensionFilter = .unsupportedClaim
                case "superseded", "superseded_active":
                    parsed.tensionFilter = .supersededActive
                case "expiring", "expiring_hot":
                    parsed.tensionFilter = .expiringHot
                case "":
                    parsed.freeTextTerms.append(lowered)
                default:
                    parsed.hasInvalidTensionFilter = true
                }
            } else if lowered == "has:links" || lowered == "is:linked" {
                parsed.hasLinksOnly = true
            } else if lowered == "is:unplaced" {
                parsed.isUnplacedOnly = true
            } else if lowered == "is:archived" {
                parsed.isArchivedOnly = true
            } else if lowered == "is:code" {
                parsed.isCodeOnly = true
            } else {
                parsed.freeTextTerms.append(lowered)
            }
        }
        return parsed
    }

    public static func project(
        hotCards: [RewindCard],
        libraryRecords: [SnippetRecord],
        activePlaces: [PlaceRecord],
        cachedDetails: [String: CardDetail] = [:],
        detailStates: [String: CardDetailLoadState] = [:],
        scope: LibraryScope = .all,
        searchText: String = "",
        focusedClipID: String? = nil,
        triagedInSessionCount: Int = 0,
        archivedClipIDs: Set<String> = [],
        compareBenchClipIDs: [String] = [],
        now: Date = Date()
    ) -> LibraryWorkspaceProjection {
        let base = buildBase(hotCards: hotCards, libraryRecords: libraryRecords, activePlaces: activePlaces,
                             cachedDetails: cachedDetails, archivedClipIDs: archivedClipIDs, now: now)
        let scoped = filter(base, scope: scope, searchText: searchText)
        return compose(base, scoped, cachedDetails: cachedDetails, detailStates: detailStates,
                       focusedClipID: focusedClipID, triagedInSessionCount: triagedInSessionCount,
                       compareBenchClipIDs: compareBenchClipIDs)
    }

    struct Corpus {
        let now: Date
        let allItems: [LibraryClipItem]
        let itemsByID: [String: LibraryClipItem]
        let searchMetadata: [String: String]
        var graphAnalysis: KnowledgeGraphAnalysis
        let highSeverityTensionCount: Int
        let hotEntryIDs: Set<String>
        var tensionKindsByClipID: [String: Set<KnowledgeTensionKind>]
        var tensionClipIDSet: Set<String>
        var tensionRankByID: [String: Int]
        var scopeCounts: [LibraryScope: Int]
        let remainingUnplacedCount: Int
        let activePlaceByRef: [PlaceRef: PlaceRecord]
        let effectiveContextsByID: [String: CaptureContext]
        var effectiveNotesByID: [String: [SnippetNote]]

        // A first note can only resolve these two single-clip tensions. Preserve
        // the detector's order, including a clip still involved in another group.
        mutating func resolveNotedTensions(_ ids: Set<String>) {
            guard !ids.isEmpty else { return }
            let remaining = graphAnalysis.tensions.filter {
                !ids.contains($0.primaryClipID) || ($0.kind != .openQuestion && $0.kind != .expiringHot)
            }
            graphAnalysis = KnowledgeGraphAnalysis(outgoingByID: graphAnalysis.outgoingByID,
                incomingByID: graphAnalysis.incomingByID, tensions: remaining)
            scopeCounts[.tensions] = remaining.count
            for id in ids {
                tensionKindsByClipID[id]?.subtract([.openQuestion, .expiringHot])
                if tensionKindsByClipID[id]?.isEmpty == true {
                    tensionKindsByClipID[id] = nil
                    tensionClipIDSet.remove(id)
                }
            }
            tensionRankByID = LibraryProjector.tensionRanks(remaining)
        }
    }

    private static func tensionRanks(_ tensions: [KnowledgeTension]) -> [String: Int] {
        var ranks: [String: Int] = [:]
        for tension in tensions {
            for id in tension.involvedClipIDs where ranks[id] == nil { ranks[id] = ranks.count }
        }
        return ranks
    }

    struct Scoped {
        let visibleItems: [LibraryClipItem]
        let visibleItemByID: [String: LibraryClipItem]
        let sessionBundles: [LibrarySessionBundle]
        var visibleTensions: [KnowledgeTension]
    }

    static func buildBase(hotCards: [RewindCard], libraryRecords: [SnippetRecord], activePlaces: [PlaceRecord],
                          cachedDetails: [String: CardDetail], archivedClipIDs: Set<String>, now: Date) -> Corpus {
        let onlyActivePlaces = activePlaces.filter { !$0.archived }.sorted { $0.ref < $1.ref }
        let activePlaceByRef = Dictionary(uniqueKeysWithValues: onlyActivePlaces.map { ($0.ref, $0) })

        let mergedEntries = mergeEntries(
            hotCards: hotCards,
            libraryRecords: libraryRecords,
            archivedClipIDs: archivedClipIDs
        )

        var baseItems: [LibraryClipItem] = []
        baseItems.reserveCapacity(mergedEntries.count)
        var effectiveContextsByID: [String: CaptureContext] = [:]
        var effectiveNotesByID: [String: [SnippetNote]] = [:]

        for entry in mergedEntries {
            let cached = cachedDetails[entry.id]
            let context = cached?.context ?? entry.recordContext
            if let context {
                effectiveContextsByID[entry.id] = context
            }
            let notes = SnippetNote.merged((cached?.notes ?? []) + entry.recordNotes)
            if !notes.isEmpty {
                effectiveNotesByID[entry.id] = notes
            }
            let item = makeBaseClipItem(from: entry, context: context)
            baseItems.append(item)
        }

        baseItems.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }

        var sessionPlacesByKey: [SessionGroupKey: [PlaceRef]] = [:]
        for item in baseItems where !item.sessionKey.isSyntheticFallback && !item.places.isEmpty {
            var existing = sessionPlacesByKey[item.sessionKey] ?? []
            for ref in item.places where activePlaceByRef[ref] != nil && !existing.contains(ref) {
                existing.append(ref)
            }
            sessionPlacesByKey[item.sessionKey] = existing
        }

        let graphNodes = baseItems.map { item in
            KnowledgeNodeSnapshot(
                id: item.id,
                title: item.title,
                status: item.status,
                role: item.role,
                links: item.links,
                places: item.places,
                noteCount: effectiveNotesByID[item.id]?.count ?? 0,
                createdAt: item.createdAt
            )
        }
        let graphAnalysis = KnowledgeTensionDetector.analyze(nodes: graphNodes, now: now)
        let tensionKindsByClipID: [String: Set<KnowledgeTensionKind>] = {
            var map: [String: Set<KnowledgeTensionKind>] = [:]
            for tension in graphAnalysis.tensions {
                for clipID in tension.involvedClipIDs {
                    map[clipID, default: []].insert(tension.kind)
                }
            }
            return map
        }()
        let tensionRankByID = tensionRanks(graphAnalysis.tensions)
        let tensionClipIDSet = Set(tensionRankByID.keys)

        let vocabulary = onlyActivePlaces.map(PlaceVocabulary.init)
        let allItems = baseItems.map { item -> LibraryClipItem in
            let suggestions: [SuggestedPlaceCandidate]
            if item.places.isEmpty && item.status != .synthesized {
                suggestions = suggestPlaces(
                    for: item,
                    sessionPlaces: sessionPlacesByKey[item.sessionKey] ?? [],
                    activePlaces: vocabulary,
                    activePlaceByRef: activePlaceByRef
                )
            } else {
                suggestions = []
            }
            return withProjectionDetails(
                item,
                suggestedPlaces: suggestions,
                resolvedLinks: graphAnalysis.resolvedLinks(for: item.id),
                supersededBy: graphAnalysis.supersedingLink(for: item.id)
            )
        }

        let hotEntryIDs = Set(mergedEntries.filter(\.isInHotCards).map(\.id))
        let scopeCounts = computeScopeCounts(
            items: allItems,
            hotEntryIDs: hotEntryIDs,
            tensionCount: graphAnalysis.tensions.count,
            activePlaces: onlyActivePlaces,
            now: now
        )
        let remainingUnplacedCount = scopeCounts[.unplacedInbox] ?? 0

        // Tokens cannot contain whitespace. Joining just the metadata once preserves
        // cross-field matches without rebuilding haystacks for every typed prefix.
        var metadata: [String: String] = [:]
        metadata.reserveCapacity(allItems.count)
        for item in allItems {
            var fields = [item.title, item.sessionTopic ?? "", item.contextSummary ?? "", item.sourceTitle, item.sourcePlatform]
            fields += item.keywords
            fields += item.customTags
            for ref in item.places {
                fields += [ref.tag, ref.slug.rawValue]
                if let place = activePlaceByRef[ref] {
                    fields.append(place.title)
                    fields += place.aliases
                }
            }
            metadata[item.id] = fields.joined(separator: "\n").lowercased()
        }
        return Corpus(now: now, allItems: allItems, itemsByID: Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) }),
                      searchMetadata: metadata, graphAnalysis: graphAnalysis, highSeverityTensionCount: graphAnalysis.tensions.count { $0.severity == .high },
                      hotEntryIDs: hotEntryIDs, tensionKindsByClipID: tensionKindsByClipID, tensionClipIDSet: tensionClipIDSet,
                      tensionRankByID: tensionRankByID, scopeCounts: scopeCounts, remainingUnplacedCount: remainingUnplacedCount,
                      activePlaceByRef: activePlaceByRef, effectiveContextsByID: effectiveContextsByID,
                      effectiveNotesByID: effectiveNotesByID)
    }

    static func filter(_ base: Corpus, scope: LibraryScope, searchText: String) -> Scoped {
        var scopedItems = base.allItems.filter { item in
            matchesScope(
                item,
                scope: scope,
                hotEntryIDs: base.hotEntryIDs,
                tensionClipIDs: base.tensionClipIDSet,
                now: base.now
            )
        }
        if scope == .tensions {
            scopedItems.sort { lhs, rhs in
                let lhsRank = base.tensionRankByID[lhs.id] ?? Int.max
                let rhsRank = base.tensionRankByID[rhs.id] ?? Int.max
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return lhs.createdAt > rhs.createdAt
            }
        }

        let parsedQuery = parseQuery(searchText)
        let visibleItems: [LibraryClipItem]
        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            visibleItems = scopedItems
        } else {
            visibleItems = scopedItems.compactMap { item in
                matchSearch(
                    item: item,
                    query: parsedQuery,
                    context: base.effectiveContextsByID[item.id],
                    notes: base.effectiveNotesByID[item.id] ?? [],
                    tensionKinds: base.tensionKindsByClipID[item.id] ?? [],
                    metadata: base.searchMetadata[item.id] ?? ""
                )
            }
        }

        let sessionBundles = buildSessionBundles(
            from: visibleItems,
            contextsByID: base.effectiveContextsByID
        )

        let byID = Dictionary(uniqueKeysWithValues: visibleItems.map { ($0.id, $0) })
        let visibleTensions: [KnowledgeTension]
        if scope == .tensions && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            visibleTensions = base.graphAnalysis.tensions.filter { tension in
                tension.involvedClipIDs.contains(where: { byID[$0] != nil })
            }
        } else {
            visibleTensions = base.graphAnalysis.tensions
        }
        return Scoped(visibleItems: visibleItems, visibleItemByID: byID, sessionBundles: sessionBundles,
                      visibleTensions: visibleTensions)
    }

    static func compose(_ base: Corpus, _ scoped: Scoped, cachedDetails: [String: CardDetail],
                        detailStates: [String: CardDetailLoadState], focusedClipID: String?,
                        triagedInSessionCount: Int, compareBenchClipIDs: [String]) -> LibraryWorkspaceProjection {
        let compareBench = buildCompareBench(from: base.itemsByID, requestedIDs: compareBenchClipIDs)

        let inspectedItem: LibraryClipItem?
        if let focusedClipID, let matched = scoped.visibleItemByID[focusedClipID] {
            inspectedItem = matched
        } else if compareBench.isActive,
                  let focusedClipID,
                  let matched = base.itemsByID[focusedClipID] {
            inspectedItem = matched
        } else {
            inspectedItem = scoped.visibleItems.first
        }

        let inspectedDetailState: CardDetailLoadState
        if let inspectedItem {
            if let explicit = detailStates[inspectedItem.id] {
                inspectedDetailState = explicit
            } else if let cached = cachedDetails[inspectedItem.id] {
                inspectedDetailState = .loaded(cached)
            } else if base.effectiveContextsByID[inspectedItem.id] != nil || !(base.effectiveNotesByID[inspectedItem.id] ?? []).isEmpty {
                inspectedDetailState = .loaded(
                    CardDetail(
                        context: base.effectiveContextsByID[inspectedItem.id],
                        notes: base.effectiveNotesByID[inspectedItem.id] ?? [],
                        isCompleteFromServer: false
                    )
                )
            } else {
                inspectedDetailState = .idle
            }
        } else {
            inspectedDetailState = .idle
        }

        let relatedPlaceItems: [LibraryClipItem]
        if let inspectedItem {
            let targetRefs = Set(
                !inspectedItem.places.isEmpty
                    ? inspectedItem.places
                    : inspectedItem.suggestedPlaces.map(\.place.ref)
            )
            if targetRefs.isEmpty {
                relatedPlaceItems = []
            } else {
                var related: [LibraryClipItem] = []
                for candidate in base.allItems where candidate.id != inspectedItem.id {
                    if candidate.places.contains(where: targetRefs.contains) {
                        related.append(candidate)
                        if related.count == 4 { break }
                    }
                }
                relatedPlaceItems = related
            }
        } else {
            relatedPlaceItems = []
        }

        return LibraryWorkspaceProjection(
            visibleItems: scoped.visibleItems,
            sessionBundles: scoped.sessionBundles,
            inspectedItem: inspectedItem,
            inspectedDetailState: inspectedDetailState,
            relatedPlaceItems: relatedPlaceItems,
            tensions: scoped.visibleTensions,
            highSeverityTensionCount: base.highSeverityTensionCount,
            triageProgress: TriageProgressSnapshot(
                remainingUnplacedCount: base.remainingUnplacedCount,
                triagedInSessionCount: triagedInSessionCount
            ),
            scopeCounts: base.scopeCounts,
            compareBench: compareBench
        )
    }

    private static func buildCompareBench(
        from itemsByID: [String: LibraryClipItem],
        requestedIDs: [String]
    ) -> LibraryCompareBenchProjection {
        guard !requestedIDs.isEmpty else { return .empty }
        var seen: Set<String> = []
        var benchItems: [LibraryClipItem] = []
        for id in requestedIDs {
            guard seen.insert(id).inserted, let item = itemsByID[id] else { continue }
            benchItems.append(item)
            if benchItems.count == 4 { break }
        }
        guard benchItems.count >= 2 else { return .empty }

        let benchOrder = Dictionary(uniqueKeysWithValues: benchItems.enumerated().map { ($1.id, $0) })
        let kindOrder = Dictionary(uniqueKeysWithValues: SnippetLinkKind.allCases.enumerated().map { ($1, $0) })
        var seenLinkIDs: Set<String> = []
        var internalLinks: [LibraryBenchLink] = []
        for item in benchItems {
            for link in item.links where link.targetID != item.id && benchOrder[link.targetID] != nil {
                let candidate = LibraryBenchLink(
                    sourceID: item.id,
                    targetID: link.targetID,
                    kind: link.kind,
                    rationale: link.rationale
                )
                if seenLinkIDs.insert(candidate.id).inserted {
                    internalLinks.append(candidate)
                }
            }
        }
        internalLinks.sort { lhs, rhs in
            let lhsSource = benchOrder[lhs.sourceID] ?? Int.max
            let rhsSource = benchOrder[rhs.sourceID] ?? Int.max
            if lhsSource != rhsSource { return lhsSource < rhsSource }
            let lhsKind = kindOrder[lhs.kind] ?? Int.max
            let rhsKind = kindOrder[rhs.kind] ?? Int.max
            if lhsKind != rhsKind { return lhsKind < rhsKind }
            let lhsTarget = benchOrder[lhs.targetID] ?? Int.max
            let rhsTarget = benchOrder[rhs.targetID] ?? Int.max
            if lhsTarget != rhsTarget { return lhsTarget < rhsTarget }
            return lhs.id < rhs.id
        }
        let sharedPlaces = LibraryCompareBenchProjection.computeSharedPlaces(for: benchItems)
        return LibraryCompareBenchProjection(
            items: benchItems,
            internalLinks: internalLinks,
            sharedPlaces: sharedPlaces
        )
    }

    package static func synthesizeRewindCard(from record: SnippetRecord) -> RewindCard {
        RewindCard(
            from: record,
            rawContent: "",
            status: record.status == .pending ? .pending : .ready,
            isOfflinePending: record.dataOrigin == .offlinePending,
            messageAnchor: record.messageAnchor ?? record.conversationContext?.messageAnchor
        )
    }

    private static func mergeEntries(
        hotCards: [RewindCard],
        libraryRecords: [SnippetRecord],
        archivedClipIDs: Set<String>
    ) -> [RawClipEntry] {
        var entriesByID: [String: RawClipEntry] = [:]

        for record in libraryRecords {
            entriesByID[record.id] = entry(from: record)
        }

        for card in hotCards {
            if var existing = entriesByID[card.id] {
                existing.isInHotCards = true
                if card.isOfflinePending {
                    existing.isQueuedOffline = true
                    if existing.status != .synthesized || !archivedClipIDs.contains(card.id) {
                        existing.status = card.status == .ready ? .ready : .pending
                    }
                    existing.title = card.title ?? existing.title
                    existing.sessionTopic = card.sessionTopic ?? existing.sessionTopic
                    existing.contextSummary = card.contextSummary ?? existing.contextSummary
                    if !card.keywords.isEmpty { existing.keywords = card.keywords }
                    existing.places = card.places
                    existing.color = card.color
                    existing.role = card.role
                    existing.links = card.links
                    existing.customTags = card.customTags
                    existing.messageAnchor = card.messageAnchor ?? existing.messageAnchor
                }
                entriesByID[card.id] = existing
            } else {
                entriesByID[card.id] = RawClipEntry(
                    id: card.id,
                    status: card.status == .ready ? .ready : .pending,
                    sourcePlatform: card.sourcePlatform,
                    title: card.title,
                    sessionTopic: card.sessionTopic,
                    contextSummary: card.contextSummary,
                    keywords: card.keywords,
                    places: card.places,
                    customTags: card.customTags,
                    color: card.color,
                    role: card.role,
                    links: card.links,
                    sourceTitle: card.sourceTitle,
                    sourceURL: card.sourceURL,
                    verbatimMarkdown: card.verbatimText,
                    hasOriginal: card.hasOriginal,
                    createdAt: card.createdAt,
                    isQueuedOffline: card.isOfflinePending,
                    isInHotCards: true,
                    recordContext: nil,
                    recordNotes: [],
                    messageAnchor: card.messageAnchor
                )
            }
        }

        return Array(entriesByID.values)
    }

    private static func entry(from record: SnippetRecord) -> RawClipEntry {
        RawClipEntry(
            id: record.id,
            status: record.status,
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
            sourceTitle: record.sourceTitle,
            sourceURL: record.sourceURL,
            verbatimMarkdown: record.verbatimText,
            hasOriginal: record.hasOriginal,
            createdAt: record.createdAt,
            isQueuedOffline: record.dataOrigin == .offlinePending,
            isInHotCards: false,
            recordContext: record.conversationContext,
            recordNotes: record.notes,
            messageAnchor: record.messageAnchor ?? record.conversationContext?.messageAnchor
        )
    }

    private static func makeBaseClipItem(from entry: RawClipEntry, context: CaptureContext?) -> LibraryClipItem {
        let locator = SourceLocator.parse(sourceURL: entry.sourceURL)
        let sessionKey = deriveSessionGroupKey(
            sourcePlatform: entry.sourcePlatform,
            sourceTitle: entry.sourceTitle,
            createdAt: entry.createdAt,
            locator: locator,
            context: context
        )
        let normalizedMetadataTitle: String?
        let resolvedTitle: String
        if let rawTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            normalizedMetadataTitle = rawTitle
            resolvedTitle = rawTitle
        } else {
            normalizedMetadataTitle = nil
            resolvedTitle = collapseSingleLine(entry.verbatimMarkdown, maxChars: 80) ?? entry.sourceTitle
        }
        let eyebrow = collapseSingleLine(context?.prompt, maxChars: 100)
            ?? collapseSingleLine(entry.contextSummary, maxChars: 100)
            ?? collapseSingleLine(entry.sessionTopic, maxChars: 100)
        let (codePreviewLines, isCodeDominant) = extractCodePreview(from: entry.verbatimMarkdown)

        return LibraryClipItem(
            id: entry.id,
            source: CaptureSourceKind(sourcePlatform: entry.sourcePlatform),
            sourcePlatform: entry.sourcePlatform,
            sourceTitle: entry.sourceTitle,
            sourceURL: entry.sourceURL,
            sourceLocator: locator,
            sessionKey: sessionKey,
            sessionTopic: entry.sessionTopic,
            contextSummary: entry.contextSummary,
            keywords: entry.keywords,
            title: resolvedTitle,
            precedingPromptEyebrow: eyebrow,
            verbatimMarkdown: entry.verbatimMarkdown,
            codePreviewLines: codePreviewLines,
            isCodeDominant: isCodeDominant,
            places: entry.places,
            customTags: entry.customTags,
            suggestedPlaces: [],
            hitSlot: nil,
            status: entry.status,
            isQueuedOffline: entry.isQueuedOffline,
            createdAt: entry.createdAt,
            hasOriginal: entry.hasOriginal,
            messageAnchor: entry.messageAnchor ?? context?.messageAnchor,
            metadataTitle: normalizedMetadataTitle,
            color: entry.color,
            role: entry.role,
            links: entry.links
        )
    }

    private static func deriveSessionGroupKey(
        sourcePlatform: String,
        sourceTitle: String,
        createdAt: Date,
        locator: SourceLocator?,
        context: CaptureContext?
    ) -> SessionGroupKey {
        if let locator {
            switch locator {
            case .antigravitySession(let id):
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmed.isEmpty {
                    return SessionGroupKey(rawValue: "sid:\(trimmed)", isSyntheticFallback: false)
                }
            case .dshSession(let id):
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmed.isEmpty {
                    return SessionGroupKey(rawValue: "sid:\(trimmed)", isSyntheticFallback: false)
                }
            case .web(let url, let extractedSessionID):
                if let sid = extractedSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                    return SessionGroupKey(rawValue: "sid:\(sid.lowercased())", isSyntheticFallback: false)
                }
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let host = (components?.host ?? url.host ?? "").lowercased()
                var path = components?.path ?? url.path
                while path.count > 1 && path.hasSuffix("/") {
                    path.removeLast()
                }
                if path.contains("/app/") || path.contains("/c/") {
                    return SessionGroupKey(rawValue: "web:\(host)\(path)", isSyntheticFallback: false)
                }
            }
        }
        if let sid = context?.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return SessionGroupKey(rawValue: "sid:\(sid.lowercased())", isSyntheticFallback: false)
        }
        let dayBucket = utcDayBucket(createdAt)
        return SessionGroupKey(
            rawValue: "fallback:\(sourcePlatform):\(sourceTitle):\(dayBucket)",
            isSyntheticFallback: true
        )
    }

    private static func utcDayBucket(_ date: Date) -> String {
        String(Int64(floor(date.timeIntervalSince1970 / 86_400)))
    }

    private static func collapseSingleLine(_ raw: String?, maxChars: Int) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > maxChars else { return collapsed }
        let prefix = String(collapsed.prefix(max(1, maxChars - 1))).trimmingCharacters(in: .whitespaces)
        return "\(prefix)…"
    }

    private static func extractCodePreview(from verbatimMarkdown: String) -> (String, Bool) {
        var rest = verbatimMarkdown[...]
        var lines: [Substring] = []
        var codeLines = 0
        var fenced = false
        var code: [Substring] = []
        while !rest.isEmpty {
            let end = rest.firstIndex { $0 == "\n" || $0 == "\r" || $0 == "\r\n" } ?? rest.endIndex
            let line = rest[..<end]
            rest = rest[end...].dropFirst()
            let trimmed = line.drop(while: \.isWhitespace)
            if trimmed.hasPrefix("```") {
                if fenced { break }
                fenced = true
                continue
            }
            guard !trimmed.isEmpty else { continue }
            if fenced {
                code.append(line)
                if code.count == 5 { break }
                continue
            }
            lines.append(line)
            if line.hasPrefix("  ") || line.hasPrefix("\t") ||
                codePrefixes.contains(where: { trimmed.hasPrefix($0) }) { codeLines += 1 }
            if lines.count == (codeLines >= 2 ? 5 : 4) { break }
        }
        if !code.isEmpty { return (code.joined(separator: "\n"), true) }
        if codeLines >= 2 { return (lines.joined(separator: "\n"), true) }
        return (lines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n"), false)
    }

    private static let codePrefixes = ["func ", "struct ", "class ", "let ", "const ", "def ", "import ", "return "]

    private struct PlaceVocabulary {
        let place: PlaceRecord
        let needles: [String]
        let fields: [String]

        init(_ place: PlaceRecord) {
            self.place = place
            fields = place.lowercasedSearchFields
            needles = ([place.title, place.ref.slug.rawValue] + place.aliases)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        }
    }

    private static func suggestPlaces(
        for item: LibraryClipItem,
        sessionPlaces: [PlaceRef],
        activePlaces: [PlaceVocabulary],
        activePlaceByRef: [PlaceRef: PlaceRecord]
    ) -> [SuggestedPlaceCandidate] {
        var candidates: [SuggestedPlaceCandidate] = []
        var seenRefs: Set<PlaceRef> = []

        for ref in sessionPlaces {
            guard let place = activePlaceByRef[ref], seenRefs.insert(ref).inserted else { continue }
            candidates.append(SuggestedPlaceCandidate(place: place, reason: .sameSessionInherited))
            if candidates.count == 2 {
                return candidates
            }
        }

        let haystack = [
            item.title,
            item.sessionTopic ?? "",
            item.contextSummary ?? "",
            item.keywords.joined(separator: " "),
            item.sourceTitle,
            item.verbatimMarkdown
        ].joined(separator: "\n").lowercased()

        let keywordTokens = (item.keywords + [item.title, item.sessionTopic ?? ""])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }.map { $0.lowercased() }

        for entry in activePlaces {
            let place = entry.place
            guard !seenRefs.contains(place.ref) else { continue }
            // Only prefix and substring ranks qualify. Subsequence scoring cannot add a match.
            if entry.needles.contains(where: { haystack.contains($0) }) ||
                keywordTokens.contains(where: { token in entry.fields.contains { $0.contains(token) } }) {
                seenRefs.insert(place.ref)
                candidates.append(SuggestedPlaceCandidate(place: place, reason: .keywordAlias))
                if candidates.count == 2 {
                    break
                }
            }
        }

        return candidates
    }

    private static func withProjectionDetails(
        _ item: LibraryClipItem,
        suggestedPlaces: [SuggestedPlaceCandidate],
        resolvedLinks: [ResolvedSnippetLink]? = nil,
        supersededBy: ResolvedSnippetLink? = nil,
        hitSlot: SearchHitSlot? = nil
    ) -> LibraryClipItem {
        LibraryClipItem(
            id: item.id,
            source: item.source,
            sourcePlatform: item.sourcePlatform,
            sourceTitle: item.sourceTitle,
            sourceURL: item.sourceURL,
            sourceLocator: item.sourceLocator,
            sessionKey: item.sessionKey,
            sessionTopic: item.sessionTopic,
            contextSummary: item.contextSummary,
            keywords: item.keywords,
            title: item.title,
            precedingPromptEyebrow: item.precedingPromptEyebrow,
            verbatimMarkdown: item.verbatimMarkdown,
            codePreviewLines: item.codePreviewLines,
            isCodeDominant: item.isCodeDominant,
            places: item.places,
            customTags: item.customTags,
            suggestedPlaces: suggestedPlaces,
            hitSlot: hitSlot ?? item.hitSlot,
            status: item.status,
            isQueuedOffline: item.isQueuedOffline,
            createdAt: item.createdAt,
            hasOriginal: item.hasOriginal,
            messageAnchor: item.messageAnchor,
            metadataTitle: item.metadataTitle,
            color: item.color,
            role: item.role,
            links: item.links,
            resolvedLinks: resolvedLinks ?? item.resolvedLinks,
            supersededBy: supersededBy ?? item.supersededBy
        )
    }

    private static func computeScopeCounts(
        items: [LibraryClipItem],
        hotEntryIDs: Set<String>,
        tensionCount: Int,
        activePlaces: [PlaceRecord],
        now: Date
    ) -> [LibraryScope: Int] {
        var counts: [LibraryScope: Int] = [
            .all: 0,
            .unplacedInbox: 0,
            .tensions: tensionCount,
            .hot72Hours: 0,
            .archived: 0
        ]
        for kind in CaptureSourceKind.allCases {
            counts[.source(kind)] = 0
        }
        for place in activePlaces {
            counts[.place(place.ref)] = 0
        }

        for item in items {
            if item.status == .synthesized {
                counts[.archived, default: 0] += 1
            } else {
                counts[.all, default: 0] += 1
                if item.places.isEmpty {
                    counts[.unplacedInbox, default: 0] += 1
                }
                if hotEntryIDs.contains(item.id) || now.timeIntervalSince(item.createdAt) <= RewindCard.hotWindowSeconds {
                    counts[.hot72Hours, default: 0] += 1
                }
                if let source = item.source {
                    counts[.source(source), default: 0] += 1
                }
            }
            for ref in item.places where counts[.place(ref)] != nil {
                counts[.place(ref), default: 0] += 1
            }
        }
        return counts
    }

    private static func matchesScope(
        _ item: LibraryClipItem,
        scope: LibraryScope,
        hotEntryIDs: Set<String>,
        tensionClipIDs: Set<String>,
        now: Date
    ) -> Bool {
        switch scope {
        case .all:
            return item.status != .synthesized
        case .unplacedInbox:
            return item.status != .synthesized && item.places.isEmpty
        case .tensions:
            return tensionClipIDs.contains(item.id)
        case .hot72Hours:
            return item.status != .synthesized
                && (hotEntryIDs.contains(item.id) || now.timeIntervalSince(item.createdAt) <= RewindCard.hotWindowSeconds)
        case .archived:
            return item.status == .synthesized
        case .source(let kind):
            return item.status != .synthesized && item.source == kind
        case .place(let ref):
            return item.places.contains(ref)
        }
    }

    private static let searchSlots: [SearchHitSlot] = [.metadata, .verbatimBody, .promptContext, .agentNote]

    private static func matchSearch(
        item: LibraryClipItem,
        query: ParsedLibraryQuery,
        context: CaptureContext?,
        notes: [SnippetNote],
        tensionKinds: Set<KnowledgeTensionKind>,
        metadata: String
    ) -> LibraryClipItem? {
        if query.hasInvalidStatusFilter || query.hasInvalidRoleFilter || query.hasInvalidTensionFilter {
            return nil
        }
        if let rawSource = query.rawSourceFilter {
            if let sourceKind = query.sourceFilter {
                guard item.source == sourceKind else { return nil }
            } else {
                guard item.sourcePlatform.lowercased() == rawSource else { return nil }
            }
        }
        if let placeFilter = query.placeFilter {
            let matchedPlace: Bool
            if let exactRef = PlaceRef(tag: placeFilter) {
                matchedPlace = item.places.contains(exactRef)
            } else {
                matchedPlace = item.places.contains { ref in
                    ref.slug.rawValue == placeFilter || ref.tag == placeFilter
                }
            }
            guard matchedPlace else { return nil }
        }
        if let statusFilter = query.statusFilter {
            guard item.status == statusFilter else { return nil }
        }
        if let roleFilter = query.roleFilter {
            guard item.role == roleFilter else { return nil }
        }
        if let tensionFilter = query.tensionFilter {
            guard tensionKinds.contains(tensionFilter) else { return nil }
        }
        if query.hasLinksOnly {
            guard !item.resolvedLinks.isEmpty else { return nil }
        }
        if query.isUnplacedOnly {
            guard item.status != .synthesized && item.places.isEmpty else { return nil }
        }
        if query.isArchivedOnly {
            guard item.status == .synthesized else { return nil }
        }
        if query.isCodeOnly {
            guard item.isCodeDominant else { return nil }
        }

        let terms = query.freeTextTerms
        guard !terms.isEmpty else {
            return item
        }

        func contains(_ field: String?, _ term: String) -> Bool {
            guard let field, !field.isEmpty,
                  let match = field.range(of: term, options: .caseInsensitive) else { return false }
            // Case folding can expand characters (e.g. sharp s), unlike the original lowercasing.
            if field[match] == term[...] { return true }
            if field[match].utf8.allSatisfy({ $0 < 128 }) && term.utf8.allSatisfy({ $0 < 128 }) { return true }
            return field.lowercased().contains(term)
        }
        func matches(_ slot: SearchHitSlot, _ term: String) -> Bool {
            switch slot {
            case .metadata: return metadata.contains(term)
            case .verbatimBody: return contains(item.verbatimMarkdown, term)
            case .promptContext:
                guard let context else { return false }
                return contains(context.prompt, term) || contains(context.sessionTitle, term)
                    || contains(context.sessionOpening, term) || contains(context.pageLead, term)
                    || context.recentTurns.contains { contains($0.text, term) }
            case .agentNote: return notes.contains { contains($0.content, term) }
            }
        }
        let slots = searchSlots
        let hit = slots.first { slot in terms.allSatisfy { matches(slot, $0) } }
        if let hit { return withProjectionDetails(item, suggestedPlaces: item.suggestedPlaces, hitSlot: hit) }
        guard terms.count > 1, terms.allSatisfy({ term in slots.contains { matches($0, term) } }) else { return nil }
        let first = slots.first { slot in terms.contains { matches(slot, $0) } }
        return withProjectionDetails(item, suggestedPlaces: item.suggestedPlaces, hitSlot: first)
    }

    private static func buildSessionBundles(
        from visibleItems: [LibraryClipItem],
        contextsByID: [String: CaptureContext]
    ) -> [LibrarySessionBundle] {
        var grouped: [SessionGroupKey: [LibraryClipItem]] = [:]
        for item in visibleItems {
            grouped[item.sessionKey, default: []].append(item)
        }

        var bundles: [LibrarySessionBundle] = []
        bundles.reserveCapacity(grouped.count)

        for (key, rawClips) in grouped {
            let clips = rawClips.sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id < rhs.id
            }
            guard let first = clips.first else { continue }

            let source = clips.compactMap(\.source).first
            let sourcePlatform = first.sourcePlatform
            let sessionTitle = clips.compactMap { clip -> String? in
                if let topic = clip.sessionTopic?.trimmingCharacters(in: .whitespacesAndNewlines), !topic.isEmpty {
                    return topic
                }
                if let ctxTitle = contextsByID[clip.id]?.sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                   !ctxTitle.isEmpty {
                    return ctxTitle
                }
                return nil
            }.first ?? first.sourceTitle

            let sessionOpening = clips.compactMap { clip -> String? in
                if case .sessionOpening(let text) = contextsByID[clip.id]?.lead, !text.isEmpty {
                    return text
                }
                return nil
            }.first

            var uniquePlaces: [PlaceRef] = []
            var seenPlaces: Set<PlaceRef> = []
            for clip in clips {
                for ref in clip.places where seenPlaces.insert(ref).inserted {
                    uniquePlaces.append(ref)
                }
            }

            let latestClipAt = clips.map(\.createdAt).max() ?? first.createdAt
            bundles.append(
                LibrarySessionBundle(
                    key: key,
                    source: source,
                    sourcePlatform: sourcePlatform,
                    sessionTitle: sessionTitle,
                    sessionOpening: sessionOpening,
                    places: uniquePlaces,
                    clips: clips,
                    latestClipAt: latestClipAt
                )
            )
        }

        return bundles.sorted { lhs, rhs in
            if lhs.latestClipAt != rhs.latestClipAt {
                return lhs.latestClipAt > rhs.latestClipAt
            }
            return lhs.key.rawValue < rhs.key.rawValue
        }
    }
}
