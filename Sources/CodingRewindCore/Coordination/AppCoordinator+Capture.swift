// SPDX-License-Identifier: MIT

import Foundation
import os

extension AppCoordinator {
    @discardableResult
    public func captureSelection(optimisticRemoteSync: Bool = false) async -> SelectionCaptureOutcome {
        guard !isCapturingSelection else { return .ignoredBusy }
        isCapturingSelection = true
        let preferences = resolvedCapturePreferences()
        defer {
            localCardsRevision += 1
            isCapturingSelection = false
        }
        do {
            let selection = try await capturer.captureFrontmostSelection()
            let (platform, sourceTitle, sourceURL, context) = await buildProvenance(
                from: selection,
                includeContext: preferences.includeContext
            )
            return await ingestClip(
                verbatimText: selection.text,
                platform: platform,
                sourceTitle: sourceTitle,
                sourceURL: sourceURL,
                context: context,
                capturedAt: selection.capturedAt,
                preferences: preferences,
                optimisticRemoteSync: optimisticRemoteSync
            )
        } catch {
            let rewindError = (error as? RewindError) ?? .ioError(error.localizedDescription)
            setBanner(.rewindError(rewindError), isError: true)
            return .failed(rewindError)
        }
    }

    public func captureQuickClip(
        _ text: String,
        original: ClipOriginal? = nil,
        preferences: CapturePreferences? = nil
    ) async -> SelectionCaptureOutcome {
        guard !isCapturingSelection else { return .ignoredBusy }
        isCapturingSelection = true
        let preferences = resolvedCapturePreferences(preferences)
        defer {
            localCardsRevision += 1
            isCapturingSelection = false
        }

        if let original {
            return await ingestClip(
                verbatimText: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? original.filename : text,
                platform: "macos", sourceTitle: original.filename, sourceURL: nil,
                context: nil, capturedAt: Date(), original: original, preferences: preferences
            )
        }

        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = URLComponents(string: candidate).flatMap { components -> URL? in
            guard candidate.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil else { return nil }
            return components.url
        }
        return await ingestClip(
            verbatimText: text,
            platform: link == nil ? "macos" : "web",
            sourceTitle: link?.host ?? "Coding Rewind",
            sourceURL: link?.absoluteString,
            context: nil,
            capturedAt: Date(),
            preferences: preferences
        )
    }

    public func captureExternalDSHRequest(_ request: DSHCaptureBridgeRequest) async -> DSHCaptureBridgeReceipt {
        let preferences = resolvedCapturePreferences()
        let nowMs: () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) }
        let cleanedText = request.text.replacingOccurrences(of: "\0", with: "")
        guard !cleanedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .failed,
                clipId: nil,
                error: RewindError.emptySelection.localizedDescription(in: language),
                updatedAtMs: nowMs()
            )
        }

        beginExternalCapture()
        defer { finishExternalCapture() }

        let cleanedSessionID = DSHCaptureContext.sanitizeSessionID(request.sessionId)
        let cleanedTitle = request.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceTitle = (cleanedTitle?.isEmpty == false) ? cleanedTitle! : "DSH"
        let sourceURL = cleanedSessionID.map { "dsh-session://\($0)" }
        let context: CaptureContext?
        if preferences.includeContext, let messages = request.messages, !messages.isEmpty {
            context = DSHCaptureContext.sliceContext(
                selectedText: cleanedText,
                messages: messages,
                sessionTitle: sourceTitle,
                sessionID: cleanedSessionID
            )
        } else {
            context = nil
        }
        let capturedAt = request.createdAtMs > 0
            ? Date(timeIntervalSince1970: Double(request.createdAtMs) / 1000.0)
            : Date()

        let outcome = await ingestClip(
            verbatimText: cleanedText,
            platform: "dsh",
            sourceTitle: sourceTitle,
            sourceURL: sourceURL,
            context: context,
            capturedAt: capturedAt,
            preferences: preferences
        )
        switch outcome {
        case .saved(let cardID, _):
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .saved,
                clipId: cardID,
                error: nil,
                updatedAtMs: nowMs()
            )
        case .queuedOffline(let cardID):
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .queuedOffline,
                clipId: cardID,
                error: nil,
                updatedAtMs: nowMs()
            )
        case .failed(let rewindError):
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .failed,
                clipId: nil,
                error: rewindError.localizedDescription(in: language),
                updatedAtMs: nowMs()
            )
        case .ignoredBusy:
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .failed,
                clipId: nil,
                error: "busy",
                updatedAtMs: nowMs()
            )
        }
    }

    public func resolvedCapturePreferences(_ override: CapturePreferences? = nil) -> CapturePreferences {
        let preferences = override ?? capturePreferences()
        guard let ref = preferences.defaultPlace,
              places.contains(where: { $0.ref == ref && $0.archived }) else {
            return preferences
        }
        return CapturePreferences(
            defaultTags: preferences.defaultTags,
            includeContext: preferences.includeContext,
            enrichWithAI: preferences.enrichWithAI
        )
    }

    private func ingestClip(
        verbatimText: String,
        platform: String,
        sourceTitle: String,
        sourceURL: String?,
        context: CaptureContext?,
        capturedAt: Date,
        original: ClipOriginal? = nil,
        preferences: CapturePreferences,
        optimisticRemoteSync: Bool = false
    ) async -> SelectionCaptureOutcome {
        var provisionalCardID: String?
        let previousFocusedCardID = focusedCardID
        do {
            let hasContext = preferences.includeContext && context?.isEmpty == false
            let clientClipId = MemosWireFormat.makeClientClipID(now: capturedAt)
            let originalLease = try original.map { _ in try outbox.beginOriginalOperation(clipID: clientClipId) }
            defer { originalLease?.release() }
            deletedClipIDs.remove(clientClipId)
            archivedClipIDs.remove(clientClipId)
            let rawContent = try MemosWireFormat.formatRawMemoContent(
                verbatimText: verbatimText,
                sourcePlatform: platform,
                sourceTitle: sourceTitle,
                sourceURL: sourceURL,
                capturedAt: capturedAt,
                hasContext: hasContext,
                hasOriginal: original != nil,
                preferences: preferences,
                messageAnchor: context?.messageAnchor
            )
            let commentContent = hasContext ? context?.formattedCommentMarkdown() : nil
            let entry = OutboxEntry(
                clientClipId: clientClipId,
                memoContent: rawContent,
                commentContent: commentContent,
                createdAt: capturedAt,
                original: original
            )
            if original != nil || optimisticRemoteSync {
                try outbox.enqueue(entry)
            }
            inFlightCaptureEntries[clientClipId] = entry
            defer { inFlightCaptureEntries.removeValue(forKey: clientClipId) }

            if let localCard = MemosWireFormat.parseMemo(
                id: clientClipId,
                rawContent: rawContent,
                createdAt: capturedAt,
                now: max(Date(), capturedAt),
                isOfflinePending: true
            ) {
                provisionalCardID = localCard.id
                updateLocalCards { cards in
                    cards.removeAll { $0.id == localCard.id }
                    cards.insert(localCard, at: 0)
                }
                checkedCardIDs.insert(localCard.id)
                focusedCardID = localCard.id
            }

            guard let baseURL = paths.resolveMemosBaseURL(environment: environment),
                  let token = KeychainTokenStore.resolveToken(environment: environment) else {
                if original == nil && !optimisticRemoteSync { try outbox.enqueue(entry) }
                setBanner(.savedOfflineNeedsConfig, isError: false)
                return .queuedOffline(cardID: clientClipId)
            }

            if optimisticRemoteSync && original == nil {
                setBanner(.savedClip(sourceTitle: sourceTitle), isError: false)
                scheduleOptimisticOutboxFlush(baseURL: baseURL, token: token)
                return .queuedOffline(cardID: clientClipId)
            }

            let createdRemoteIDBox = OSAllocatedUnfairLock<String?>(initialState: nil)
            do {
                if original == nil,
                   let flushResult = try? await outbox.flushDetailed(using: memosClient, baseURL: baseURL, token: token) {
                    if !flushResult.quarantined.isEmpty {
                        applyQuarantinedOutboxItems(flushResult.quarantined)
                    }
                    if !flushResult.flushed.isEmpty {
                        let liveFlushed = await reconcileFlushedOutboxItems(flushResult.flushed, baseURL: baseURL, token: token)
                        applyFlushedOutboxItems(liveFlushed)
                    }
                }
                if deletedClipIDs.contains(clientClipId) {
                    return .failed(.emptySelection)
                }
                if archivedClipIDs.contains(clientClipId) {
                    return .saved(cardID: clientClipId, sourceTitle: sourceTitle)
                }
                let deletedBeforeCreate = deletedClipIDs
                let archivedBeforeCreate = archivedClipIDs
                let sending: OutboxEntry
                if original != nil {
                    guard let queued = outbox.loadEntries().first(where: { $0.clientClipId == clientClipId }) else {
                        let error = RewindError.snippetNotFound(clientClipId)
                        setErrorBanner(error)
                        return .failed(error)
                    }
                    sending = queued
                } else {
                    sending = entry
                }
                let delivered = try await outbox.deliver(
                    sending, using: memosClient, baseURL: baseURL, token: token, originalLease: originalLease,
                    onRemoteMemoCreated: { serverID in
                        createdRemoteIDBox.withLock { $0 = serverID }
                    }
                )
                let saved = delivered.card
                if original != nil { try outbox.removeEntry(matching: delivered.entry) }
                let deletedDuringCreate = deletedClipIDs.contains(clientClipId)
                    || (!deletedBeforeCreate.contains(saved.id) && deletedClipIDs.contains(saved.id))
                if deletedDuringCreate {
                    deletedClipIDs.insert(saved.id)
                    removeSupersededProvisionalCard(clientClipId: clientClipId, savedID: saved.id)
                    await deleteMemoOrQueuePending(id: saved.id, baseURL: baseURL, token: token)
                    return .failed(.emptySelection)
                }
                if inFlightDeleteCreatedRemoteIDs[clientClipId] != nil {
                    inFlightDeleteCreatedRemoteIDs[clientClipId]?.insert(saved.id)
                }
                let archivedDuringCreate = archivedClipIDs.contains(clientClipId)
                    || (!archivedBeforeCreate.contains(saved.id) && archivedClipIDs.contains(saved.id))
                if archivedDuringCreate {
                    archivedClipIDs.insert(saved.id)
                    removeSupersededProvisionalCard(clientClipId: clientClipId, savedID: saved.id)
                    return .saved(cardID: saved.id, sourceTitle: sourceTitle)
                }
                inFlightCaptureEntries.removeValue(forKey: clientClipId)
                deletedClipIDs.remove(saved.id)
                archivedClipIDs.remove(saved.id)
                updateLocalCards { cards in
                    cards.removeAll { $0.id == clientClipId || $0.id == saved.id }
                    cards.insert(saved, at: 0)
                }
                libraryRevision += 1
                hudCacheNeedsRemoteRefresh = true
                reconcileIDRemap(from: clientClipId, to: saved.id)
                removeObsoleteLocalRecordID(clientClipId, replacedBy: saved.id)
                checkedCardIDs.insert(saved.id)
                focusedCardID = saved.id
                reconcilePublishedCardActions()
                reconcileInspectedCardVisibility()
                if inspectedCardID == saved.id, cachedCardDetails[saved.id]?.isCompleteFromServer != true {
                    reloadCardDetail(id: saved.id)
                }
                try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale()
                setBanner(.savedClip(sourceTitle: sourceTitle), isError: false)
                return .saved(cardID: saved.id, sourceTitle: sourceTitle)
            } catch {
                let createdRemoteID = createdRemoteIDBox.withLock { $0 }
                if deletedClipIDs.contains(clientClipId) {
                    if let createdRemoteID {
                        deletedClipIDs.insert(createdRemoteID)
                        removeSupersededProvisionalCard(clientClipId: clientClipId, savedID: createdRemoteID)
                        await deleteMemoOrQueuePending(id: createdRemoteID, baseURL: baseURL, token: token)
                    }
                    return .failed(.emptySelection)
                }
                if archivedClipIDs.contains(clientClipId) {
                    return .saved(cardID: clientClipId, sourceTitle: sourceTitle)
                }
                if let createdRemoteID, inFlightDeleteCreatedRemoteIDs[clientClipId] != nil {
                    inFlightDeleteCreatedRemoteIDs[clientClipId]?.insert(createdRemoteID)
                }
                if let failure = OfflineOutbox.nonRetryableFailure(for: error) {
                    let failedEntry = createdRemoteID.map { entry.markingRemoteMemoCreated(id: $0) } ?? entry
                    try? outbox.quarantine(failedEntry, statusCode: failure.statusCode, reason: failure.reason)
                    if original != nil {
                        _ = try? outbox.removeEntry(clientClipId: clientClipId)
                    }
                    throw error
                }
                if original == nil {
                    let failedEntry = createdRemoteID.map { entry.markingRemoteMemoCreated(id: $0) } ?? entry
                    try outbox.enqueue(failedEntry)
                }
                setBanner(.savedOfflineTemporaryFailure, isError: false)
                return .queuedOffline(cardID: clientClipId)
            }
        } catch {
            if let provisionalCardID {
                checkedCardIDs.remove(provisionalCardID)
                updateLocalCards { cards in
                    cards.removeAll { $0.id == provisionalCardID }
                }
                if focusedCardID == provisionalCardID {
                    focusedCardID = cards.contains(where: { $0.id == previousFocusedCardID })
                        ? previousFocusedCardID
                        : cards.first?.id
                }
                reconcilePendingDeleteConfirmation()
                reconcileConversationDraftState()
            }
            let rewindError = (error as? RewindError) ?? .ioError(error.localizedDescription)
            setBanner(.rewindError(rewindError), isError: true)
            return .failed(rewindError)
        }
    }

    private func buildProvenance(
        from selection: CapturedSelection,
        includeContext: Bool
    ) async -> (platform: String, title: String, url: String?, context: CaptureContext?) {
        if let native = selection.nativeChat {
            let context = includeContext ? native.snapshot.flatMap {
                NativeConversationContext.resolve(
                    selectedText: native.renderedSelection ?? selection.text,
                    snapshot: $0,
                    sessionTitle: native.title,
                    backlink: native.backlink
                )
            } : nil
            return (native.host.rawValue, native.title, native.backlink?.absoluteString, context)
        }
        if selection.bundleIdentifier == CapturedSelection.antigravityBundleIdentifier {
            let windowTitle = selection.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = windowTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Antigravity"
            guard let conversationID = selection.antigravityConversationID else {
                return ("antigravity", title, nil, nil)
            }
            let context: CaptureContext? = if includeContext {
                await antigravityContext.resolve(
                    conversationID: conversationID,
                    selectedText: selection.text,
                    sessionTitle: title
                )
            } else {
                nil
            }
            return ("antigravity", title, conversationID.backlink, context)
        }
        if selection.bundleIdentifier == CapturedSelection.dshBundleIdentifier {
            let resolution = DSHCaptureContext.resolve(
                selectedText: selection.text,
                fallbackTitle: selection.windowTitle,
                dataDirectoryURL: paths.dataDirectoryURL,
                now: selection.capturedAt
            )
            let sourceURL = resolution.sessionID.map { "dsh-session://\($0)" }
            return ("dsh", resolution.sourceTitle, sourceURL, includeContext ? resolution.context : nil)
        }
        let browserPrefixes = [
            "com.apple.Safari",
            "com.google.Chrome",
            "company.thebrowser.Browser",
            "com.brave.Browser"
        ]
        if browserPrefixes.contains(where: { selection.bundleIdentifier.hasPrefix($0) }) {
            let platform = MemosWireFormat.inferWebPlatform(urlString: selection.documentURL, title: selection.windowTitle)
            let cleanTitle = Self.stripBrowserSuffix(selection.windowTitle) ?? selection.appName
            return (platform, cleanTitle, selection.documentURL, nil)
        }
        let title = selection.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ("macos", (title?.isEmpty == false) ? (title ?? selection.appName) : selection.appName, nil, nil)
    }

    private static func stripBrowserSuffix(_ raw: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        for suffix in [" - ChatGPT", " - Claude", " - Google Chrome", " - Brave", " — Mozilla Firefox"] {
            if title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return title.isEmpty ? nil : title
    }
}
