// SPDX-License-Identifier: MIT

import Darwin
import Foundation

public struct SnippetRepository: SnippetQuerying, Sendable {
    let provider: MemosCredentialProvider
    private let snapshotCache: LibrarySnapshotCache?
    public var paths: StoragePaths { provider.paths }
    public var environment: [String: String] { provider.environment }
    public var bundledDeveloperCredentialsURL: URL? { provider.bundledURL }
    public var credentialTimeoutSeconds: TimeInterval { provider.timeoutSeconds }
    public let client: MemosClient

    package static func queryFastPath(_ environment: [String: String] = [:]) -> Bool {
        !MemosWireFormat.disabled("CODING_REWIND_NO_QUERY_FASTPATH", environment: environment)
    }

    var pendingRemoteDeletes: PendingRemoteDeleteStore {
        PendingRemoteDeleteStore(paths: paths, environment: environment)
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
            let snapshot = try await reader.loadLibrarySnapshot(now: now, allowCachedSnapshot: false, includeHotCards: false)
            var selection = query
            selection.windowHours = nil
            selection.resultLimit = .unbounded
            let limit: Int
            if case let .bounded(count) = query.resultLimit { limit = count } else { limit = 500 }
            return try interval.page(applyQuery(selection, to: snapshot.snippets, places: snapshot.places, now: now),
                                     limit: limit, status: query.status, resolution: snapshot.resolution,
                                     pending: snapshot.pendingOutboxCount, baseURL: request?.baseURL)
        }
        let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: !query.fresh, includeHotCards: false)
        return SnippetQueryResult(
            snippets: applyQuery(query, to: snapshot.snippets, places: snapshot.places, now: now),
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
        allowCachedSnapshot: Bool = true,
        includeHotCards: Bool = true
    ) async throws -> LibrarySnapshot {
        let includeHotCards = includeHotCards || updateHotCache || !Self.queryFastPath(environment)
        guard let request = provider.request() else {
            return try buildLibrarySnapshot(now: now, includeHotCards: includeHotCards, resolution: .localOnly)
        }
        let baseURL = request.baseURL
        let token: String
        switch request.resolution {
        case .resolved(let resolvedToken):
            token = resolvedToken
        case .developerCredentialsFailed(let failure):
            return try buildLibrarySnapshot(
                now: now, includeHotCards: includeHotCards,
                resolution: .offlineFallback(reason: failure.localizedDescription(in: .en))
            )
        case .missing:
            if isQAMode { throw RewindError.missingCredentials }
            let resolution: SnippetResolutionMode = environment[KeychainTokenStore.disableKeychainFallbackEnvironmentKey] == "1"
                ? .offlineFallback(reason: "Developer credentials unavailable; Keychain fallback disabled.") : .localOnly
            return try buildLibrarySnapshot(now: now, includeHotCards: includeHotCards, resolution: resolution)
        }

        if allowCachedSnapshot {
            let pending = try pendingRemoteDeletes.load()
            if pending.isEmpty {
                if let cached = snapshotCache?.withLock({ $0 }), ContinuousClock.now < cached.expires,
                   !includeHotCards || cached.snapshot.includesHotCards {
                    return cached.snapshot
                }
                if let diskCached = libraryCache.loadFresh(baseURL: baseURL, token: token, now: now) {
                    let snapshot = try buildLibrarySnapshot(
                        now: now,
                        includeHotCards: includeHotCards,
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
            let snapshot = try buildLibrarySnapshot(now: now, includeHotCards: includeHotCards, resolution: .online, memos: memos)
            try? placesCache.saveSnapshot(snapshot.places, replacing: previousPlaces)
            let syncedSnippets = snapshot.snippets.filter { $0.dataOrigin == .remote }
            try? libraryCache.saveSnapshot(
                snippets: syncedSnippets,
                places: snapshot.places,
                baseURL: baseURL,
                token: token,
                replacing: previousLibraryCache,
                syncedAt: now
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
                    includeHotCards: includeHotCards,
                    resolution: .offlineFallback(reason: Self.describeFallbackReason(error))
                )
            }
            let fallbackEntry = libraryCache.loadOfflineFallback(baseURL: baseURL, token: token)
            return try buildLibrarySnapshot(
                now: now,
                includeHotCards: includeHotCards,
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
        includeHotCards: Bool = true,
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
            guard includeHotCards else { return }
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
                effectiveRecord = Self.localCacheRecord(record)
            } else {
                effectiveRecord = record
            }
            snippets[effectiveRecord.id] = effectiveRecord
            guard includeHotCards else { return }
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
        let entries = outbox.loadMetadataEntries(environment: environment).filter { !pending.contains($0.clientClipId) }
        for entry in entries where snippets[entry.clientClipId]?.dataOrigin != .remote {
            addSnippet(id: entry.clientClipId, content: entry.memoContent, createdAt: entry.createdAt, origin: .offlinePending)
        }
        return LibrarySnapshot(
            snippets: snippets.values.sorted(by: Self.newestFirst),
            places: places.values.sorted { $0.ref < $1.ref },
            hotCards: cards.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt },
            resolution: resolution, pendingOutboxCount: entries.count, includesHotCards: includeHotCards
        )
    }

    static func localCacheRecord(_ record: SnippetRecord, includeContext: Bool = true) -> SnippetRecord {
        SnippetRecord(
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
            conversationContext: includeContext ? record.conversationContext : nil,
            tags: record.tags,
            links: record.links,
            notes: record.notes,
            hasOriginal: record.hasOriginal,
            messageAnchor: record.messageAnchor
        )
    }

    private static func newestFirst(_ lhs: SnippetRecord, _ rhs: SnippetRecord) -> Bool {
        lhs.createdAt == rhs.createdAt ? lhs.id < rhs.id : lhs.createdAt > rhs.createdAt
    }

    // applyQuery splits the lowercased query into nonempty terms once per request.
    private enum SearchNeedle {
        case ascii(bytes: [UInt8], hasI: Bool, hasK: Bool)
        case caselessCJK(bytes: [UInt8], hasKana: Bool, hasHangul: Bool)
        case generalUnicode(String)

        init(_ term: Substring) {
            if term.utf8.allSatisfy({ $0 < 0x80 }) {
                let bytes = Array(term.utf8)
                self = .ascii(bytes: bytes, hasI: bytes.contains(0x69), hasK: bytes.contains(0x6B))
            } else {
                var allCaseless = true
                var hasKana = false
                var hasHangul = false
                for scalar in term.unicodeScalars {
                    switch scalar.value {
                    case 0x3040...0x30FF: hasKana = true
                    case 0xAC00...0xD7AF: hasHangul = true
                    case 0x3400...0x4DBF, 0x4E00...0x9FFF: break
                    case 0x21...0x40, 0x5B...0x60, 0x7B...0x7E: break
                    default: allCaseless = false
                    }
                    if !allCaseless { break }
                }
                if allCaseless {
                    self = .caselessCJK(bytes: Array(term.utf8), hasKana: hasKana, hasHangul: hasHangul)
                } else {
                    self = .generalUnicode(String(term))
                }
            }
        }

        func matches(_ field: String) -> Bool {
            switch self {
            case .generalUnicode(let term):
                return field.lowercased().contains(term)
            case .ascii(let target, let hasI, let hasK):
                if let match = field.utf8.withContiguousStorageIfAvailable({ bytes in
                    Self.asciiMatch(bytes, target, hasI: hasI, hasK: hasK, field)
                }) ?? nil { return match }
                return field.lowercased().contains(String(decoding: target, as: UTF8.self))
            case .caselessCJK(let target, let hasKana, let hasHangul):
                if let match = field.utf8.withContiguousStorageIfAvailable({ bytes -> Bool? in
                    guard let base = bytes.baseAddress, !bytes.isEmpty else { return false }
                    if bytes.count >= target.count,
                       let hit = target.withUnsafeBufferPointer({ memmem(base, bytes.count, $0.baseAddress!, $0.count) }) {
                        let start = UnsafeRawPointer(base).distance(to: hit)
                        return Self.checkBoundaries(field, bytes, start, start + target.count)
                    }
                    // Compatibility ideographs (U+F900..U+FAFF -> 0xEF, U+2F800..U+2FA1F -> 0xF0),
                    // NFD Kana dakuten (0xE3 0x82 0x99/9A), and NFD Hangul Jamo (0xE1) can canonically match.
                    if memchr(base, 0xEF, bytes.count) != nil || memchr(base, 0xF0, bytes.count) != nil { return nil }
                    if hasKana, memchr(base, 0xE3, bytes.count) != nil { return nil }
                    if hasHangul, memchr(base, 0xE1, bytes.count) != nil { return nil }
                    return false
                }) ?? nil { return match }
                return field.lowercased().contains(String(decoding: target, as: UTF8.self))
            }
        }

        private static func asciiMatch(
            _ bytes: UnsafeBufferPointer<UInt8>, _ target: [UInt8], hasI: Bool, hasK: Bool, _ field: String
        ) -> Bool? {
            guard bytes.count >= target.count, let base = bytes.baseAddress else { return false }
            func fold(_ byte: UInt8) -> UInt8 { byte &- 65 < 26 ? byte + 32 : byte }
            let first = target[0]
            for start in 0...(bytes.count - target.count) {
                if fold(bytes[start]) == first {
                    var i = 1
                    while i < target.count, fold(bytes[start + i]) == target[i] { i += 1 }
                    if i == target.count {
                        return checkBoundaries(field, bytes, start, start + i)
                    }
                }
            }
            // Only U+0130 (İ -> 0xC4 0xB0) emits 'i' and U+212A (K -> 0xE2 0x84 0xAA) emits 'k'.
            if hasI, memchr(base, 0xC4, bytes.count) != nil { return nil }
            if hasK, memchr(base, 0xE2, bytes.count) != nil { return nil }
            return false
        }

        // Only consult grapheme boundaries next to non-ASCII bytes. A partial
        // grapheme needs the original search, which may find another occurrence.
        private static func checkBoundaries(
            _ field: String, _ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int
        ) -> Bool? {
            func boundary(_ offset: Int) -> Bool {
                let index = field.utf8.index(field.startIndex, offsetBy: offset)
                return String.Index(index, within: field) != nil
            }
            if end < bytes.count, bytes[end] >= 128, !boundary(end) { return nil }
            if start > 0, bytes[start - 1] >= 128, !boundary(start) { return nil }
            return true
        }
    }

    private static func literalSessionID(_ url: String) -> Substring? {
        let id: Substring
        if url.hasPrefix("conversation://") {
            id = url.dropFirst("conversation://".count)
        } else if url.hasPrefix("dsh-session://") {
            id = url.dropFirst("dsh-session://".count)
        } else {
            return nil
        }
        guard !id.isEmpty, id.utf8.allSatisfy({
            $0 &- 97 < 26 || $0 &- 65 < 26 || $0 &- 48 < 10 || $0 == 45 || $0 == 95
        }) else { return nil }
        return id
    }

    private func applyQuery(
        _ query: SnippetQuery, to records: [SnippetRecord], places: [PlaceRecord], now: Date
    ) -> [SnippetRecord] {
        let cutoff = query.windowHours.map { now.addingTimeInterval(-max(0, $0) * 3600) }
        let platform = query.sourcePlatform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let conversationID = query.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let terms = (query.searchText ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        let fast = Self.queryFastPath(environment)
        func matchesFilters(_ record: SnippetRecord) -> Bool {
            if let cutoff, record.createdAt < cutoff { return false }
            switch query.status {
            case .active where record.status == .synthesized: return false
            case .ready where record.status != .ready: return false
            case .pending where record.status != .pending: return false
            case .synthesized where record.status != .synthesized: return false
            default: break
            }
            if !platform.isEmpty, record.sourcePlatform.lowercased() != platform { return false }
            if let place = query.place, !record.places.contains(place) { return false }
            if query.unplaced, !record.isUnplaced { return false }
            if let color = query.color, record.color != color { return false }
            if let role = query.role, record.role != role { return false }
            if let hasLinks = query.hasLinks, (!record.links.isEmpty) != hasLinks { return false }
            if !conversationID.isEmpty {
                if fast, let source = record.sourceURL, let id = Self.literalSessionID(source) {
                    if id.lowercased() == conversationID || source.lowercased() == conversationID { return true }
                } else {
                    let parsedID = SourceLocator.parse(sourceURL: record.sourceURL)?.sessionID?.lowercased()
                    let rawSource = record.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if parsedID == conversationID || rawSource == conversationID { return true }
                }
                let contextID = record.conversationContext?.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard contextID == conversationID else { return false }
            }
            return true
        }

        if fast, terms.isEmpty {
            guard case .bounded(let raw) = query.resultLimit else { return records.filter(matchesFilters) }
            let limit = min(max(raw, 1), 500)
            var result: [SnippetRecord] = []
            result.reserveCapacity(min(limit, records.count))
            for record in records where matchesFilters(record) {
                result.append(record)
                if result.count == limit { break }
            }
            return result
        }
        if fast {
            let placesLowerByRef = Dictionary(uniqueKeysWithValues: places.map { ($0.ref, $0.lowercasedSearchFields) })
            let searchTerms = terms.map { term in
                let needle = SearchNeedle(term)
                let matchingPlaces = Set(placesLowerByRef.compactMap { ref, fields in
                    fields.contains(where: needle.matches) ? ref : nil
                })
                return (needle, matchingPlaces)
            }
            // The snapshot is already newest-first. Sort only scores and offsets,
            // preserving that order for ties and copying only the returned records.
            let ranked = records.indices.compactMap { index -> (index: Int, score: Int)? in
                let record = records[index]
                guard matchesFilters(record) else { return nil }
                var score = 0
                for (needle, matchingPlaces) in searchTerms {
                    func matches(_ field: String) -> Bool { needle.matches(field) }
                    if record.title.map(matches) == true || record.keywords.contains(where: matches)
                        || record.tags.contains(where: matches) || record.places.contains(where: {
                            matchingPlaces.contains($0) || (placesLowerByRef[$0] == nil && matches($0.tag))
                        }) {
                        score += terms.count + 1
                    } else if record.sessionTopic.map(matches) == true || record.contextSummary.map(matches) == true
                                || matches(record.sourceTitle) || record.sourceURL.map(matches) == true {
                        score += 1
                    } else if !matches(record.verbatimText) {
                        return nil
                    }
                }
                return (index, score)
            }.sorted { $0.score > $1.score }
            let limit: Int
            switch query.resultLimit {
            case .bounded(let count): limit = min(max(count, 1), 500)
            case .unbounded: limit = ranked.count
            }
            return ranked.prefix(limit).map { records[$0.index] }
        }
        let placesByRef = Dictionary(uniqueKeysWithValues: places.map { ($0.ref, $0) })
        let ranked = records.compactMap { record -> (record: SnippetRecord, score: Int)? in
            guard matchesFilters(record) else { return nil }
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
            lhs.score == rhs.score ? Self.newestFirst(lhs.record, rhs.record) : lhs.score > rhs.score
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
