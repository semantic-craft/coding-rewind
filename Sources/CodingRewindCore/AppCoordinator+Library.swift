// SPDX-License-Identifier: MIT

import Foundation

extension AppCoordinator {
    public var libraryProjection: LibraryWorkspaceProjection {
        LibraryProjector.project(
            hotCards: cards,
            libraryRecords: libraryRecords ?? [],
            placeRecords: placeRecords,
            activePlaces: activePlaces,
            cachedDetails: cachedCardDetails,
            detailStates: cardDetailStates,
            scope: libraryScope,
            searchText: librarySearchText,
            focusedClipID: libraryFocusedClipID,
            triagedInSessionCount: triagedInSessionCount,
            archivedClipIDs: archivedClipIDs,
            compareBenchClipIDs: libraryCompareBenchClipIDs
        )
    }

    var allKnownClipIDs: Set<String> {
        var ids = Set(cards.map(\.id))
        ids.formUnion((libraryRecords ?? []).map(\.id))
        ids.formUnion(placeRecords.map(\.id))
        ids.subtract(deletedClipIDs)
        return ids
    }

    func remapCompareBenchClipID(from oldID: String, to newID: String) {
        guard oldID != newID, !libraryCompareBenchClipIDs.isEmpty else { return }
        var seen: Set<String> = []
        var updated: [String] = []
        for id in libraryCompareBenchClipIDs {
            let resolved = (id == oldID) ? newID : id
            if seen.insert(resolved).inserted {
                updated.append(resolved)
            }
        }
        libraryCompareBenchClipIDs = updated.count >= 2 ? Array(updated.prefix(4)) : []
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
            } else if case .place = hudSection {
            } else {
                placeRecords = []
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
                        if updated.id != targetID {
                            recordSnippetIDRemap(from: targetID, to: updated.id)
                        }
                        if updated.id != id {
                            recordSnippetIDRemap(from: id, to: updated.id)
                        }
                        archivedClipIDs.insert(id)
                        archivedClipIDs.insert(targetID)
                        archivedClipIDs.insert(updated.id)
                        checkedCardIDs.remove(id)
                        checkedCardIDs.remove(targetID)
                        checkedCardIDs.remove(updated.id)
                        updateStoredSnippetRecord(updated, matchingID: id)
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
                if updated.id != targetID {
                    recordSnippetIDRemap(from: targetID, to: updated.id)
                }
                if updated.id != id {
                    recordSnippetIDRemap(from: id, to: updated.id)
                }
                archivedClipIDs.remove(id)
                archivedClipIDs.remove(targetID)
                archivedClipIDs.remove(updated.id)
                updateStoredSnippetRecord(updated, matchingID: id)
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
            if updated.id != resolvedClipID {
                recordSnippetIDRemap(from: resolvedClipID, to: updated.id)
                remapCompareBenchClipID(from: resolvedClipID, to: updated.id)
            }
            if updated.id != clipID {
                recordSnippetIDRemap(from: clipID, to: updated.id)
                remapCardDetailState(from: clipID, to: updated.id)
                remapCompareBenchClipID(from: clipID, to: updated.id)
                if checkedCardIDs.remove(clipID) != nil {
                    checkedCardIDs.insert(updated.id)
                }
                if focusedCardID == clipID {
                    focusedCardID = updated.id
                }
            }
            updateStoredSnippetRecord(updated, matchingID: clipID)
            let targetID = updated.id
            let existingDetail = cachedCardDetails[targetID]
            let mergedContext = existingDetail?.context ?? updated.conversationContext
            let mergedNotes = LocalNotesStore.sortAndDeduplicate((existingDetail?.notes ?? []) + updated.notes)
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
            mutateLibrarySnapshots { library, place in
                if var existing = library {
                    if !existing.contains(where: { $0.id == created.id }) {
                        existing.insert(created, at: 0)
                    }
                    library = existing
                } else {
                    library = [created]
                }
                if case .place(let activeRef) = libraryScope,
                   created.places.contains(activeRef),
                   !place.contains(where: { $0.id == created.id }) {
                    place.insert(created, at: 0)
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
        recordSnippetIDRemap(from: oldID, to: newID)
        mutateLibrarySnapshots { library, place in
            library = library?.filter { $0.id != oldID }
            place.removeAll { $0.id == oldID }
        }
    }

    func markSnippetRecordsArchived(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let update: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.map { record in
                guard ids.contains(record.id), record.status != .synthesized else { return record }
                return SnippetRecord(
                    id: record.id,
                    status: .synthesized,
                    sourcePlatform: record.sourcePlatform,
                    title: record.title,
                    sessionTopic: record.sessionTopic,
                    contextSummary: record.contextSummary,
                    keywords: record.keywords,
                    sourceTitle: record.sourceTitle,
                    sourceURL: record.sourceURL,
                    verbatimText: record.verbatimText,
                    createdAt: record.createdAt,
                    dataOrigin: record.dataOrigin,
                    conversationContext: record.conversationContext,
                    tags: record.tags,
                    links: record.links,
                    notes: record.notes,
                    hasOriginal: record.hasOriginal,
                    messageAnchor: record.messageAnchor
                )
            }
        }
        mutateLibrarySnapshots { library, place in
            library = library.map(update)
            place = update(place)
        }
        reconcileLibraryFocusAfterVisibilityChange()
    }

    private func updateStoredSnippetRecord(_ updated: SnippetRecord, matchingID originalID: String) {
        let replaceIn: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.map { ($0.id == originalID || $0.id == updated.id) ? updated : $0 }
        }
        mutateLibrarySnapshots { library, place in
            library = library.map(replaceIn)
            place = replaceIn(place)
        }
    }

    private func reconcileLibraryFocusAfterVisibilityChange() {
        let visibleIDs = libraryProjection.visibleItems.map(\.id)
        if let focused = libraryFocusedClipID, !visibleIDs.contains(focused) {
            libraryFocusedClipID = visibleIDs.first
        } else if libraryFocusedClipID == nil {
            libraryFocusedClipID = visibleIDs.first
        }
        ensureLibraryInspectedDetailLoaded()
    }
}
