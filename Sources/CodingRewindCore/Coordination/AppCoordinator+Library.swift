// SPDX-License-Identifier: MIT

import Foundation

struct LibraryBaseKey: Equatable, Sendable {
    let libraryRevision: Int
    let cardsRevision: UInt64
    let libraryRecordsRevision: UInt64
    let placesRevision: UInt64
    var cardDetailsRevision: UInt64
    let archivedClipIDsRevision: UInt64
    let minuteBucket: Int64
}

struct LibraryScopedKey: Equatable {
    let baseVersion: Int
    let scope: LibraryScope
    let searchText: String
}

struct LibraryProjectionCacheKey: Equatable {
    let scopedVersion: Int
    let cardDetailStatesRevision: UInt64
    let compareBenchRevision: UInt64
    let focusedClipID: String?
    let triagedInSessionCount: Int
}

extension AppCoordinator {
    var projectionCacheEnabled: Bool {
        guard ProcessInfo.processInfo.environment["CODING_REWIND_NO_PROJECTION_SPLIT_CACHE"] == "1" else { return true }
        cachedBase = nil
        cachedScope = nil
        cachedLibraryProjectionEntry = nil
        hudCache = HUDProjectionCache()
        return false
    }

    // A first detail load with no context can only remove open/expiring tensions.
    private func addingDetails(to key: LibraryBaseKey) -> LibraryProjector.Corpus? {
        guard let cachedBase, cachedCardDetails.count > cachedBase.details.count else { return nil }
        var previous = cachedBase.key
        previous.cardDetailsRevision = key.cardDetailsRevision
        guard previous == key, cachedBase.details.allSatisfy({ cachedCardDetails[$0.key] == $0.value }) else { return nil }
        var base = cachedBase.value
        var resolved = Set<String>()
        for (id, detail) in cachedCardDetails where cachedBase.details[id] == nil {
            guard detail.context == nil else { return nil }
            if detail.notes.isEmpty { continue }
            let kinds = base.tensionKindsByClipID[id] ?? []
            if kinds.contains(.openQuestion) || kinds.contains(.expiringHot) { resolved.insert(id) }
            base.effectiveNotesByID[id] = SnippetNote.merged(detail.notes + (base.effectiveNotesByID[id] ?? []))
        }
        base.resolveNotedTensions(resolved)
        return base
    }

    public var libraryProjection: LibraryWorkspaceProjection {
        // Touch observable collections in O(1) so observation registers dependencies
        // even on cache hits, while using monotonic revision counters for O(1) cache lookup.
        _ = cards.count
        _ = libraryRecords?.count
        _ = places.count
        _ = cardDetailStates.count
        _ = archivedClipIDs.count
        _ = libraryCompareBenchClipIDs.count

        let now = Date()
        guard projectionCacheEnabled else {
            libraryProjectionComputeCount &+= 1
            libraryScopedVersion &+= 1
            return LibraryProjector.project(
                hotCards: cards, libraryRecords: libraryRecords ?? [], activePlaces: activePlaces,
                cachedDetails: cachedCardDetails, detailStates: cardDetailStates, scope: libraryScope,
                searchText: librarySearchText, focusedClipID: libraryFocusedClipID,
                triagedInSessionCount: triagedInSessionCount, archivedClipIDs: archivedClipIDs,
                compareBenchClipIDs: libraryCompareBenchClipIDs, now: now)
        }
        let baseKey = LibraryBaseKey(
            libraryRevision: libraryRevision,
            cardsRevision: cardsProjectionRevision,
            libraryRecordsRevision: libraryRecordsProjectionRevision,
            placesRevision: placesProjectionRevision,
            cardDetailsRevision: cardDetailsProjectionRevision,
            archivedClipIDsRevision: archivedClipIDsProjectionRevision,
            minuteBucket: Int64(floor(now.timeIntervalSince1970 / 60.0))
        )
        let base: LibraryProjector.Corpus
        if let cachedBase, cachedBase.key == baseKey {
            base = cachedBase.value
        } else {
            let updated = addingDetails(to: baseKey)
            base = updated ?? LibraryProjector.buildBase(
                hotCards: cards, libraryRecords: libraryRecords ?? [], activePlaces: places,
                cachedDetails: cachedCardDetails, archivedClipIDs: archivedClipIDs, now: now)
            cachedBase = (baseKey, base, cachedCardDetails)
            libraryBaseProjectionComputeCount &+= 1
            if updated != nil, let cachedScope, cachedScope.key.searchText.isEmpty, cachedScope.key.scope != .tensions {
                let key = LibraryScopedKey(baseVersion: libraryBaseProjectionComputeCount,
                                           scope: cachedScope.key.scope, searchText: "")
                var value = cachedScope.value
                value.visibleTensions = base.graphAnalysis.tensions
                self.cachedScope = (key, value)
                cachedLibraryProjectionEntry = nil
            }
        }
        let scopeKey = LibraryScopedKey(baseVersion: libraryBaseProjectionComputeCount,
                                        scope: libraryScope, searchText: librarySearchText)
        let scoped: LibraryProjector.Scoped
        if let cachedScope, cachedScope.key == scopeKey {
            scoped = cachedScope.value
        } else {
            scoped = LibraryProjector.filter(base, scope: scopeKey.scope, searchText: scopeKey.searchText)
            cachedScope = (scopeKey, scoped)
            libraryScopedVersion &+= 1
        }
        let key = LibraryProjectionCacheKey(
            scopedVersion: libraryScopedVersion,
            cardDetailStatesRevision: cardDetailStatesProjectionRevision,
            compareBenchRevision: compareBenchProjectionRevision,
            focusedClipID: libraryFocusedClipID,
            triagedInSessionCount: triagedInSessionCount
        )
        if let cached = cachedLibraryProjectionEntry, cached.key == key {
            return cached.projection
        }
        libraryProjectionComputeCount &+= 1
        let computed = LibraryProjector.compose(
            base, scoped, cachedDetails: cachedCardDetails, detailStates: cardDetailStates,
            focusedClipID: key.focusedClipID, triagedInSessionCount: key.triagedInSessionCount,
            compareBenchClipIDs: libraryCompareBenchClipIDs)
        cachedLibraryProjectionEntry = (key, computed)
        return computed
    }

    var allKnownClipIDs: Set<String> {
        var ids = Set(cards.map(\.id))
        ids.formUnion((libraryRecords ?? []).map(\.id))
        ids.subtract(deletedClipIDs)
        return ids
    }

    func reconcileCompareBenchClipIDs() {
        guard !libraryCompareBenchClipIDs.isEmpty else { return }
        let known = allKnownClipIDs
        var seen: Set<String> = []
        var remaining: [String] = []
        for rawID in libraryCompareBenchClipIDs {
            let resolved = canonicalSnippetID(for: rawID)
            if known.contains(resolved), seen.insert(resolved).inserted {
                remaining.append(resolved)
            }
        }
        libraryCompareBenchClipIDs = remaining.count >= 2 ? Array(remaining.prefix(4)) : []
    }

    private func ensureCompareBenchDetailsLoaded(for ids: [String]) {
        preloadBenchCardDetails(ids: ids)
    }

    public func refreshLibraryWorkspace() async {
        await refresh(includeLibrary: true)
        ensureLibraryInspectedDetailLoaded()
    }

    public func ensureLibraryInspectedDetailLoaded() {
        guard let item = libraryProjection.inspectedItem else { return }
        switch cardDetailStates[item.id] {
        case .none, .idle, .failed:
            reloadCardDetail(id: item.id)
        case .loading, .loaded:
            break
        }
    }

    public func handleLibraryIntent(_ intent: LibraryUserIntent) async {
        switch intent {
        case .selectScope(let scope):
            libraryScope = scope
            pendingDeleteConfirmation = nil
            if case .place(let ref) = scope {
                await loadPlaceRecords(ref)
            }
            libraryFocusedClipID = libraryProjection.visibleItems.first?.id
            ensureLibraryInspectedDetailLoaded()

        case .setLayoutMode(let mode):
            libraryLayoutMode = mode

        case .focusClip(let id):
            if let id {
                let currentVisible = libraryProjection.visibleItems.contains { $0.id == id }
                if !currentVisible {
                    if let targetRecord = (libraryRecords ?? []).first(where: { $0.id == id }) {
                        libraryScope = targetRecord.status == .synthesized ? .archived : .all
                    } else if cards.contains(where: { $0.id == id }) {
                        libraryScope = .all
                    }
                }
            }
            libraryFocusedClipID = id
            if id != nil {
                ensureLibraryInspectedDetailLoaded()
            }

        case .stepFocus(let delta):
            let items = libraryProjection.visibleItems
            guard !items.isEmpty else {
                libraryFocusedClipID = nil
                return
            }
            let currentID = libraryFocusedClipID ?? libraryProjection.inspectedItem?.id
            let nextIndex: Int
            if let currentID, let currentIndex = items.firstIndex(where: { $0.id == currentID }) {
                nextIndex = min(max(currentIndex + delta, 0), items.count - 1)
            } else {
                nextIndex = delta < 0 ? items.count - 1 : 0
            }
            libraryFocusedClipID = items[nextIndex].id
            ensureLibraryInspectedDetailLoaded()

        case .toggleChecked(let id):
            guard !isCardLocked(id) else {
                setBanner(.cardsLockedByActiveConversation, isError: true)
                return
            }
            toggleCheck(for: id)

        case .clearChecked:
            pendingDeleteConfirmation = nil
            checkedCardIDs.removeAll()

        case .acceptSuggestedPlaces(let clipID, let refs, let advanceFocus):
            guard !refs.isEmpty else { return }
            let visibleBefore = advanceFocus ? libraryProjection.visibleItems.map(\.id) : []
            let revisionBefore = libraryRevision
            let succeeded = await applyPlacePatch(SnippetMetadataPatch(addTags: refs.map(\.tag)), to: clipID)
            guard succeeded, libraryRevision != revisionBefore else { return }
            triagedInSessionCount += 1
            if advanceFocus {
                let visibleAfter = libraryProjection.visibleItems.map(\.id)
                let visibleAfterSet = Set(visibleAfter)
                var nextFocusID: String?
                if let oldIndex = visibleBefore.firstIndex(of: clipID) {
                    nextFocusID = visibleBefore[(oldIndex + 1)...].first { $0 != clipID && visibleAfterSet.contains($0) }
                        ?? visibleBefore[..<oldIndex].last { $0 != clipID && visibleAfterSet.contains($0) }
                }
                libraryFocusedClipID = nextFocusID ?? visibleAfter.first
                ensureLibraryInspectedDetailLoaded()
            }

        case .openPlacePicker(let clipIDs):
            guard !clipIDs.isEmpty else { return }
            if clipIDs.count == 1 {
                libraryFocusedClipID = clipIDs[0]
            }
            _ = openPlacePicker(for: clipIDs)

        case .removePlace(let clipID, let ref):
            await removePlace(ref, from: clipID)

        case .addLink(let sourceID, let targetID, let kind, let rationale):
            let canonicalSource = canonicalSnippetID(for: sourceID)
            let canonicalTarget = canonicalSnippetID(for: targetID)
            guard !canonicalSource.isEmpty, !canonicalTarget.isEmpty, canonicalSource != canonicalTarget else {
                return
            }
            let cleanedRationale = SnippetLink.sanitizeRationale(rationale)
            _ = await updateSnippetMetadata(
                id: canonicalSource,
                patch: SnippetMetadataPatch(addLinks: [
                    SnippetLink(kind: kind, targetID: canonicalTarget, rationale: cleanedRationale)
                ])
            )

        case .removeLink(let sourceID, let targetID, let kind):
            _ = await updateSnippetMetadata(
                id: sourceID,
                patch: SnippetMetadataPatch(removeLinks: [SnippetLinkRemoval(kind: kind, targetID: targetID)])
            )

        case .openCompareBench(let ids):
            let known = allKnownClipIDs
            var seen: Set<String> = []
            var resolved: [String] = []
            for rawID in ids {
                let id = canonicalSnippetID(for: rawID)
                guard known.contains(id), seen.insert(id).inserted else { continue }
                resolved.append(id)
                if resolved.count == 4 { break }
            }
            if resolved.count >= 2 {
                libraryCompareBenchClipIDs = resolved
                ensureCompareBenchDetailsLoaded(for: resolved)
            }

        case .closeCompareBench:
            libraryCompareBenchClipIDs = []
            preloadBenchCardDetails(ids: [])

        case .addToCompareBench(let rawID):
            let known = allKnownClipIDs
            let id = canonicalSnippetID(for: rawID)
            guard known.contains(id) else { return }
            if libraryCompareBenchClipIDs.isEmpty {
                if let focusedRaw = libraryFocusedClipID ?? libraryProjection.inspectedItem?.id {
                    let focused = canonicalSnippetID(for: focusedRaw)
                    if focused != id, known.contains(focused) {
                        libraryCompareBenchClipIDs = [focused, id]
                        ensureCompareBenchDetailsLoaded(for: libraryCompareBenchClipIDs)
                    }
                }
            } else if !libraryCompareBenchClipIDs.contains(id), libraryCompareBenchClipIDs.count < 4 {
                libraryCompareBenchClipIDs.append(id)
                ensureCompareBenchDetailsLoaded(for: [id])
            }

        case .removeFromCompareBench(let rawID):
            let canonicalID = canonicalSnippetID(for: rawID)
            let remaining = libraryCompareBenchClipIDs.filter { $0 != rawID && $0 != canonicalID }
            libraryCompareBenchClipIDs = remaining.count >= 2 ? remaining : []
            preloadBenchCardDetails(ids: libraryCompareBenchClipIDs)

        case .createSynthesisClip(let title, let text, let role, let sourceClipIDs):
            await createLibrarySynthesisClip(
                title: title,
                text: text,
                role: role,
                sourceClipIDs: sourceClipIDs
            )

        case .archiveClips(let ids):
            await archiveLibraryClips(ids: ids)

        case .unarchiveClips(let ids):
            await unarchiveLibraryClips(ids: ids)

        case .requestDelete(let ids, let immediate):
            await requestDeleteCards(ids: ids, bypassConfirmation: immediate)

        case .appendNote(let clipID, let text):
            await appendLibraryNote(clipID: clipID, text: text)

        case .updateMetadata(let clipID, let patch):
            _ = await updateSnippetMetadata(id: clipID, patch: patch)

        case .triggerSourceAction(let item):
            _ = await openSource(
                locator: item.sourceLocator,
                fingerprint: AntigravityActionRequest.normalizedFingerprint(item.verbatimMarkdown),
                stepIndex: item.messageAnchor?.stepIndex,
                turnIndex: item.messageAnchor?.turnIndex,
                role: item.messageAnchor?.role
            )

        case .exportOriginal(let clipID):
            await exportOriginal(clipID: clipID)

        case .stageAndOpenHandoff(let clipIDs):
            guard !clipIDs.isEmpty else { return }
            checkedCardIDs = Set(clipIDs)
            _ = openConversationDraft()
        }
    }

    private func archiveLibraryClips(ids: [String]) async {
        guard !ids.isEmpty else { return }
        let hotIDSet = Set(cards.map(\.id))
        let hotIDs = ids.filter { hotIDSet.contains($0) }
        let recordOnlyIDs = ids.filter { !hotIDSet.contains($0) }

        if !hotIDs.isEmpty {
            await archiveCards(ids: hotIDs)
        }

        if !recordOnlyIDs.isEmpty {
            if recordOnlyIDs.contains(where: { isCardLocked($0) }) {
                setBanner(.cardsLockedByActiveConversation, isError: true)
            } else {
                var succeeded = 0
                var failed = 0
                var lastError: (any Error)?
                for id in recordOnlyIDs {
                    do {
                        let targetID = canonicalSnippetID(for: id)
                        let updated = try await placeRepository().updateSnippetMetadata(
                            id: targetID,
                            patch: SnippetMetadataPatch(archived: true),
                            now: Date()
                        )
                        reconcileIDRemap(from: id, to: updated.id)
                        archivedClipIDs.insert(id)
                        archivedClipIDs.insert(targetID)
                        archivedClipIDs.insert(updated.id)
                        checkedCardIDs.remove(id)
                        checkedCardIDs.remove(targetID)
                        checkedCardIDs.remove(updated.id)
                        storeArchivedSnippet(updated, matchingID: id)
                        reconcilePublishedCardActions()
                        succeeded += 1
                    } catch {
                        lastError = error
                        failed += 1
                    }
                }
                if hotIDs.isEmpty {
                    if failed == 0 && succeeded > 0 {
                        setBanner(.archivedClips(count: succeeded), isError: false)
                    } else if succeeded > 0 && failed > 0 {
                        setBanner(.partialArchiveClipsFailure(succeeded: succeeded, failed: failed), isError: true)
                    } else if let lastError {
                        setErrorBanner(lastError)
                    }
                }
            }
        }

        reconcileLibraryFocusAfterVisibilityChange()
    }

    private func unarchiveLibraryClips(ids: [String]) async {
        guard !ids.isEmpty else { return }
        var lastError: (any Error)?
        var anySucceeded = false
        for id in ids {
            do {
                let targetID = canonicalSnippetID(for: id)
                let updated = try await placeRepository().updateSnippetMetadata(
                    id: targetID,
                    patch: SnippetMetadataPatch(archived: false),
                    now: Date()
                )
                reconcileIDRemap(from: id, to: updated.id)
                archivedClipIDs.remove(id)
                archivedClipIDs.remove(targetID)
                archivedClipIDs.remove(updated.id)
                updateStoredSnippetRecord(updated, matchingID: id)
                reconcilePublishedCardActions()
                anySucceeded = true
            } catch {
                lastError = error
            }
        }
        if anySucceeded {
            await refresh()
        } else if let lastError {
            setErrorBanner(lastError)
        }
        reconcileLibraryFocusAfterVisibilityChange()
    }

    private func appendLibraryNote(clipID: String, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let resolvedClipID = canonicalSnippetID(for: clipID)
            let updated = try await placeRepository().appendSnippetNote(
                id: resolvedClipID,
                content: trimmed,
                author: nil,
                now: Date()
            )
            // Comments belong to detail state. The list snapshot only changes on ID remap.
            if resolvedClipID != updated.id {
                reconcileIDRemap(from: resolvedClipID, to: updated.id)
                let snippet = updated.withAttachments(conversationContext: nil, notes: [])
                updateStoredSnippetRecord(snippet, matchingID: resolvedClipID)
                reconcilePublishedCardActions()
            } else {
                // An older refresh must not invalidate the just-published detail.
                libraryRevision += 1
            }
            let targetID = updated.id
            let existingDetail = cachedCardDetails[targetID]
            let mergedContext = existingDetail?.context ?? updated.conversationContext
            let mergedNotes = SnippetNote.merged((existingDetail?.notes ?? []) + updated.notes)
            let isComplete = existingDetail?.isCompleteFromServer ?? (updated.dataOrigin == .remote)
            let detail = CardDetail(
                context: mergedContext,
                notes: mergedNotes,
                isCompleteFromServer: isComplete
            )
            cachedCardDetails[targetID] = detail
            cardDetailStates[targetID] = .loaded(detail)
            if isErrorBanner {
                bannerMessage = nil
                isErrorBanner = false
            }
        } catch {
            setErrorBanner(error)
        }
    }

    private func createLibrarySynthesisClip(
        title: String?,
        text: String,
        role: SnippetRole,
        sourceClipIDs: [String]
    ) async {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil

        var seenSources: Set<String> = []
        var resolvedSourceIDs: [String] = []
        for rawID in sourceClipIDs {
            let canonical = canonicalSnippetID(for: rawID)
            if !canonical.isEmpty, seenSources.insert(canonical).inserted {
                resolvedSourceIDs.append(canonical)
            }
        }

        let sharedPlaces: [PlaceRef] = {
            guard let firstID = resolvedSourceIDs.first else { return [] }
            let firstPlaces = currentPlaces(of: firstID)
            guard !firstPlaces.isEmpty else { return [] }
            var common = Set(firstPlaces)
            for otherID in resolvedSourceIDs.dropFirst() {
                common.formIntersection(currentPlaces(of: otherID))
                if common.isEmpty { return [] }
            }
            var seen: Set<PlaceRef> = []
            return firstPlaces.filter { common.contains($0) && seen.insert($0).inserted }
        }()

        let input = SnippetCreateInput(
            text: trimmedText,
            title: cleanedTitle,
            tags: sharedPlaces.map(\.tag),
            role: role,
            links: resolvedSourceIDs.map { SnippetLink(kind: .derivesFrom, targetID: $0, rationale: nil) },
            sourcePlatform: "macos",
            sourceTitle: language == .zhHans ? "资料库综合" : "Library Synthesis"
        )

        do {
            let created = try await placeRepository().createSnippet(input, now: Date())
            mutateLibrarySnapshots { library in
                if var existing = library {
                    if !existing.contains(where: { $0.id == created.id }) {
                        existing.insert(created, at: 0)
                    }
                    library = existing
                } else {
                    library = [created]
                }
            }
            let newCard = hotCache.loadCards().first(where: { $0.id == created.id })
                ?? LibraryProjector.synthesizeRewindCard(from: created)
            updateLocalCards { cards in
                cards.removeAll { $0.id == created.id }
                cards = Self.mergeCards(cached: cards + [newCard], pendingOutbox: [])
            }
            libraryFocusedClipID = created.id
            if isErrorBanner {
                bannerMessage = nil
                isErrorBanner = false
            }
        } catch {
            setErrorBanner(error)
        }
    }

    func removeObsoleteLocalRecordID(_ oldID: String, replacedBy newID: String) {
        guard oldID != newID else { return }
        mutateLibrarySnapshots { library in
            library = library?.filter { $0.id != oldID }
        }
    }

    func storeArchivedSnippet(_ archived: SnippetRecord, matchingID originalID: String) {
        let detail = cachedCardDetails[archived.id] ?? cachedCardDetails[originalID]
        func replace(in records: [SnippetRecord]) -> [SnippetRecord] {
            let existing = records.first { $0.id == archived.id } ?? records.first { $0.id == originalID }
            guard let existing else { return records }
            let merged = archived.withAttachments(
                conversationContext: archived.conversationContext ?? detail?.context ?? existing.conversationContext,
                notes: SnippetNote.merged(archived.notes + (detail?.notes ?? []) + existing.notes)
            )
            return records.compactMap { record in
                if record.id == existing.id { return merged }
                return record.id == originalID ? nil : record
            }
        }
        mutateLibrarySnapshots { library in
            library = library.map(replace)
        }
    }

    private func updateStoredSnippetRecord(_ updated: SnippetRecord, matchingID originalID: String) {
        let replaceIn: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.map { ($0.id == originalID || $0.id == updated.id) ? updated : $0 }
        }
        mutateLibrarySnapshots { library in
            library = library.map(replaceIn)
        }
    }

    func reconcileLibraryFocusAfterVisibilityChange() {
        let visibleIDs = libraryProjection.visibleItems.map(\.id)
        if let focused = libraryFocusedClipID, !visibleIDs.contains(focused) {
            libraryFocusedClipID = visibleIDs.first
        } else if libraryFocusedClipID == nil {
            libraryFocusedClipID = visibleIDs.first
        }
        ensureLibraryInspectedDetailLoaded()
    }
}
