// SPDX-License-Identifier: MIT

import Foundation

extension SnippetRepository {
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
        } catch {
            if case RewindError.httpError(let statusCode, _) = error, statusCode == 401 {
                invalidateSnapshotCache()
                try? libraryCache.clear()
                throw error
            }
            guard try !pendingRemoteDeletes.load().contains(normalizedID) else {
                throw RewindError.snippetNotFound(normalizedID)
            }
            if case RewindError.httpError(let statusCode, _) = error, statusCode == 404 {
                if let outboxRecord = loadOutboxSnippet(id: normalizedID, includeContext: includeContext) {
                    return outboxRecord
                }
                throw error
            }
            if let local = try? loadLocalSnippet(id: normalizedID, includeContext: includeContext, now: now) {
                return local
            }
            if let cached = libraryCache.loadOfflineFallback(baseURL: baseURL, token: token)?
                .snippets.first(where: { $0.id == normalizedID }) {
                guard try !pendingRemoteDeletes.load().contains(normalizedID) else {
                    throw RewindError.snippetNotFound(normalizedID)
                }
                let localNotes = localNotesStore.loadNotes(for: normalizedID)
                let record = Self.localCacheRecord(cached, includeContext: includeContext)
                return record.withAttachments(
                    conversationContext: record.conversationContext,
                    notes: SnippetNote.merged(cached.notes + localNotes)
                )
            }
            throw (error as? RewindError) ?? RewindError.networkFailure(error.localizedDescription)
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
        let mergedNotes = SnippetNote.merged(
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
            notes: SnippetNote.merged(parsed.notes + plan.recordNotes),
            isCompleteFromServer: true
        )
    }

    func loadSnippetComments(
        id: String, baseURL: URL, token: String, includeContext: Bool = true, now: Date
    ) async throws -> (context: CaptureContext?, notes: [SnippetNote]) {
        let comments = try await client.listMemoComments(id: id, baseURL: baseURL, token: token)
        return MemosWireFormat.parseMemoComments(
            comments, localNotes: localNotesStore.loadNotes(for: id), includeContext: includeContext, now: now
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

    func loadLocalSnippet(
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
}
