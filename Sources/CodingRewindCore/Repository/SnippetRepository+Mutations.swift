// SPDX-License-Identifier: MIT

import Foundation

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
            await withCheckedContinuation {
                queue.waiters.append($0)
                SnippetRepository.onMutationQueued?()
            }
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

extension SnippetRepository {
    /// Scoped to the caller, so unrelated repositories and tasks never share an observer.
    @TaskLocal static var onMutationQueued: (@Sendable () -> Void)?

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

        let notes = SnippetNote.merged(comments.notes + [postedNote].compactMap { $0 })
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
}
