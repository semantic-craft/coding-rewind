// SPDX-License-Identifier: MIT

import Foundation
import os

extension SnippetRepository {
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
}
