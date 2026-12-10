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
        placeRecords: [SnippetRecord] = [],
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
        let onlyActivePlaces = activePlaces.filter { !$0.archived }.sorted { $0.ref < $1.ref }
        let activePlaceByRef = Dictionary(uniqueKeysWithValues: onlyActivePlaces.map { ($0.ref, $0) })

        let mergedEntries = mergeEntries(
            hotCards: hotCards,
            libraryRecords: libraryRecords,
            placeRecords: placeRecords,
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
            let notes = LocalNotesStore.sortAndDeduplicate((cached?.notes ?? []) + entry.recordNotes)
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
        let tensionOrderedClipIDs: [String] = {
            var ordered: [String] = []
            var seen: Set<String> = []
            for tension in graphAnalysis.tensions {
                for clipID in tension.involvedClipIDs where seen.insert(clipID).inserted {
                    ordered.append(clipID)
                }
            }
            return ordered
        }()
        let tensionClipIDSet = Set(tensionOrderedClipIDs)
        let tensionRankByID = Dictionary(uniqueKeysWithValues: tensionOrderedClipIDs.enumerated().map { ($1, $0) })

        let allItems = baseItems.map { item -> LibraryClipItem in
            let suggestions: [SuggestedPlaceCandidate]
            if item.places.isEmpty && item.status != .synthesized {
                suggestions = suggestPlaces(
                    for: item,
                    sessionPlaces: sessionPlacesByKey[item.sessionKey] ?? [],
                    activePlaces: onlyActivePlaces,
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

        var scopedItems = allItems.filter { item in
            matchesScope(
                item,
                scope: scope,
                hotEntryIDs: hotEntryIDs,
                tensionClipIDs: tensionClipIDSet,
                now: now
            )
        }
        if scope == .tensions {
            scopedItems.sort { lhs, rhs in
                let lhsRank = tensionRankByID[lhs.id] ?? Int.max
                let rhsRank = tensionRankByID[rhs.id] ?? Int.max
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
                    context: effectiveContextsByID[item.id],
                    notes: effectiveNotesByID[item.id] ?? [],
                    tensionKinds: tensionKindsByClipID[item.id] ?? [],
                    activePlaceByRef: activePlaceByRef
                )
            }
        }

        let compareBench = buildCompareBench(from: allItems, requestedIDs: compareBenchClipIDs)

        let inspectedItem: LibraryClipItem?
        if let focusedClipID, let matched = visibleItems.first(where: { $0.id == focusedClipID }) {
            inspectedItem = matched
        } else if compareBench.isActive,
                  let focusedClipID,
                  let matched = allItems.first(where: { $0.id == focusedClipID }) {
            inspectedItem = matched
        } else {
            inspectedItem = visibleItems.first
        }

        let inspectedDetailState: CardDetailLoadState
        if let inspectedItem {
            if let explicit = detailStates[inspectedItem.id] {
                inspectedDetailState = explicit
            } else if let cached = cachedDetails[inspectedItem.id] {
                inspectedDetailState = .loaded(cached)
            } else if effectiveContextsByID[inspectedItem.id] != nil || !(effectiveNotesByID[inspectedItem.id] ?? []).isEmpty {
                inspectedDetailState = .loaded(
                    CardDetail(
                        context: effectiveContextsByID[inspectedItem.id],
                        notes: effectiveNotesByID[inspectedItem.id] ?? [],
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
                relatedPlaceItems = Array(
                    allItems
                        .filter { candidate in
                            candidate.id != inspectedItem.id
                                && candidate.places.contains(where: { targetRefs.contains($0) })
                        }
                        .prefix(4)
                )
            }
        } else {
            relatedPlaceItems = []
        }

        let sessionBundles = buildSessionBundles(
            from: visibleItems,
            contextsByID: effectiveContextsByID
        )

        let visibleIDSet = Set(visibleItems.map(\.id))
        let visibleTensions: [KnowledgeTension]
        if scope == .tensions && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            visibleTensions = graphAnalysis.tensions.filter { tension in
                tension.involvedClipIDs.contains(where: { visibleIDSet.contains($0) })
            }
        } else {
            visibleTensions = graphAnalysis.tensions
        }
        let highSeverityTensionCount = graphAnalysis.tensions.filter { $0.severity == .high }.count

        return LibraryWorkspaceProjection(
            visibleItems: visibleItems,
            sessionBundles: sessionBundles,
            inspectedItem: inspectedItem,
            inspectedDetailState: inspectedDetailState,
            relatedPlaceItems: relatedPlaceItems,
            tensions: visibleTensions,
            highSeverityTensionCount: highSeverityTensionCount,
            triageProgress: TriageProgressSnapshot(
                remainingUnplacedCount: remainingUnplacedCount,
                triagedInSessionCount: triagedInSessionCount
            ),
            scopeCounts: scopeCounts,
            compareBench: compareBench
        )
    }

    private static func buildCompareBench(
        from allItems: [LibraryClipItem],
        requestedIDs: [String]
    ) -> LibraryCompareBenchProjection {
        guard !requestedIDs.isEmpty else { return .empty }
        let itemsByID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })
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
        let resolvedAnchor = record.messageAnchor ?? record.conversationContext?.messageAnchor
        let rawContent = buildSynthesizedRawContent(
            status: record.status,
            sourcePlatform: record.sourcePlatform,
            places: record.places,
            customTags: record.tags,
            title: record.title,
            sessionTopic: record.sessionTopic,
            contextSummary: record.contextSummary,
            keywords: record.keywords,
            links: record.links,
            sourceTitle: record.sourceTitle,
            sourceURL: record.sourceURL,
            verbatimText: record.verbatimText,
            createdAt: record.createdAt,
            hasOriginal: record.hasOriginal,
            messageAnchor: resolvedAnchor
        )
        return RewindCard(
            id: record.id,
            rawContent: rawContent,
            status: record.status == .pending ? .pending : .ready,
            sourcePlatform: record.sourcePlatform,
            title: record.title,
            sessionTopic: record.sessionTopic,
            contextSummary: record.contextSummary,
            keywords: record.keywords,
            sourceTitle: record.sourceTitle,
            sourceURL: record.sourceURL,
            verbatimText: record.verbatimText,
            createdAt: record.createdAt,
            isOfflinePending: record.dataOrigin == .offlinePending,
            messageAnchor: resolvedAnchor
        )
    }

    private static func buildSynthesizedRawContent(
        status: SnippetStatus,
        sourcePlatform: String,
        places: [PlaceRef],
        customTags: [String],
        title: String?,
        sessionTopic: String?,
        contextSummary: String?,
        keywords: [String],
        links: [SnippetLink] = [],
        sourceTitle: String,
        sourceURL: String?,
        verbatimText: String,
        createdAt: Date,
        hasOriginal: Bool,
        messageAnchor: MessageAnchor? = nil
    ) -> String {
        let safePlatform = MemosWireFormat.sanitizePlatformToken(sourcePlatform, fallback: "macos")
        var tagTokens = ["#rewind/\(status.rawValue)", "#source/\(safePlatform)"]
        if hasOriginal { tagTokens.append(MemosWireFormat.originalTag) }
        var seenTags = Set(tagTokens.map { $0.lowercased() })
        for ref in places {
            let token = "#\(ref.tag)"
            if seenTags.insert(token.lowercased()).inserted {
                tagTokens.append(token)
            }
        }
        for rawTag in customTags {
            if let cleaned = MemosWireFormat.sanitizeCustomTag(rawTag) {
                let token = "#\(cleaned)"
                if seenTags.insert(token.lowercased()).inserted {
                    tagTokens.append(token)
                }
            }
        }
        var headerLines: [String] = []
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headerLines.append("> **Title:** \(title)")
        }
        if let sessionTopic, !sessionTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headerLines.append("> **Session:** \(sessionTopic)")
        }
        if let contextSummary, !contextSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headerLines.append("> **Context:** \(contextSummary)")
        }
        if !keywords.isEmpty {
            headerLines.append("> **Keywords:** \(keywords.joined(separator: ", "))")
        }
        for link in links {
            headerLines.append(MemosWireFormat.formatLinkLine(link))
        }
        headerLines.append(
            MemosWireFormat.formatSourceLine(
                sourceTitle: sourceTitle,
                sourcePlatform: safePlatform,
                sourceURL: sourceURL,
                capturedAt: createdAt,
                messageAnchor: messageAnchor
            )
        )
        return "\(tagTokens.joined(separator: " "))\n\n\(headerLines.joined(separator: "\n"))\n\n\(verbatimText)"
    }

    private static func mergeEntries(
        hotCards: [RewindCard],
        libraryRecords: [SnippetRecord],
        placeRecords: [SnippetRecord],
        archivedClipIDs: Set<String>
    ) -> [RawClipEntry] {
        var entriesByID: [String: RawClipEntry] = [:]

        for record in libraryRecords {
            entriesByID[record.id] = entry(from: record)
        }

        for record in placeRecords {
            let incoming = entry(from: record)
            if let existing = entriesByID[record.id] {
                entriesByID[record.id] = mergeRecordEntry(existing: existing, newer: incoming)
            } else {
                entriesByID[record.id] = incoming
            }
        }

        for card in hotCards {
            let cardCustomTags = extractCustomTags(from: card)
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
                    existing.customTags = cardCustomTags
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
                    customTags: cardCustomTags,
                    color: card.color,
                    role: card.role,
                    links: card.links,
                    sourceTitle: card.sourceTitle,
                    sourceURL: card.sourceURL,
                    verbatimMarkdown: card.verbatimText,
                    hasOriginal: MemosWireFormat.hasOriginal(in: card.rawContent),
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
        var customTags: [String] = []
        var seen: Set<String> = []
        for tag in record.tags
            where PlaceRef(tag: tag) == nil
                && !SnippetColor.isColorNamespaceTag(tag)
                && !SnippetRole.isRoleNamespaceTag(tag) {
            if seen.insert(tag.lowercased()).inserted {
                customTags.append(tag)
            }
        }
        return RawClipEntry(
            id: record.id,
            status: record.status,
            sourcePlatform: record.sourcePlatform,
            title: record.title,
            sessionTopic: record.sessionTopic,
            contextSummary: record.contextSummary,
            keywords: record.keywords,
            places: record.places,
            customTags: customTags,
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

    private static func mergeRecordEntry(existing: RawClipEntry, newer: RawClipEntry) -> RawClipEntry {
        var merged = newer
        if existing.status == .synthesized && newer.status != .synthesized {
            merged.status = .synthesized
        }
        if merged.title == nil { merged.title = existing.title }
        if merged.sessionTopic == nil { merged.sessionTopic = existing.sessionTopic }
        if merged.contextSummary == nil { merged.contextSummary = existing.contextSummary }
        if merged.keywords.isEmpty { merged.keywords = existing.keywords }
        if merged.places.isEmpty { merged.places = existing.places }
        if merged.customTags.isEmpty { merged.customTags = existing.customTags }
        if merged.color == nil { merged.color = existing.color }
        if merged.role == nil { merged.role = existing.role }
        if merged.links.isEmpty { merged.links = existing.links }
        if merged.recordContext == nil { merged.recordContext = existing.recordContext }
        if merged.messageAnchor == nil { merged.messageAnchor = existing.messageAnchor }
        merged.recordNotes = LocalNotesStore.sortAndDeduplicate(existing.recordNotes + newer.recordNotes)
        return merged
    }

    private static func extractCustomTags(from card: RewindCard) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for token in MemosWireFormat.headerTokens(card.rawContent) {
            if token.hasPrefix("#"),
               !token.hasPrefix("#rewind/"),
               !token.hasPrefix("#source/"),
               let cleaned = MemosWireFormat.sanitizeCustomTag(String(token)),
               PlaceRef(tag: cleaned) == nil,
               !SnippetColor.isColorNamespaceTag(cleaned),
               !SnippetRole.isRoleNamespaceTag(cleaned),
               seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        return result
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
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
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
        let normalized = verbatimMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var fenceStartIndex: Int?
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                fenceStartIndex = idx
                break
            }
        }

        if let start = fenceStartIndex {
            var codeLines: [String] = []
            for line in lines.dropFirst(start + 1) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") {
                    break
                }
                if !trimmed.isEmpty {
                    codeLines.append(line)
                    if codeLines.count == 5 {
                        break
                    }
                }
            }
            if !codeLines.isEmpty {
                return (codeLines.joined(separator: "\n"), true)
            }
        }

        let codeKeywordPrefixes = [
            "func ", "struct ", "class ", "let ", "const ", "def ", "import ", "return "
        ]
        var codeLikeCount = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if line.hasPrefix("  ") || line.hasPrefix("\t")
                || codeKeywordPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
                codeLikeCount += 1
            }
        }

        if codeLikeCount >= 2 {
            let preview = Array(
                lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.prefix(5)
            ).joined(separator: "\n")
            return (preview, true)
        }

        let proseLines = Array(
            lines
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .prefix(4)
        )
        return (proseLines.joined(separator: "\n"), false)
    }

    private static func suggestPlaces(
        for item: LibraryClipItem,
        sessionPlaces: [PlaceRef],
        activePlaces: [PlaceRecord],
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
            .filter { $0.count >= 2 }

        for place in activePlaces {
            guard !seenRefs.contains(place.ref) else { continue }
            let needles = ([place.title, place.ref.slug.rawValue] + place.aliases)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }

            let directSubstringMatch = needles.contains(where: { haystack.contains($0) })
            let fuzzyTokenMatch = keywordTokens.contains { token in
                if let score = place.fuzzyScore(token), score <= .substring {
                    return true
                }
                return false
            }

            if directSubstringMatch || fuzzyTokenMatch {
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

    private static func matchSearch(
        item: LibraryClipItem,
        query: ParsedLibraryQuery,
        context: CaptureContext?,
        notes: [SnippetNote],
        tensionKinds: Set<KnowledgeTensionKind>,
        activePlaceByRef: [PlaceRef: PlaceRecord]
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
            return withProjectionDetails(item, suggestedPlaces: item.suggestedPlaces, hitSlot: nil)
        }

        let placeStrings = item.places.flatMap { ref -> [String] in
            var values = [ref.tag, ref.slug.rawValue]
            if let record = activePlaceByRef[ref] {
                values.append(record.title)
                values.append(contentsOf: record.aliases)
            }
            return values
        }
        let metadataHaystack = (
            [
                item.title,
                item.sessionTopic ?? "",
                item.contextSummary ?? "",
                item.sourceTitle,
                item.sourcePlatform
            ]
            + item.keywords
            + item.customTags
            + placeStrings
        ).joined(separator: "\n").lowercased()

        let verbatimHaystack = item.verbatimMarkdown.lowercased()

        let promptContextHaystack: String = {
            guard let context else { return "" }
            var parts = [context.prompt, context.sessionTitle]
            if let opening = context.sessionOpening {
                parts.append(opening)
            }
            if let lead = context.pageLead {
                parts.append(lead)
            }
            parts.append(contentsOf: context.recentTurns.map(\.text))
            return parts.joined(separator: "\n").lowercased()
        }()

        let agentNoteHaystack = notes.map(\.content).joined(separator: "\n").lowercased()

        let slots: [(SearchHitSlot, String)] = [
            (.metadata, metadataHaystack),
            (.verbatimBody, verbatimHaystack),
            (.promptContext, promptContextHaystack),
            (.agentNote, agentNoteHaystack)
        ]

        for (slot, haystack) in slots {
            if terms.allSatisfy({ haystack.contains($0) }) {
                return withProjectionDetails(item, suggestedPlaces: item.suggestedPlaces, hitSlot: slot)
            }
        }

        let combinedHaystack = slots.map(\.1).joined(separator: "\n")
        guard terms.allSatisfy({ combinedHaystack.contains($0) }) else {
            return nil
        }
        let fallbackSlot = slots.first(where: { _, haystack in
            terms.contains(where: { haystack.contains($0) })
        })?.0 ?? .metadata
        return withProjectionDetails(item, suggestedPlaces: item.suggestedPlaces, hitSlot: fallbackSlot)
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
