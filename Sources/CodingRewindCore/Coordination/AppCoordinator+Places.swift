// SPDX-License-Identifier: MIT

import Foundation

public enum HUDSection: Equatable, Hashable, Sendable {
    case allHistory
    case hot
    case unplaced
    case map
    case place(PlaceRef)
}

public struct PlacePickerState: Equatable, Sendable {
    // An outbox flush may change the targets without opening a new picker.
    package let sessionID = UUID()
    public internal(set) var targetIDs: [String]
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

    public var placeRecords: [SnippetRecord] {
        let activePlace: PlaceRef?
        if case .place(let ref) = libraryScope {
            activePlace = ref
        } else if case .place(let ref) = hudSection {
            activePlace = ref
        } else {
            activePlace = nil
        }
        guard let activePlace else { return [] }
        return (libraryRecords ?? []).filter { $0.places.contains(activePlace) }
    }

    package func isArchivedPlace(_ ref: PlaceRef) -> Bool {
        places.contains { $0.ref == ref && $0.archived }
    }

    package func chooseHUDSection(_ section: HUDSection) {
        if case .place(let ref) = section {
            if hudSection == section {
                hudSection = .allHistory
            } else {
                Task { await showPlace(ref) }
            }
        } else {
            hudSection = section
            if section == .allHistory || section == .unplaced {
                hydrateLibraryCacheIfNeeded()
            }
        }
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
        let key = hudProjectionKey
        if let key, let cached = hudCache.browse, cached.0 == key { return cached.1 }
        let records = filteredBrowseRecords()
        if let key { hudCache.browse = (key, records) }
        return records
    }

    private func filteredBrowseRecords() -> [SnippetRecord] {
        let source: [SnippetRecord]
        switch hudSection {
        case .allHistory, .hot, .map:
            return []
        case .unplaced:
            source = (libraryRecords ?? []).filter(\.isUnplaced)
        case .place(let ref):
            source = (libraryRecords ?? []).filter { $0.places.contains(ref) }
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

    public var isHUDSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Unified visible clips in the HUD Rewind Palette left list across all sections and search.
    public var hudVisibleCards: [RewindCard] {
        if isHUDSearching {
            return filteredCards
        }
        switch hudSection {
        case .allHistory, .hot:
            return filteredCards
        case .unplaced, .place:
            let key = hudProjectionKey
            if let key, let cached = hudCache.browseCards, cached.0 == key { return cached.1 }
            let hotByID = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
            let visible = browseRecords.map { record in
                hotByID[record.id] ?? LibraryProjector.synthesizeRewindCard(from: record)
            }
            if let key { hudCache.browseCards = (key, visible) }
            return visible
        case .map:
            return []
        }
    }

    /// Currently focused clip in the HUD Rewind Palette, falling back to the first visible clip.
    public var hudFocusedCard: RewindCard? {
        let visible = hudVisibleCards
        guard !visible.isEmpty else { return nil }
        if isHUDSearching || hudSection == .hot || hudSection == .allHistory {
            if let focused = focusedCardID, let match = visible.first(where: { $0.id == focused }) {
                return match
            }
            return visible.first
        }
        if let focused = focusedRecordID, let match = visible.first(where: { $0.id == focused }) {
            return match
        }
        return visible.first
    }

    /// Steps focus up (`delta < 0`) or down (`delta > 0`) in the HUD Rewind Palette list.
    public func stepHUDFocus(delta: Int) {
        let visible = hudVisibleCards
        guard !visible.isEmpty else { return }
        let currentID = hudFocusedCard?.id
        let nextIndex: Int
        if let currentID, let idx = visible.firstIndex(where: { $0.id == currentID }) {
            nextIndex = min(max(idx + delta, 0), visible.count - 1)
        } else {
            nextIndex = delta < 0 ? visible.count - 1 : 0
        }
        let targetID = visible[nextIndex].id
        if isHUDSearching || hudSection == .hot || hudSection == .allHistory {
            focusedCardID = targetID
            if inspectedCardID != nil {
                inspectedCardID = targetID
            }
        } else {
            focusedRecordID = targetID
        }
        ensureHUDCardDetailLoaded(id: targetID)
    }

    public func focusHUDCard(id: String) {
        if isHUDSearching || hudSection == .hot || hudSection == .allHistory {
            focusedCardID = id
            if inspectedCardID != nil {
                inspectedCardID = id
            }
        } else {
            focusedRecordID = id
        }
        ensureHUDCardDetailLoaded(id: id)
    }

    /// Synchronously hydrates `libraryRecords` and `places` from local `library_cache.json` /
    /// `places_cache.json` (<15ms) so opening the Rewind Palette immediately has full-library data
    /// while background remote refresh runs.
    public func hydrateLibraryCacheIfNeeded() {
        let cachedPlaces = PlacesCache(fileURL: paths.placesCacheFileURL).load()
        if !cachedPlaces.isEmpty, places.isEmpty {
            places = cachedPlaces
        }
        guard libraryRecords == nil else { return }
        let cache = LibraryCache(fileURL: paths.libraryCacheFileURL)
        let entry: LibraryCache.Entry?
        if let baseURL = paths.resolveMemosBaseURL(environment: environment),
           let token = KeychainTokenStore.resolveToken(environment: environment) {
            entry = cache.loadOfflineFallback(baseURL: baseURL, token: token)
        } else {
            entry = nil
        }
        guard let entry else { return }
        if places.isEmpty, !entry.places.isEmpty {
            places = entry.places
        }
        syncPendingRemoteDeletesFromDisk()
        libraryRecords = entry.snippets.filter { !deletedClipIDs.contains($0.id) }
    }

    /// Creates or updates a Place online via Memos `#rewind/place`, updating in-memory `places`
    /// and local `places_cache.json`.
    @discardableResult
    public func createPlace(
        kind: PlaceKind = .project,
        title: String,
        customSlug: String? = nil,
        aliases: [String] = [],
        externalRef: String? = nil
    ) async throws -> PlaceRecord {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            throw RewindError.invalidMetadataUpdate("Place title cannot be empty.")
        }
        let slug: PlaceSlug
        if let rawCustom = customSlug?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCustom.isEmpty {
            guard let parsed = PlaceSlug(rawCustom.lowercased()) else {
                throw RewindError.invalidMetadataUpdate("Invalid place slug '\(rawCustom)'.")
            }
            slug = parsed
        } else {
            guard let derived = PlaceSlug.derive(from: trimmedTitle) else {
                throw RewindError.invalidMetadataUpdate("Could not derive a valid slug from '\(trimmedTitle)'.")
            }
            slug = derived
        }
        var seenAliases: Set<String> = []
        let cleanedAliases = aliases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seenAliases.insert($0.lowercased()).inserted }
        let cleanedRef: String? = {
            let trimmed = externalRef?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }()
        let record = PlaceRecord(
            ref: PlaceRef(kind: kind, slug: slug),
            title: trimmedTitle,
            aliases: cleanedAliases,
            externalRef: cleanedRef,
            archived: false
        )
        let saved = try await placeRepository().upsertPlace(record)
        var updated = places.filter { $0.ref != saved.ref }
        updated.append(saved)
        updated.sort { $0.ref < $1.ref }
        places = updated
        libraryRevision += 1
        hudCacheNeedsRemoteRefresh = true
        if isErrorBanner {
            bannerMessage = nil
            isErrorBanner = false
        }
        return saved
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
        _ = try? await refreshLibrarySnapshot(using: placeRepository())
    }

    func refreshLibrarySnapshot(
        using repository: SnippetRepository,
        updateHotCache: Bool = true
    ) async throws -> LibrarySnapshot? {
        libraryRevision += 1
        let revision = libraryRevision
        let localRevision = localCardsRevision
        let hotCacheBaseline = updateHotCache ? hotCache.loadSnapshot() : nil
        let snapshot = try await repository.loadLibrarySnapshot(
            now: Date(),
            updateHotCache: false,
            allowCachedSnapshot: false
        )
        guard revision == libraryRevision, localRevision == localCardsRevision else {
            // The repository may have created the first disk snapshot after the write.
            hudCacheNeedsRemoteRefresh = true
            try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale()
            return nil
        }
        guard !Task.isCancelled else { return nil }
        if snapshot.resolution == .online {
            hudCacheNeedsRemoteRefresh = false
        }
        places = snapshot.places
        syncPendingRemoteDeletesFromDisk()
        let records = snapshot.snippets.filter { !deletedClipIDs.contains($0.id) }
        libraryRecords = records
        if let hotCacheBaseline,
           snapshot.resolution == .online,
           canPublishLocalCards(matchingRevision: localRevision) {
            _ = try? commitRemoteHotCacheRefresh(snapshot.hotCards, replacing: hotCacheBaseline)
        }
        return snapshot
    }

    public func refreshCapturePlaces() async {
        let revision = libraryRevision
        guard let result = try? await placeRepository().listPlaces(includeArchived: true),
              !Task.isCancelled, revision == libraryRevision else { return }
        places = result.places
    }

    func loadPlaceRecords(_ ref: PlaceRef) async {
        _ = ref
        if libraryRecords == nil { await refreshPlaceLibrary() }
    }

    public var placeTargetID: String? {
        if isHUDSearching {
            let visible = filteredCards
            if let focused = focusedCardID, visible.contains(where: { $0.id == focused }) {
                return focused
            }
            return visible.first?.id
        }
        switch hudSection {
        case .allHistory, .hot:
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
        reconcileIDRemap(from: originalID, to: updated.id)
        let matchingIDs: Set<String> = [originalID, targetID, updated.id]
        let replaceIn: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.map { matchingIDs.contains($0.id) ? updated : $0 }
        }
        mutateLibrarySnapshots { library in
            library = library.map(replaceIn)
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
        reconcilePublishedCardActions()
        if clearErrorBannerOnSuccess && isErrorBanner {
            bannerMessage = nil
            isErrorBanner = false
        }
        return .applied
    }

    func placeRepository() -> SnippetRepository {
        let provider = MemosCredentialProvider(paths: paths, environment: environment)
        return SnippetRepository(provider: provider.fixed(provider.guiRequest()), client: memosClient)
    }
}
