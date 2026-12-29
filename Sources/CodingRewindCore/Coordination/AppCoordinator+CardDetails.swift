// SPDX-License-Identifier: MIT

import Foundation

@MainActor
final class CardDetailTasks {
    fileprivate(set) var preview: Task<Void, Never>?
    fileprivate var generation: UInt64 = 0
    fileprivate(set) var bench: [String: Task<Void, Never>] = [:]

    fileprivate func cancelPreview() {
        generation &+= 1
        preview?.cancel()
        preview = nil
    }

    func cancelPreload(for id: String) {
        bench.removeValue(forKey: id)?.cancel()
    }
}

extension AppCoordinator {
    public var inspectedCard: RewindCard? {
        guard let inspectedCardID else { return nil }
        return filteredCards.first(where: { $0.id == inspectedCardID })
            ?? hudVisibleCards.first(where: { $0.id == inspectedCardID })
    }

    public func cardDetailState(for id: String) -> CardDetailLoadState {
        cardDetailStates[id] ?? .idle
    }

    public func ensureHUDCardDetailLoaded(id: String) {
        if let cached = cachedCardDetails[id], cached.isCompleteFromServer {
            if case .loaded = cardDetailStates[id] {
                return
            }
            cardDetailStates[id] = .loaded(cached)
            return
        }
        switch cardDetailStates[id] {
        case .loading, .loaded:
            return
        case .none, .idle, .failed:
            reloadCardDetail(id: id)
        }
    }

    public func toggleCardPreview(id: String) {
        if inspectedCardID == id {
            closeCardPreview()
            return
        }
        guard hudVisibleCards.contains(where: { $0.id == id }) else { return }
        dismissConversationDraft()
        if isHUDSearching || hudSection == .hot || hudSection == .allHistory {
            focusedCardID = id
        } else {
            focusedRecordID = id
        }
        inspectedCardID = id
        if let cached = cachedCardDetails[id], cached.isCompleteFromServer {
            cancelActiveDetailTask()
            cardDetailStates[id] = .loaded(cached)
            return
        }
        reloadCardDetail(id: id)
    }

    public func toggleFocusedCardPreview() {
        if inspectedCardID != nil {
            closeCardPreview()
            return
        }
        guard let targetID = hudFocusedCard?.id else { return }
        toggleCardPreview(id: targetID)
    }

    private func prepareCardDetail(
        for id: String,
        repository: inout SnippetRepository?
    ) -> (repository: SnippetRepository, plan: SnippetRepository.CardDetailPlan)? {
        let matchedRecord = (libraryRecords ?? []).first(where: { $0.id == id })
        let isOfflinePending: Bool
        if let card = cards.first(where: { $0.id == id }) {
            isOfflinePending = card.isOfflinePending
        } else if let matchedRecord {
            isOfflinePending = matchedRecord.dataOrigin == .offlinePending
        } else {
            return nil
        }
        let repo = repository ?? {
            let created = placeRepository()
            repository = created
            return created
        }()
        let plan = repo.prepareCardDetail(
            id: id, isOfflinePending: isOfflinePending, inFlightEntry: inFlightCaptureEntries[id],
            recordContext: matchedRecord?.conversationContext, recordNotes: matchedRecord?.notes ?? [],
            existingCached: cachedCardDetails[id]
        )
        return (repo, plan)
    }

    private func isCardDetailVisible(_ id: String) -> Bool {
        inspectedCardID == id || hudFocusedCard?.id == id || libraryFocusedClipID == id
            || libraryProjection.inspectedItem?.id == id || libraryCompareBenchClipIDs.contains(id)
    }

    public func reloadCardDetail(id: String) {
        var repository: SnippetRepository?
        guard let prepared = prepareCardDetail(for: id, repository: &repository) else { return }
        cancelActiveDetailTask()

        let plan = prepared.plan
        guard plan.needsRemoteFetch else {
            cachedCardDetails[id] = plan.localDetail
            cardDetailStates[id] = .loaded(plan.localDetail)
            return
        }

        cardDetailStates[id] = .loading(partial: plan.partial)
        detailTasks.generation &+= 1
        let generation = detailTasks.generation
        detailTasks.preview = Task { @MainActor [weak self] in
            do {
                let detail = try await prepared.repository.loadCardDetail(id: id, plan: plan)
                guard let self, !Task.isCancelled, self.detailTasks.generation == generation,
                      self.isCardDetailVisible(id) else { return }
                self.cachedCardDetails[id] = detail
                self.cardDetailStates[id] = .loaded(detail)
                self.detailTasks.preview = nil
            } catch {
                guard let self, !Task.isCancelled, self.detailTasks.generation == generation,
                      self.isCardDetailVisible(id) else { return }
                let message = (error as? RewindError)?.localizedDescription(in: self.language) ?? error.localizedDescription
                self.cardDetailStates[id] = .failed(partial: plan.partial, message: message)
                self.detailTasks.preview = nil
            }
        }
    }

    func preloadBenchCardDetails(ids: [String]) {
        let activeIDSet = Set(ids)
        for (existingID, task) in detailTasks.bench where !activeIDSet.contains(existingID) {
            task.cancel()
            detailTasks.bench.removeValue(forKey: existingID)
        }
        guard !ids.isEmpty else { return }
        var repository: SnippetRepository?

        for id in ids {
            if cachedCardDetails[id]?.isCompleteFromServer == true || detailTasks.bench[id] != nil { continue }
            guard let prepared = prepareCardDetail(for: id, repository: &repository) else { continue }
            guard prepared.plan.needsRemoteFetch else {
                cachedCardDetails[id] = prepared.plan.localDetail
                cardDetailStates[id] = .loaded(prepared.plan.localDetail)
                continue
            }
            detailTasks.bench[id] = Task { @MainActor [weak self] in
                defer { self?.detailTasks.bench.removeValue(forKey: id) }
                guard let detail = try? await prepared.repository.loadCardDetail(id: id, plan: prepared.plan),
                      let self, !Task.isCancelled, self.libraryCompareBenchClipIDs.contains(id) else { return }
                self.cachedCardDetails[id] = detail
                self.cardDetailStates[id] = .loaded(detail)
            }
        }
    }

    public func closeCardPreview() {
        cancelActiveDetailTask()
        if inspectedCardID != nil {
            inspectedCardID = nil
        }
    }

    public func dismissTransientHUDState() {
        cancelActiveDetailTask()
        if pendingDeleteConfirmation != nil {
            pendingDeleteConfirmation = nil
        }
        dismissConversationDraft()
        if inspectedCardID != nil {
            inspectedCardID = nil
        }
        placePicker = nil
    }

    func cancelActiveDetailTask() {
        detailTasks.cancelPreview()
        for (id, state) in cardDetailStates {
            if case .loading(let partial) = state {
                cardDetailStates[id] = partial.map { .loaded($0) } ?? .idle
            }
        }
    }

    func reconcileInspectedCardVisibility() {
        guard let currentInspected = inspectedCardID else { return }
        if !hudVisibleCards.contains(where: { $0.id == currentInspected }) {
            closeCardPreview()
        }
    }

    func pruneRemovedCardDetails() {
        var validIDs = Set(cards.map(\.id))
        validIDs.formUnion((libraryRecords ?? []).map(\.id))
        for key in Array(cachedCardDetails.keys) where !validIDs.contains(key) {
            cachedCardDetails.removeValue(forKey: key)
        }
        for key in Array(cardDetailStates.keys) where !validIDs.contains(key) {
            cardDetailStates.removeValue(forKey: key)
        }
    }

    func invalidateAndReconcileCardDetailsAfterRefresh() {
        reconcileInspectedCardVisibility()
        reconcileCompareBenchClipIDs()
        pruneRemovedCardDetails()
        let preservedIDs = Set([inspectedCardID, libraryFocusedClipID].compactMap { $0 } + libraryCompareBenchClipIDs)
        guard !preservedIDs.isEmpty else {
            cachedCardDetails.removeAll()
            cardDetailStates.removeAll()
            return
        }
        for key in Array(cachedCardDetails.keys) where !preservedIDs.contains(key) {
            cachedCardDetails.removeValue(forKey: key)
        }
        for key in Array(cardDetailStates.keys) where !preservedIDs.contains(key) {
            cardDetailStates.removeValue(forKey: key)
        }
        if let currentInspected = inspectedCardID {
            reloadCardDetail(id: currentInspected)
        } else if let focused = libraryFocusedClipID {
            reloadCardDetail(id: focused)
        }
    }
}
