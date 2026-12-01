// SPDX-License-Identifier: MIT

import Foundation

public enum HUDSection: Equatable, Hashable, Sendable {
    case hot
    case unplaced
    case map
    case place(PlaceRef)
}

public struct PlacePickerState: Equatable, Sendable {
    public let targetIDs: [String]
    public var query: String

    public var targetID: String {
        targetIDs.first ?? ""
    }

    public init(targetIDs: [String], query: String) {
        self.targetIDs = targetIDs
        self.query = query
    }

    public init(targetID: String, query: String) {
        self.targetIDs = [targetID]
        self.query = query
    }
}

enum PlacePatchOutcome: Sendable {
    case applied
    case skipped
    case blockedByLock
    case failed(any Error)
}

extension AppCoordinator {
    public var activePlaces: [PlaceRecord] {
        places.filter { !$0.archived }
    }

    public func placeTitle(for ref: PlaceRef) -> String {
        places.first { $0.ref == ref }?.title ?? ref.slug.rawValue
    }

    public var unplacedCount: Int? {
        libraryRecords?.filter(\.isUnplaced).count
    }

    public var placeClipCounts: [PlaceRef: Int] {
        var counts: [PlaceRef: Int] = [:]
        for record in libraryRecords ?? [] {
            for ref in record.places {
                counts[ref, default: 0] += 1
            }
        }
        return counts
    }

    public var browseRecords: [SnippetRecord] {
        let source: [SnippetRecord]
        switch hudSection {
        case .hot, .map:
            return []
        case .unplaced:
            source = (libraryRecords ?? []).filter(\.isUnplaced)
        case .place(let ref):
            source = placeRecords.filter { $0.places.contains(ref) }
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return source }
        return source.filter { record in
            let haystack = [
                record.title ?? "",
                record.sessionTopic ?? "",
                record.contextSummary ?? "",
                record.keywords.joined(separator: " "),
                record.sourceTitle,
                record.verbatimText
            ].joined(separator: "\n").lowercased()
            return haystack.contains(query) || placesMatch(record.places, query: query)
        }
    }

    func placesMatch(_ refs: [PlaceRef], query: String) -> Bool {
        refs.contains { ref in
            ref.tag.contains(query) || places.first { $0.ref == ref }?.matches(query) == true
        }
    }

    public func showPlace(_ ref: PlaceRef) async {
        hudSection = .place(ref)
        focusedRecordID = nil
        await loadPlaceRecords(ref)
    }

    public func refreshPlaceLibrary() async {
        let repository = placeRepository()
        let revision = libraryRevision
        async let listedPlaces = try? repository.listPlaces(includeArchived: true)
        async let listedRecords = try? repository.listSnippets(SnippetQuery(windowHours: nil, status: .all, resultLimit: .unbounded), now: Date())
        let (placeResult, recordResult) = await (listedPlaces, listedRecords)
        guard revision == libraryRevision else { return }
        if let placeResult {
            places = placeResult.places
        }
        if let recordResult {
            libraryRecords = recordResult.snippets.filter { !deletedClipIDs.contains($0.id) }
        }
        if case .place(let ref) = hudSection {
            await loadPlaceRecords(ref)
        } else if case .place(let ref) = libraryScope {
            await loadPlaceRecords(ref)
        } else {
            placeRecords = []
        }
    }

    public func refreshCapturePlaces() async {
        let revision = libraryRevision
        guard let result = try? await placeRepository().listPlaces(includeArchived: true),
              !Task.isCancelled, revision == libraryRevision else { return }
        places = result.places
    }

    func loadPlaceRecords(_ ref: PlaceRef) async {
        let revision = libraryRevision
        let query = SnippetQuery(windowHours: nil, status: .all, place: ref, resultLimit: .unbounded)
        guard let result = try? await placeRepository().listSnippets(query, now: Date()),
              revision == libraryRevision,
              (hudSection == .place(ref) || libraryScope == .place(ref)) else {
            return
        }
        placeRecords = result.snippets.filter { !deletedClipIDs.contains($0.id) }
    }

    public var placeTargetID: String? {
        switch hudSection {
        case .hot:
            let visible = filteredCards
            if let focused = focusedCardID, visible.contains(where: { $0.id == focused }) {
                return focused
            }
            return visible.first?.id
        case .unplaced, .place:
            let visible = browseRecords
            if let focused = focusedRecordID, visible.contains(where: { $0.id == focused }) {
                return focused
            }
            return visible.first?.id
        case .map:
            return nil
        }
    }

    @discardableResult
    public func openPlacePicker(for targetIDs: [String]) -> Bool {
        guard conversationDraft == nil else { return false }
        var seen: Set<String> = []
        var resolved: [String] = []
        for id in targetIDs where !id.isEmpty {
            if seen.insert(id).inserted {
                resolved.append(id)
            }
        }
        guard !resolved.isEmpty else { return false }
        let cached = PlacesCache(fileURL: paths.placesCacheFileURL).load()
        if !cached.isEmpty {
            places = cached
        }
        placePicker = PlacePickerState(targetIDs: resolved, query: "")
        return true
    }

    @discardableResult
    public func openPlacePicker(for targetID: String? = nil) -> Bool {
        guard let resolvedTargetID = targetID ?? placeTargetID else { return false }
        return openPlacePicker(for: [resolvedTargetID])
    }

    public func updatePlacePickerQuery(_ query: String) {
        placePicker?.query = query
    }

    public func closePlacePicker() {
        placePicker = nil
    }

    public var placePickerMatches: [PlaceRecord] {
        guard let placePicker, let firstID = placePicker.targetIDs.first else { return [] }
        var assignedToAll = Set(currentPlaces(of: firstID))
        for targetID in placePicker.targetIDs.dropFirst() {
            assignedToAll.formIntersection(currentPlaces(of: targetID))
            if assignedToAll.isEmpty {
                break
            }
        }
        return PlaceRecord.fuzzyMatches(placePicker.query, in: activePlaces.filter { !assignedToAll.contains($0.ref) })
    }

    public func commitPlacePicker(_ choice: PlaceRecord? = nil) async {
        guard let picker = placePicker, let place = choice ?? placePickerMatches.first else { return }
        placePicker = nil
        if picker.targetIDs.contains(where: { isCardLocked($0) || isCardLocked(canonicalSnippetID(for: $0)) }) {
            setBanner(.cardsLockedByActiveConversation, isError: true)
            return
        }
        var firstError: (any Error)?
        var sawLocked = false
        var anyApplied = false
        for id in picker.targetIDs {
            let outcome = await applyPlacePatchOutcome(
                SnippetMetadataPatch(addTags: [place.ref.tag]),
                to: id,
                skipIfAlreadyAssigned: place.ref,
                requireUnlocked: true,
                clearErrorBannerOnSuccess: false
            )
            switch outcome {
            case .applied:
                anyApplied = true
            case .skipped:
                break
            case .blockedByLock:
                sawLocked = true
            case .failed(let error):
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            setErrorBanner(firstError)
        } else if sawLocked {
            setBanner(.cardsLockedByActiveConversation, isError: true)
        } else if anyApplied && isErrorBanner {
            bannerMessage = nil
            isErrorBanner = false
        }
    }

    public func addPlace(_ ref: PlaceRef, to snippetID: String) async {
        _ = await applyPlacePatch(SnippetMetadataPatch(addTags: [ref.tag]), to: snippetID)
    }

    public func removePlace(_ ref: PlaceRef, from snippetID: String) async {
        _ = await applyPlacePatch(SnippetMetadataPatch(removeTags: [ref.tag]), to: snippetID)
    }

    @discardableResult
    public func updateSnippetMetadata(id: String, patch: SnippetMetadataPatch) async -> Bool {
        let canonicalID = canonicalSnippetID(for: id)
        guard !isCardLocked(id), !isCardLocked(canonicalID) else {
            setBanner(.cardsLockedByActiveConversation, isError: true)
            return false
        }
        guard !patch.isEmpty else {
            return false
        }
        switch await applyPlacePatchOutcome(patch, to: id, requireUnlocked: true) {
        case .applied:
            return true
        case .blockedByLock:
            setBanner(.cardsLockedByActiveConversation, isError: true)
            return false
        case .skipped, .failed:
            return false
        }
    }

    func currentPlaces(of snippetID: String) -> [PlaceRef] {
        let canonicalID = canonicalSnippetID(for: snippetID)
        return cards.first { $0.id == snippetID || $0.id == canonicalID }?.places
            ?? (libraryRecords ?? []).first { $0.id == snippetID || $0.id == canonicalID }?.places
            ?? placeRecords.first { $0.id == snippetID || $0.id == canonicalID }?.places
            ?? []
    }

    @discardableResult
    func applyPlacePatch(_ patch: SnippetMetadataPatch, to snippetID: String) async -> Bool {
        if case .applied = await applyPlacePatchOutcome(patch, to: snippetID) {
            return true
        }
        return false
    }

    func applyPlacePatchOutcome(
        _ patch: SnippetMetadataPatch,
        to snippetID: String,
        skipIfAlreadyAssigned: PlaceRef? = nil,
        requireUnlocked: Bool = false,
        clearErrorBannerOnSuccess: Bool = true
    ) async -> PlacePatchOutcome {
        let initialKey = canonicalSnippetID(for: snippetID)
        let priorTask = pendingPlacePatchTasks[initialKey]
        let task = Task<PlacePatchOutcome, Never> { @MainActor [weak self] in
            if let priorTask {
                _ = await priorTask.value
            }
            guard let self else { return .skipped }
            let targetID = self.canonicalSnippetID(for: snippetID)
            if requireUnlocked && (self.isCardLocked(snippetID) || self.isCardLocked(targetID)) {
                return .blockedByLock
            }
            if let requiredAbsent = skipIfAlreadyAssigned,
               self.currentPlaces(of: snippetID).contains(requiredAbsent)
                || self.currentPlaces(of: targetID).contains(requiredAbsent) {
                return .skipped
            }
            return await self.executePlacePatch(
                patch,
                targetID: targetID,
                originalID: snippetID,
                clearErrorBannerOnSuccess: clearErrorBannerOnSuccess
            )
        }
        pendingPlacePatchTasks[initialKey] = task
        let outcome = await task.value
        for (key, pending) in pendingPlacePatchTasks where pending == task {
            pendingPlacePatchTasks.removeValue(forKey: key)
        }
        return outcome
    }

    private func executePlacePatch(
        _ patch: SnippetMetadataPatch,
        targetID: String,
        originalID: String,
        clearErrorBannerOnSuccess: Bool
    ) async -> PlacePatchOutcome {
        let updated: SnippetRecord
        do {
            updated = try await placeRepository().updateSnippetMetadata(id: targetID, patch: patch, now: Date())
        } catch {
            setErrorBanner(error)
            return .failed(error)
        }
        if updated.id != targetID {
            recordSnippetIDRemap(from: targetID, to: updated.id)
        }
        if updated.id != originalID {
            recordSnippetIDRemap(from: originalID, to: updated.id)
        }
        let previousIDs = Set([originalID, targetID])
        for oldID in previousIDs where oldID != updated.id {
            remapCardDetailState(from: oldID, to: updated.id)
            if checkedCardIDs.remove(oldID) != nil {
                checkedCardIDs.insert(updated.id)
            }
            if focusedCardID == oldID {
                focusedCardID = updated.id
            }
            if focusedRecordID == oldID {
                focusedRecordID = updated.id
            }
        }
        let matchingIDs = previousIDs.union([updated.id])
        let replaceIn: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.map { matchingIDs.contains($0.id) ? updated : $0 }
        }
        mutateLibrarySnapshots { library, place in
            library = library.map(replaceIn)
            place = replaceIn(place)
        }
        if cards.contains(where: { matchingIDs.contains($0.id) }) {
            let refreshed = hotCache.loadCards().first { $0.id == updated.id }
            updateLocalCards { cards in
                cards.removeAll { matchingIDs.contains($0.id) }
                if let refreshed {
                    cards = Self.mergeCards(cached: cards + [refreshed], pendingOutbox: [])
                }
            }
        }
        if clearErrorBannerOnSuccess && isErrorBanner {
            bannerMessage = nil
            isErrorBanner = false
        }
        return .applied
    }

    func placeRepository() -> SnippetRepository {
        let token: DeveloperCredentialsResolver.TokenResolution = KeychainTokenStore.resolveToken(environment: environment)
            .map { .resolved($0) } ?? .missing
        return SnippetRepository(paths: paths, environment: environment, client: memosClient, preResolvedToken: token)
    }
}
