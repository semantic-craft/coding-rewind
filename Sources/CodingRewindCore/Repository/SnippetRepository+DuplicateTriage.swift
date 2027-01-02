// SPDX-License-Identifier: MIT

import Foundation

extension SnippetRepository {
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

    // The provider can outlive a process-level rollback. Resolve it once per pass.
    private var sleepEnvironment: [String: String] {
        var current = environment
        if !MemorySleepEngine.isFastpathEnabled() {
            current[MemorySleepEngine.disableFastpathEnvironmentKey] = "1"
        }
        return current
    }

    private func sleepNotes(for id: String, snapshot: [String: [SnippetNote]]?) -> [SnippetNote] {
        guard let snapshot else { return localNotesStore.loadNotes(for: id) }
        if let notes = snapshot[id] { return notes }
        guard let key = try? MemosWireFormat.normalizeSnippetID(id) else { return [] }
        return snapshot[key] ?? []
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

        let environment = sleepEnvironment
        let fast = MemorySleepEngine.isFastpathEnabled(environment: environment)
        let localNotes = fast ? localNotesStore.loadAllNotes() : nil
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
            let localNoteCount = sleepNotes(for: record.id, snapshot: localNotes).count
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
        var remoteNotes: [String: [SnippetNote]] = [:]
        for memberID in clusterMemberIDs.sorted() {
            if let comments = try? await client.listMemoComments(id: memberID, baseURL: baseURL, token: token) {
                let parsed = MemosWireFormat.parseMemoComments(
                    comments,
                    localNotes: fast ? [] : localNotesStore.loadNotes(for: memberID),
                    includeContext: false,
                    now: now
                )
                if fast {
                    remoteNotes[memberID] = parsed.notes
                } else {
                    noteCountsByID[memberID] = parsed.notes.count
                }
            }
        }
        if fast {
            // Include local appends made during any of the comment requests.
            let refreshed = localNotesStore.loadAllNotes()
            for memberID in clusterMemberIDs {
                let local = sleepNotes(for: memberID, snapshot: refreshed)
                noteCountsByID[memberID] = SnippetNote.merged(local + (remoteNotes[memberID] ?? [])).count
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
        let environment = sleepEnvironment
        let localNotes = MemorySleepEngine.isFastpathEnabled(environment: environment)
            ? localNotesStore.loadAllNotes() : nil
        var inputsByID: [String: MemorySleepInput] = [:]
        if let cachedEntry {
            for record in cachedEntry.snippets {
                let noteCount = max(record.notes.count, sleepNotes(for: record.id, snapshot: localNotes).count)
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
            let noteCount = sleepNotes(for: record.id, snapshot: localNotes).count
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
}
