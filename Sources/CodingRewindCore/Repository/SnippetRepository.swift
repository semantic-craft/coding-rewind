// SPDX-License-Identifier: MIT

import Foundation

public struct SnippetRepository: SnippetQuerying, Sendable {
    let provider: MemosCredentialProvider
    private let snapshotCache: LibrarySnapshotCache?
    public var paths: StoragePaths { provider.paths }
    public var environment: [String: String] { provider.environment }
    public var bundledDeveloperCredentialsURL: URL? { provider.bundledURL }
    public var credentialTimeoutSeconds: TimeInterval { provider.timeoutSeconds }
    public let client: MemosClient

    var pendingRemoteDeletes: PendingRemoteDeleteStore {
        PendingRemoteDeleteStore(paths: paths)
    }

    var outbox: OfflineOutbox {
        OfflineOutbox(fileURL: paths.outboxFileURL)
    }

    var hotCache: HotCache {
        HotCache(fileURL: paths.hotCacheFileURL)
    }

    var localNotesStore: LocalNotesStore {
        LocalNotesStore(fileURL: paths.localNotesFileURL)
    }

    var placesCache: PlacesCache {
        PlacesCache(fileURL: paths.placesCacheFileURL)
    }

    var libraryCache: LibraryCache {
        LibraryCache(fileURL: paths.libraryCacheFileURL)
    }

    var sleepLedger: MemorySleepLedger {
        MemorySleepLedger(fileURL: paths.sleepBatchesFileURL)
    }

    var isQAMode: Bool {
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

    func invalidateSnapshotCache() {
        snapshotCache?.withLock { $0 = nil }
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

    static func describeFallbackReason(_ error: any Error) -> String {
        if let rewindError = error as? RewindError {
            return rewindError.localizedDescription(in: .en)
        }
        return error.localizedDescription
    }
}
