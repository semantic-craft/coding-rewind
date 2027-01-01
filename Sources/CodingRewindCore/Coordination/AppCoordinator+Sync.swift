// SPDX-License-Identifier: MIT

import Foundation

extension AppCoordinator {
    func scheduleOptimisticOutboxFlush(baseURL: URL, token: String) {
        let prior = backgroundOptimisticFlushTask
        let task = Task<Void, Never> { @MainActor [weak self] in
            if let prior {
                await prior.value
            }
            guard let self, !Task.isCancelled else { return }
            self.beginExternalCapture()
            defer { self.finishExternalCapture() }
            guard let flushResult = try? await self.outbox.flushDetailed(
                using: self.memosClient,
                baseURL: baseURL,
                token: token
            ) else {
                return
            }
            if !flushResult.quarantined.isEmpty {
                self.applyQuarantinedOutboxItems(flushResult.quarantined)
            }
            if !flushResult.flushed.isEmpty {
                let liveFlushed = await self.reconcileFlushedOutboxItems(
                    flushResult.flushed,
                    baseURL: baseURL,
                    token: token
                )
                self.applyFlushedOutboxItems(liveFlushed)
            }
        }
        backgroundOptimisticFlushTask = task
    }

    public func refresh() async {
        await refresh(includeLibrary: false)
    }

    public func refresh(includeLibrary: Bool, forceRefresh: Bool = true) async {
        // A warm summon must not supersede an in-flight explicit refresh.
        if includeLibrary, !forceRefresh,
           ProcessInfo.processInfo.environment["CODING_REWIND_NO_HUD_CACHE_REUSE"] != "1",
           reuseFreshHUDLibrary() { return }

        let ticket = beginRefresh()
        var hotCacheBaseline = hotCache.loadSnapshot()
        guard let baseURL = paths.resolveMemosBaseURL(environment: environment),
              let token = KeychainTokenStore.resolveToken(environment: environment) else {
            if includeLibrary { await refreshPlaceLibrary() }
            guard canPublishRefresh(ticket) else { return }
            mergeLocalCardsAfterRefresh()
            if focusedCardID == nil {
                focusedCardID = cards.first?.id
            }
            reconcilePendingDeleteConfirmation()
            reconcileConversationDraftState()
            reconcileInspectedCardVisibility()
            pruneRemovedCardDetails()
            if let currentInspected = inspectedCardID {
                reloadCardDetail(id: currentInspected)
            }
            return
        }
        do {
            let flushResult = try await outbox.flushDetailed(using: memosClient, baseURL: baseURL, token: token)
            if !flushResult.quarantined.isEmpty {
                applyQuarantinedOutboxItems(flushResult.quarantined)
                hotCacheBaseline = hotCache.loadSnapshot()
            }
            if !flushResult.flushed.isEmpty {
                let liveFlushed = await reconcileFlushedOutboxItems(flushResult.flushed, baseURL: baseURL, token: token)
                if !liveFlushed.isEmpty {
                    applyFlushedOutboxItems(liveFlushed)
                    hotCacheBaseline = hotCache.loadSnapshot()
                }
            }
            let pending = try pendingRemoteDeletes.load()
            deletedClipIDs.formUnion(pending)
            try await pendingRemoteDeletes.drain(pending, using: memosClient, baseURL: baseURL, token: token)
            let fetchedCards: [RewindCard]
            if includeLibrary {
                let repository = SnippetRepository(
                    provider: MemosCredentialProvider(paths: paths, environment: environment)
                        .fixed(MemosCredentialContext(baseURL: baseURL, resolution: .resolved(token))),
                    client: memosClient
                )
                guard let snapshot = try await refreshLibrarySnapshot(using: repository, updateHotCache: false) else { return }
                if case .offlineFallback(let reason) = snapshot.resolution {
                    throw RewindError.networkFailure(reason)
                }
                fetchedCards = snapshot.hotCards
            } else {
                fetchedCards = try await memosClient.listHotClips(baseURL: baseURL, token: token)
            }
            guard canPublishRefresh(ticket) else { return }
            cards = try commitRemoteHotCacheRefresh(fetchedCards, replacing: hotCacheBaseline)
            if focusedCardID == nil {
                focusedCardID = cards.first?.id
            }
            reconcilePendingDeleteConfirmation()
            reconcileConversationDraftState()
            invalidateAndReconcileCardDetailsAfterRefresh()
        } catch {
            guard canPublishRefresh(ticket) else { return }
            mergeLocalCardsAfterRefresh()
            reconcilePendingDeleteConfirmation()
            reconcileConversationDraftState()
            reconcileInspectedCardVisibility()
            pruneRemovedCardDetails()
            setBanner(.syncFailedShowingLocal, isError: true)
        }
    }

    private func reuseFreshHUDLibrary() -> Bool {
        // Leave all queued writes and deletes to the usual flush/drain path.
        guard !hudCacheNeedsRemoteRefresh,
              outbox.loadEntries().isEmpty, (try? pendingRemoteDeletes.load().isEmpty) == true,
              let baseURL = paths.resolveMemosBaseURL(environment: environment),
              let token = KeychainTokenStore.resolveToken(environment: environment),
              let entry = LibraryCache(fileURL: paths.libraryCacheFileURL).loadFresh(baseURL: baseURL, token: token)
        else { return false }
        guard canPublishLocalCards(matchingRevision: localCardsRevision) else { return true }

        let records = entry.snippets.filter { !deletedClipIDs.contains($0.id) }
        let cutoff = Date().addingTimeInterval(-RewindCard.hotWindowSeconds)
        let hot = records.filter {
            $0.createdAt >= cutoff && $0.status != .synthesized && !archivedClipIDs.contains($0.id)
        }
        // Keep the original wire text and the existing projection on repeated opens.
        if places != entry.places { places = entry.places }
        let cardsMatchHot = cards.count == hot.count && zip(cards, hot).allSatisfy { card, record in
            card.id == record.id
                && card.verbatimText.utf8.elementsEqual(record.verbatimText.utf8)
                && !card.isOfflinePending
                && card == RewindCard(
                    from: record, rawContent: card.rawContent,
                    status: record.status == .pending ? .pending : .ready, isOfflinePending: false
                )
        }
        if libraryRecords == records, cardsMatchHot { return true }
        let existing = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        libraryRecords = records
        cards = hot.map { record in
            if let card = existing[record.id],
               card.verbatimText.utf8.elementsEqual(record.verbatimText.utf8),
               !card.isOfflinePending,
               card == RewindCard(from: record, rawContent: card.rawContent,
                                  status: record.status == .pending ? .pending : .ready, isOfflinePending: false) {
                return card
            }
            return LibraryProjector.synthesizeRewindCard(from: record)
        }
        if focusedCardID == nil { focusedCardID = cards.first?.id }
        reconcilePendingDeleteConfirmation()
        reconcileConversationDraftState()
        reconcileInspectedCardVisibility()
        pruneRemovedCardDetails()
        return true
    }

    @discardableResult
    func commitRemoteHotCacheRefresh(
        _ fetchedCards: [RewindCard],
        replacing baseline: HotCache.Snapshot
    ) throws -> [RewindCard] {
        deletedClipIDs.formUnion(try pendingRemoteDeletes.load())
        let removedIDs = deletedClipIDs.union(archivedClipIDs)
        let remoteCards = fetchedCards.filter { !removedIDs.contains($0.id) }
        let refreshedCards = Self.mergeCards(cached: remoteCards, pendingOutbox: activeOutboxEntries())
        return (try? hotCache.mergeSnapshot(
            refreshedCards,
            replacing: baseline,
            removing: removedIDs,
            preferIncomingOnConflict: false
        )) ?? refreshedCards
    }

    private func mergeLocalCardsAfterRefresh() {
        deletedClipIDs.formUnion((try? pendingRemoteDeletes.load()) ?? [])
        cards = Self.mergeCards(
            cached: cards.filter { !deletedClipIDs.contains($0.id) },
            pendingOutbox: activeOutboxEntries()
        )
    }

    func activeOutboxEntries() -> [OutboxEntry] {
        outbox.loadEntries().filter {
            !deletedClipIDs.contains($0.clientClipId) && !archivedClipIDs.contains($0.clientClipId)
        }
    }

    func removeSupersededProvisionalCard(clientClipId: String, savedID: String) {
        let ids: Set<String> = [clientClipId, savedID]
        guard cards.contains(where: { ids.contains($0.id) })
            || !checkedCardIDs.isDisjoint(with: ids) else {
            return
        }
        removeCardsFromCoordinatorState(ids)
    }

    func deleteMemoOrQueuePending(id: String, baseURL: URL, token: String) async {
        do {
            try await pendingRemoteDeletes.compensate(id: id, using: memosClient, baseURL: baseURL, token: token)
        } catch { setErrorBanner(error) }
    }

    func reconcileFlushedOutboxItems(
        _ flushed: [(clientClipId: String, card: RewindCard)],
        baseURL: URL,
        token: String
    ) async -> [(clientClipId: String, card: RewindCard)] {
        var remaining = flushed
        while true {
            var nextLive: [(clientClipId: String, card: RewindCard)] = []
            var staleDeleted: [(clientClipId: String, card: RewindCard)] = []
            for item in remaining {
                if archivedClipIDs.contains(item.clientClipId) || archivedClipIDs.contains(item.card.id) {
                    continue
                }
                if deletedClipIDs.contains(item.clientClipId) || deletedClipIDs.contains(item.card.id) {
                    staleDeleted.append(item)
                } else {
                    nextLive.append(item)
                }
            }
            guard !staleDeleted.isEmpty else {
                return nextLive
            }
            for item in staleDeleted {
                deletedClipIDs.insert(item.card.id)
                await deleteMemoOrQueuePending(id: item.card.id, baseURL: baseURL, token: token)
            }
            remaining = nextLive
        }
    }

    func applyQuarantinedOutboxItems(_ quarantined: [OutboxDeadLetterEntry]) {
        let quarantinedIDs = Set(quarantined.map(\.entry.clientClipId))
        guard !quarantinedIDs.isEmpty else { return }
        let offlinePendingIDs = Set(cards.filter { $0.isOfflinePending && quarantinedIDs.contains($0.id) }.map(\.id))
        for id in quarantinedIDs {
            if let cachedCard = hotCache.loadCards().first(where: { $0.id == id && $0.isOfflinePending }) {
                _ = try? hotCache.removeCard(id: cachedCard.id)
            }
        }
        if !offlinePendingIDs.isEmpty {
            removeCardsFromCoordinatorState(offlinePendingIDs)
        }
    }

    func applyFlushedOutboxItems(_ flushed: [(clientClipId: String, card: RewindCard)]) {
        let activeFlushed = flushed.filter {
            !deletedClipIDs.contains($0.clientClipId)
            && !deletedClipIDs.contains($0.card.id)
            && !archivedClipIDs.contains($0.clientClipId)
            && !archivedClipIDs.contains($0.card.id)
        }
        guard !activeFlushed.isEmpty else {
            reconcilePendingDeleteConfirmation()
            return
        }
        libraryRevision += 1
        hudCacheNeedsRemoteRefresh = true
        let flushedTargetIDs = Set(activeFlushed.map(\.card.id))
        for item in activeFlushed {
            if inFlightDeleteCreatedRemoteIDs[item.clientClipId] != nil {
                inFlightDeleteCreatedRemoteIDs[item.clientClipId]?.insert(item.card.id)
            }
            reconcileIDRemap(from: item.clientClipId, to: item.card.id)
            removeObsoleteLocalRecordID(item.clientClipId, replacedBy: item.card.id)
        }
        let previousCards = cards
        let pendingEntries = activeOutboxEntries()
        let flushedIDs = Set(activeFlushed.flatMap { [$0.clientClipId, $0.card.id] })
        let remappedOldIDs = Set(activeFlushed.compactMap { $0.clientClipId != $0.card.id ? $0.clientClipId : nil })
        let updated = cards.filter {
            !flushedIDs.contains($0.id)
            && !deletedClipIDs.contains($0.id)
            && !archivedClipIDs.contains($0.id)
        } + activeFlushed.map(\.card)
        cards = Self.mergeCards(cached: updated, pendingOutbox: pendingEntries)
        _ = try? hotCache.mergeSnapshot(
            cards,
            replacingCards: previousCards,
            removing: remappedOldIDs.union(deletedClipIDs).union(archivedClipIDs),
            preferIncomingOnConflict: true
        )
        try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale(removingSnippetIDs: remappedOldIDs.union(deletedClipIDs))
        if focusedCardID == nil {
            focusedCardID = cards.first?.id
        }
        reconcilePublishedCardActions()
        reconcileInspectedCardVisibility()
        if let currentInspected = inspectedCardID,
           flushedTargetIDs.contains(currentInspected),
           cachedCardDetails[currentInspected]?.isCompleteFromServer != true {
            reloadCardDetail(id: currentInspected)
        }
    }

    func syncPendingRemoteDeletesFromDisk() {
        deletedClipIDs.formUnion((try? pendingRemoteDeletes.load()) ?? [])
    }

    func mutateLibrarySnapshots(_ transform: (inout [SnippetRecord]?) -> Void) {
        libraryRevision += 1
        transform(&libraryRecords)
    }

    func canonicalSnippetID(for snippetID: String) -> String {
        var current = snippetID
        var visited: Set<String> = [current]
        while let next = remappedSnippetIDs[current], visited.insert(next).inserted {
            current = next
        }
        return current
    }

    // Visibility and generated prompt text depend on the published cards.
    // A flush must finish remapping the whole batch before filtering its IDs.
    func reconcilePublishedCardActions() {
        reconcilePendingDeleteConfirmation()
        if conversationDraft != nil || stashedEditedDraft != nil {
            reconcileConversationDraftState()
        }
    }

    @MainActor
    func reconcileIDRemap(from originalID: String, to newID: String) {
        let oldID = canonicalSnippetID(for: originalID)
        guard oldID != newID, canonicalSnippetID(for: newID) == newID else { return }
        remappedSnippetIDs[oldID] = newID
        if let tail = pendingPlacePatchTasks.removeValue(forKey: oldID), pendingPlacePatchTasks[newID] == nil {
            pendingPlacePatchTasks[newID] = tail
        }
        if checkedCardIDs.remove(oldID) != nil { checkedCardIDs.insert(newID) }
        if lockedConversationCardIDs.contains(oldID) { lockedConversationCardIDs.insert(newID) }
        if focusedCardID == oldID { focusedCardID = newID }
        if focusedRecordID == oldID { focusedRecordID = newID }
        if inspectedCardID == oldID { inspectedCardID = newID }
        if libraryFocusedClipID == oldID { libraryFocusedClipID = newID }

        if case .loading = cardDetailStates[oldID] { cancelActiveDetailTask() }
        detailTasks.cancelPreload(for: oldID)
        if let cached = cachedCardDetails.removeValue(forKey: oldID) {
            cachedCardDetails[newID] = cached
        }
        if let state = cardDetailStates.removeValue(forKey: oldID) {
            cardDetailStates[newID] = state
        }

        func mapped(_ ids: [String]) -> [String] {
            var seen: Set<String> = []
            return ids.map { $0 == oldID ? newID : $0 }.filter { seen.insert($0).inserted }
        }
        if libraryCompareBenchClipIDs.contains(oldID) {
            let bench = mapped(libraryCompareBenchClipIDs)
            libraryCompareBenchClipIDs = bench.count >= 2 ? Array(bench.prefix(4)) : []
        }
        if let picker = placePicker, picker.targetIDs.contains(oldID) {
            placePicker?.targetIDs = mapped(picker.targetIDs)
        }
        if let pending = pendingDeleteConfirmation, pending.cardIDs.contains(oldID) {
            pendingDeleteConfirmation = PendingDeleteConfirmation(cardIDs: mapped(pending.cardIDs), allOfflinePending: false)
        }
        if let draft = conversationDraft { conversationDraft?.cardIDs = mapped(draft.cardIDs) }
        if let draft = stashedEditedDraft { stashedEditedDraft?.cardIDs = mapped(draft.cardIDs) }
        try? LocalNotesStore(fileURL: paths.localNotesFileURL).remapCardID(from: oldID, to: newID)
    }

    func updateLocalCards(_ change: (inout [RewindCard]) -> Void) {
        localCardsRevision += 1
        let previousCards = cards
        change(&cards)
        let currentIDs = Set(cards.map(\.id))
        let removedIDs = Set(previousCards.map(\.id))
            .subtracting(currentIDs)
            .union(deletedClipIDs)
            .union(archivedClipIDs)
        _ = try? hotCache.mergeSnapshot(
            cards,
            replacingCards: previousCards,
            removing: removedIDs,
            preferIncomingOnConflict: true
        )
    }

    static func mergeCards(cached: [RewindCard], pendingOutbox: [OutboxEntry]) -> [RewindCard] {
        var byID: [String: RewindCard] = [:]
        for card in cached {
            byID[card.id] = card
        }
        for entry in pendingOutbox where byID[entry.clientClipId] == nil {
            if let parsed = MemosWireFormat.parseMemo(
                id: entry.clientClipId,
                rawContent: entry.memoContent,
                createdAt: entry.createdAt,
                now: max(Date(), entry.createdAt),
                isOfflinePending: true
            ) {
                byID[parsed.id] = parsed
            }
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }
}
