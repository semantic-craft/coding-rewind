// SPDX-License-Identifier: MIT

import Foundation

extension SnippetRepository {
    public func listPlaces(includeArchived: Bool = false) async throws -> PlaceListResult {
        try await listPlaces(includeArchived: includeArchived, fresh: false)
    }

    public func listPlaces(includeArchived: Bool, fresh: Bool) async throws -> PlaceListResult {
        let snapshot = try await loadLibrarySnapshot(now: Date(), allowCachedSnapshot: !fresh, includeHotCards: false)
        return PlaceListResult(
            places: snapshot.places.filter { includeArchived || !$0.archived },
            resolution: snapshot.resolution
        )
    }

    public func upsertPlace(_ place: PlaceRecord) async throws -> PlaceRecord {
        guard let request = provider.request() else {
            throw RewindError.missingCredentials
        }
        let baseURL = request.baseURL
        let token = try request.requiredToken()
        invalidateSnapshotCache()
        try? libraryCache.markStale()

        let memoID = place.ref.memoID
        let savedContent: String
        if let created = try await client.createMemo(
            memoID: memoID,
            content: MemosWireFormat.formatPlaceMemo(place),
            baseURL: baseURL,
            token: token
        ) {
            savedContent = created.content
        } else {
            let existing = try await client.getMemo(id: memoID, baseURL: baseURL, token: token)
            guard let parsed = MemosWireFormat.parsePlaceMemo(existing.content), parsed.place.ref == place.ref else {
                throw RewindError.invalidMetadataUpdate("Memo '\(memoID)' exists but is not the place record #\(place.ref.tag).")
            }
            let updatedContent = MemosWireFormat.formatPlaceMemo(place, body: parsed.body)
            let patched = try await client.updateMemoContent(id: memoID, content: updatedContent, baseURL: baseURL, token: token)
            savedContent = (patched?.content.isEmpty == false) ? patched!.content : updatedContent
        }
        guard let saved = MemosWireFormat.parsePlaceMemo(savedContent)?.place else {
            throw RewindError.invalidServerResponse
        }
        try? placesCache.upsert(saved)
        try? libraryCache.markStale(upsertingPlace: saved)
        invalidateSnapshotCache()
        return saved
    }

    public func applyKnowledgeGraph(
        _ input: KnowledgeGraphApplyInput,
        now: Date = Date()
    ) async throws -> KnowledgeGraphApplyResult {
        guard !input.isEmpty else {
            throw RewindError.invalidMetadataUpdate("At least one role assignment or link change is required.")
        }
        invalidateSnapshotCache()
        try? libraryCache.markStale()
        let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: false)
        let knownIDs = Set(snapshot.snippets.map(\.id))

        var roleByClipID: [String: SnippetRole?] = [:]
        var addLinksBySource: [String: [SnippetLink]] = [:]
        var removeLinksBySource: [String: [SnippetLinkRemoval]] = [:]

        for assignment in input.setRoles {
            let clipID = try MemosWireFormat.normalizeSnippetID(assignment.clipID)
            guard knownIDs.contains(clipID) else {
                throw RewindError.snippetNotFound(clipID)
            }
            roleByClipID[clipID] = assignment.role
        }

        for addition in input.addLinks {
            let sourceID = try MemosWireFormat.normalizeSnippetID(addition.sourceID)
            let targetID = try MemosWireFormat.normalizeSnippetID(addition.targetID)
            guard MemosWireFormat.isValidMemoID(targetID) else {
                throw RewindError.invalidClipID(addition.targetID)
            }
            guard sourceID != targetID else {
                throw RewindError.invalidMetadataUpdate("Snippet '\(sourceID)' cannot link to itself.")
            }
            guard knownIDs.contains(sourceID) else {
                throw RewindError.snippetNotFound(sourceID)
            }
            guard knownIDs.contains(targetID) else {
                throw RewindError.snippetNotFound(targetID)
            }
            addLinksBySource[sourceID, default: []].append(
                SnippetLink(kind: addition.kind, targetID: targetID, rationale: addition.rationale)
            )
        }

        for removal in input.removeLinks {
            let sourceID = try MemosWireFormat.normalizeSnippetID(removal.sourceID)
            let targetID = try MemosWireFormat.normalizeSnippetID(removal.targetID)
            guard knownIDs.contains(sourceID) else {
                throw RewindError.snippetNotFound(sourceID)
            }
            removeLinksBySource[sourceID, default: []].append(
                SnippetLinkRemoval(kind: removal.kind, targetID: targetID)
            )
        }

        let affectedIDs = Set(roleByClipID.keys)
            .union(addLinksBySource.keys)
            .union(removeLinksBySource.keys)
            .sorted()

        var updatedIDs: [String] = []
        for clipID in affectedIDs {
            var addTags: [String] = []
            var removeTags: [String] = []
            if let roleBox = roleByClipID[clipID] {
                let delta = SnippetRole.replacementTags(setting: roleBox)
                addTags.append(contentsOf: delta.addTags)
                removeTags.append(contentsOf: delta.removeTags)
            }
            let patch = SnippetMetadataPatch(
                addTags: addTags,
                removeTags: removeTags,
                addLinks: addLinksBySource[clipID] ?? [],
                removeLinks: removeLinksBySource[clipID] ?? []
            )
            guard !patch.isEmpty else { continue }
            let updated = try await updateSnippetMetadata(id: clipID, patch: patch, now: now)
            updatedIDs.append(updated.id)
        }
        invalidateSnapshotCache()
        try? libraryCache.markStale()
        return KnowledgeGraphApplyResult(
            updatedClipIDs: updatedIDs,
            appliedRoles: input.setRoles.count,
            addedLinks: input.addLinks.count,
            removedLinks: input.removeLinks.count
        )
    }

    public func listKnowledgeTensions(
        place: PlaceRef? = nil,
        windowHours: Double? = nil,
        kinds: Set<KnowledgeTensionKind>? = nil,
        now: Date = Date()
    ) async throws -> KnowledgeTensionsResult {
        try await listKnowledgeTensions(place: place, windowHours: windowHours, kinds: kinds, fresh: false, now: now)
    }

    public func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        fresh: Bool,
        now: Date
    ) async throws -> KnowledgeTensionsResult {
        let snapshot = try await loadLibrarySnapshot(now: now, allowCachedSnapshot: !fresh, includeHotCards: false)
        let nodes = snapshot.snippets.map(KnowledgeNodeSnapshot.init(record:))
        let analysis = KnowledgeTensionDetector.analyze(nodes: nodes, now: now)
        let recordsByID = Dictionary(uniqueKeysWithValues: snapshot.snippets.map { ($0.id, $0) })
        let cutoff = windowHours.map { now.addingTimeInterval(-max(0, $0) * 3600) }

        let filtered = analysis.tensions.filter { tension in
            if let kinds, !kinds.isEmpty, !kinds.contains(tension.kind) {
                return false
            }
            let involved = tension.involvedClipIDs.compactMap { recordsByID[$0] }
            if let place, !involved.contains(where: { $0.places.contains(place) }) {
                return false
            }
            if let cutoff, !involved.contains(where: { $0.createdAt >= cutoff }) {
                return false
            }
            return true
        }
        return KnowledgeTensionsResult(
            tensions: filtered,
            resolution: snapshot.resolution,
            pendingOutboxCount: snapshot.pendingOutboxCount
        )
    }
}
