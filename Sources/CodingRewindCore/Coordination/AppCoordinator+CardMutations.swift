// SPDX-License-Identifier: MIT

import Foundation

extension AppCoordinator {
    public func requestDeleteCards(ids: [String], bypassConfirmation: Bool = false) async {
        guard let targets = prepareCardMutationTargets(ids: ids) else { return }
        if !bypassConfirmation {
            pendingDeleteConfirmation = PendingDeleteConfirmation(
                cardIDs: targets.map(\.id),
                allOfflinePending: targets.allSatisfy(\.isOfflinePending)
            )
            return
        }

        pendingDeleteConfirmation = nil
        isMutatingCards = true
        defer { isMutatingCards = false }

        let repository = placeRepository()
        var deletedCount = 0
        var failedCount = 0
        var lastError: (any Error)?

        for card in targets {
            inFlightDeleteCreatedRemoteIDs[card.id] = []
            do {
                _ = try await repository.deleteSnippet(id: card.id, isOfflinePending: card.isOfflinePending)
                var lateRemoteIDs = inFlightDeleteCreatedRemoteIDs.removeValue(forKey: card.id) ?? []
                let baseRemovedIDs: Set<String> = [card.id, canonicalSnippetID(for: card.id)]
                for entry in outbox.loadEntries() where baseRemovedIDs.contains(entry.clientClipId) {
                    if let remoteMemoID = entry.remoteMemoID {
                        lateRemoteIDs.insert(remoteMemoID)
                    }
                }
                let removedIDs = baseRemovedIDs.union(lateRemoteIDs)
                deletedClipIDs.formUnion(removedIDs)
                let localNotes = LocalNotesStore(fileURL: paths.localNotesFileURL)
                for removedID in removedIDs {
                    _ = try? outbox.removeEntry(clientClipId: removedID)
                    _ = try? hotCache.removeCard(id: removedID)
                    _ = try? localNotes.removeNotes(for: removedID)
                }
                try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale(removingSnippetIDs: removedIDs)
                removeCardsFromCoordinatorState(removedIDs)
                if !lateRemoteIDs.isEmpty {
                    if let baseURL = paths.resolveMemosBaseURL(environment: environment),
                       let token = KeychainTokenStore.resolveToken(environment: environment) {
                        for remoteID in lateRemoteIDs.sorted() {
                            await deleteMemoOrQueuePending(id: remoteID, baseURL: baseURL, token: token)
                        }
                    } else {
                        for remoteID in lateRemoteIDs.sorted() {
                            try? pendingRemoteDeletes.record(remoteID)
                        }
                    }
                }
                deletedCount += 1
            } catch RewindError.missingCredentials where !card.isOfflinePending {
                inFlightDeleteCreatedRemoteIDs.removeValue(forKey: card.id)
                failedCount += 1
            } catch {
                inFlightDeleteCreatedRemoteIDs.removeValue(forKey: card.id)
                lastError = error
                failedCount += 1
            }
        }

        if failedCount == 0 {
            setBanner(.deletedClips(count: deletedCount), isError: false)
        } else if deletedCount > 0 {
            setBanner(.partialDeleteClipsFailure(succeeded: deletedCount, failed: failedCount), isError: true)
        } else if let lastError {
            setErrorBanner(lastError)
        } else {
            setBanner(.deleteCardBlockedOfflineOrUnconfigured, isError: true)
        }
    }

    public func requestDeleteTargetCards(bypassConfirmation: Bool = false) async {
        await requestDeleteCards(ids: targetActionCardIDs, bypassConfirmation: bypassConfirmation)
    }

    public func confirmPendingDelete() async {
        guard let pending = pendingDeleteConfirmation else { return }
        await requestDeleteCards(ids: pending.cardIDs, bypassConfirmation: true)
    }

    func configuredArchiveRepository() -> SnippetRepository? {
        guard paths.resolveMemosBaseURL(environment: environment) != nil else { return nil }
        let repository = placeRepository()
        return repository.hasRemoteCredentials ? repository : nil
    }

    func archiveRemoteCard(
        id: String, using repository: SnippetRepository, pendingCapture: OutboxEntry?
    ) async throws -> SnippetRecord {
        let targetID = canonicalSnippetID(for: id)
        let (archived, deliveredCapture) = try await repository.archiveSnippet(id: targetID, pendingCapture: pendingCapture)
        reconcileIDRemap(from: id, to: archived.id)
        archivedClipIDs.formUnion([id, archived.id])
        if let deliveredCapture { try? outbox.removeEntry(matching: deliveredCapture) }
        return archived
    }

    public func archiveCards(ids: [String]) async {
        guard let targets = prepareCardMutationTargets(ids: ids) else { return }
        pendingDeleteConfirmation = nil

        guard let repository = configuredArchiveRepository() else {
            setBanner(.archiveCardBlockedOfflineOrUnconfigured, isError: true)
            return
        }

        isMutatingCards = true
        defer { isMutatingCards = false }

        var archivedCount = 0
        var failedCount = 0
        var lastError: (any Error)?

        for card in targets {
            do {
                let pendingCapture = inFlightCaptureEntries[card.id] ?? (card.isOfflinePending && !card.rawContent.isEmpty ? OutboxEntry(
                    clientClipId: card.id, memoContent: card.rawContent, commentContent: nil, createdAt: card.createdAt
                ) : nil)
                let archived = try await archiveRemoteCard(id: card.id, using: repository, pendingCapture: pendingCapture)
                let removedIDs: Set<String> = [card.id, archived.id]
                _ = try? hotCache.removeCard(id: card.id)
                storeArchivedSnippet(archived, matchingID: card.id)
                if archived.id != card.id {
                    _ = try? hotCache.removeCard(id: archived.id)
                    removeObsoleteLocalRecordID(card.id, replacedBy: archived.id)
                }
                removeCardsFromCoordinatorState(removedIDs)
                archivedCount += 1
            } catch {
                lastError = error
                failedCount += 1
            }
        }

        if failedCount == 0 {
            setBanner(.archivedClips(count: archivedCount), isError: false)
        } else if archivedCount > 0 {
            setBanner(.partialArchiveClipsFailure(succeeded: archivedCount, failed: failedCount), isError: true)
        } else if let lastError {
            setErrorBanner(lastError)
        }
    }

    public func archiveTargetCards() async {
        await archiveCards(ids: targetActionCardIDs)
    }

    public func markCardSynthesized(_ card: RewindCard) async {
        await archiveCards(ids: [card.id])
    }

    func prepareCardMutationTargets(ids: [String]) -> [RewindCard]? {
        guard !isMutatingCards else { return nil }
        let requested = Set(ids)
        var seen: Set<String> = []
        let targets = resolvableCardsForHandoff().filter { requested.contains($0.id) && seen.insert($0.id).inserted }
        guard !targets.isEmpty else {
            pendingDeleteConfirmation = nil
            return nil
        }
        if targets.contains(where: { lockedConversationCardIDs.contains($0.id) }) {
            pendingDeleteConfirmation = nil
            setBanner(.cardsLockedByActiveConversation, isError: true)
            return nil
        }
        return targets
    }

    func removeCardsFromCoordinatorState(_ removedIDs: Set<String>) {
        let previousFilteredIDs = filteredCards.map(\.id)
        checkedCardIDs.subtract(removedIDs)
        for removedID in removedIDs {
            cachedCardDetails.removeValue(forKey: removedID)
            if cardDetailStates[removedID] != nil {
                cardDetailStates.removeValue(forKey: removedID)
            }
        }
        if let currentInspected = inspectedCardID, removedIDs.contains(currentInspected) {
            closeCardPreview()
        }
        let updateRecords: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.compactMap { record in
                if self.deletedClipIDs.contains(record.id) {
                    return nil
                }
                if removedIDs.contains(record.id) && !self.archivedClipIDs.contains(record.id) {
                    return nil
                }
                return record
            }
        }
        mutateLibrarySnapshots { library in
            library = library.map(updateRecords)
        }
        updateLocalCards { $0.removeAll { removedIDs.contains($0.id) } }
        focusedCardID = nextFocusedCardID(afterRemoving: removedIDs, previousFilteredIDs: previousFilteredIDs)
        if let currentLibraryFocused = libraryFocusedClipID, removedIDs.contains(currentLibraryFocused) {
            let visibleIDs = libraryProjection.visibleItems.map(\.id)
            libraryFocusedClipID = visibleIDs.first(where: { !removedIDs.contains($0) }) ?? visibleIDs.first
        }
        reconcileCompareBenchClipIDs()
        reconcilePendingDeleteConfirmation()
        reconcileConversationDraftState()
    }

    private func nextFocusedCardID(
        afterRemoving removedIDs: Set<String>,
        previousFilteredIDs: [String]
    ) -> String? {
        guard let currentFocused = focusedCardID else { return nil }
        guard removedIDs.contains(currentFocused) else {
            return cards.contains(where: { $0.id == currentFocused }) ? currentFocused : filteredCards.first?.id
        }
        let currentFilteredSet = Set(filteredCards.map(\.id))
        if let oldIndex = previousFilteredIDs.firstIndex(of: currentFocused) {
            if let after = previousFilteredIDs[(oldIndex + 1)...].first(where: { !removedIDs.contains($0) && currentFilteredSet.contains($0) }) {
                return after
            }
            if let before = previousFilteredIDs[..<oldIndex].last(where: { !removedIDs.contains($0) && currentFilteredSet.contains($0) }) {
                return before
            }
        }
        return filteredCards.first?.id
    }
}
