// SPDX-License-Identifier: MIT

import Foundation

struct HUDProjectionCache {
    struct Source: Equatable {
        let cards, records, deleted: UInt64
    }
    struct Key: Equatable {
        let source: Source
        let places: UInt64
        let section: HUDSection
        let status: StatusFilter
        let search: String
    }
    var searchable: (Source, [RewindCard])?
    var filtered: (Key, [RewindCard])?
    var browse: (Key, [SnippetRecord])?
    var browseCards: (Key, [RewindCard])?
}

extension AppCoordinator {
    var hudProjectionKey: HUDProjectionCache.Key? {
        _ = cards.count
        _ = libraryRecords?.count
        _ = deletedClipIDs.count
        _ = places.count
        guard projectionCacheEnabled else { return nil }
        return .init(source: .init(cards: cardsProjectionRevision, records: libraryRecordsProjectionRevision,
                                   deleted: deletedIDsRevision), places: placesProjectionRevision,
                     section: hudSection, status: statusFilter, search: searchText)
    }

    package enum FilterChange {
        case searchHUD(String)
        case searchLibrary(String)
        case status(StatusFilter)
        case clearHUD
    }

    package func applyFilter(_ change: FilterChange) {
        switch change {
        case .searchHUD(let text): searchText = text
        case .searchLibrary(let text): librarySearchText = text
        case .status(let status): statusFilter = status
        case .clearHUD:
            searchText = ""
            statusFilter = .all
        }
    }

    package struct CardSelection {
        package let checked: Bool
        package let pendingDeletion: Bool
        package let locked: Bool
    }

    package func selection(for id: String) -> CardSelection {
        CardSelection(
            checked: checkedCardIDs.contains(id),
            pendingDeletion: pendingDeleteConfirmation?.cardIDs.contains(id) == true,
            locked: isCardLocked(id)
        )
    }

    package func toggleHUDSelection(for id: String) {
        focusedCardID = id
        toggleCheck(for: id)
    }

    package func hotClipText(for id: String) -> String? {
        cards.first { $0.id == id }?.verbatimText
    }

    private func matchesStatusFilter(_ card: RewindCard) -> Bool {
        switch statusFilter {
        case .all: return true
        case .ready: return card.status == .ready
        case .pending: return card.status == .pending
        }
    }

    private func allSearchableCards(_ key: HUDProjectionCache.Source?) -> [RewindCard] {
        if let key, let cached = hudCache.searchable, cached.0 == key { return cached.1 }
        let sorted = resolvableCardsForHandoff().sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }
        if let key { hudCache.searchable = (key, sorted) }
        return sorted
    }

    private func cardMatchesSearch(_ card: RewindCard, query: String) -> Bool {
        let haystack = [
            card.title ?? "",
            card.sessionTopic ?? "",
            card.contextSummary ?? "",
            card.keywords.joined(separator: " "),
            card.customTags.joined(separator: " "),
            card.sourceTitle,
            card.sourcePlatform,
            card.verbatimText
        ].joined(separator: "\n").lowercased()
        let stripped = query.hasPrefix("#") ? String(query.dropFirst()) : query
        if haystack.contains(query)
            || placesMatch(card.places, query: query)
            || (!stripped.isEmpty && stripped != query && (haystack.contains(stripped) || placesMatch(card.places, query: stripped))) {
            return true
        }
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count > 1 else { return false }
        return tokens.allSatisfy { token in
            let cleanToken = token.hasPrefix("#") ? String(token.dropFirst()) : token
            guard !cleanToken.isEmpty else { return true }
            return haystack.contains(token)
                || haystack.contains(cleanToken)
                || placesMatch(card.places, query: cleanToken)
        }
    }

    public var filteredCards: [RewindCard] {
        let key = hudProjectionKey
        if let key, let cached = hudCache.filtered, cached.0 == key { return cached.1 }
        let result = filterHUDCards(key?.source)
        if let key { hudCache.filtered = (key, result) }
        return result
    }

    private func filterHUDCards(_ source: HUDProjectionCache.Source?) -> [RewindCard] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            return allSearchableCards(source).filter { card in
                matchesStatusFilter(card) && cardMatchesSearch(card, query: query)
            }
        }
        switch hudSection {
        case .hot:
            return cards.filter(matchesStatusFilter)
        case .allHistory:
            return allSearchableCards(source).filter(matchesStatusFilter)
        case .unplaced, .map, .place:
            return []
        }
    }

    public func toggleCheck(for cardID: String) {
        pendingDeleteConfirmation = nil
        if checkedCardIDs.contains(cardID) {
            checkedCardIDs.remove(cardID)
        } else {
            checkedCardIDs.insert(cardID)
        }
    }

    public func toggleFocusedCardCheck() {
        if let targetID = hudFocusedCard?.id {
            toggleCheck(for: targetID)
        }
    }

    public func focusAndCheckCard(id: String) {
        guard cards.contains(where: { $0.id == id }) else { return }
        pendingDeleteConfirmation = nil
        dismissConversationDraft()
        focusedCardID = id
        checkedCardIDs.insert(id)
    }

    public func isCardLocked(_ cardID: String) -> Bool {
        lockedConversationCardIDs.contains(cardID)
    }

    func resolvableCardsForHandoff() -> [RewindCard] {
        var result = cards
        var seen = Set(cards.map(\.id))
        for record in libraryRecords ?? [] {
            guard !deletedClipIDs.contains(record.id),
                  seen.insert(record.id).inserted else {
                continue
            }
            result.append(LibraryProjector.synthesizeRewindCard(from: record))
        }
        return result
    }

    public var checkedActionableCardIDs: [String] {
        guard !checkedCardIDs.isEmpty else { return [] }
        guard projectionCacheEnabled else {
            return resolvableCardsForHandoff().map(\.id).filter { checkedCardIDs.contains($0) }
        }
        var remaining = checkedCardIDs
        var result: [String] = []
        for card in cards where remaining.remove(card.id) != nil { result.append(card.id) }
        if !remaining.isEmpty {
            for record in libraryRecords ?? [] where !deletedClipIDs.contains(record.id) && remaining.remove(record.id) != nil {
                result.append(record.id)
                if remaining.isEmpty { break }
            }
        }
        return result
    }

    public var targetActionCardIDs: [String] {
        let checked = checkedActionableCardIDs
        if !checked.isEmpty {
            return checked
        }
        if let inspected = inspectedCardID, filteredCards.contains(where: { $0.id == inspected }) {
            return [inspected]
        }
        if let focused = focusedCardID, filteredCards.contains(where: { $0.id == focused }) {
            return [focused]
        }
        if let first = filteredCards.first {
            return [first.id]
        }
        return hudFocusedCard.map { [$0.id] } ?? []
    }

    public func cancelDeleteConfirmation() {
        pendingDeleteConfirmation = nil
    }

    func reconcilePendingDeleteConfirmation() {
        guard let current = pendingDeleteConfirmation else { return }
        var visibleByID = Dictionary(uniqueKeysWithValues: filteredCards.map { ($0.id, $0) })
        if libraryRecords != nil {
            let libraryVisibleIDs = Set(libraryProjection.visibleItems.map(\.id))
            let hotIDs = Set(cards.map(\.id))
            for card in resolvableCardsForHandoff() where libraryVisibleIDs.contains(card.id) {
                if !hotIDs.contains(card.id) || hudSection != .hot || libraryFocusedClipID != nil {
                    visibleByID[card.id] = visibleByID[card.id] ?? card
                }
            }
        }
        var seen: Set<String> = []
        var updatedCards: [RewindCard] = []
        for resolvedID in current.cardIDs {
            guard let card = visibleByID[resolvedID],
                  seen.insert(resolvedID).inserted else {
                continue
            }
            updatedCards.append(card)
        }
        if updatedCards.isEmpty {
            pendingDeleteConfirmation = nil
        } else {
            pendingDeleteConfirmation = PendingDeleteConfirmation(
                cardIDs: updatedCards.map(\.id),
                allOfflinePending: updatedCards.allSatisfy(\.isOfflinePending)
            )
        }
    }

    public func menuStatusSnapshot(isHUDVisible: Bool, isAccessibilityTrusted: Bool) -> MenuStatusSnapshot {
        let connection: MenuStatusSnapshot.ConnectionState
        if let baseURL = paths.resolveMemosBaseURL(environment: environment),
           let host = baseURL.host,
           !host.isEmpty {
            let scheme = baseURL.scheme?.lowercased()
            let defaultPort: Int? = (scheme == "https") ? 443 : (scheme == "http" ? 80 : nil)
            let hostSummary: String
            if let port = baseURL.port, port != defaultPort {
                hostSummary = "\(host):\(port)"
            } else {
                hostSummary = host
            }
            connection = .configured(hostSummary: hostSummary, baseURL: baseURL)
        } else {
            connection = .unconfigured
        }

        let reasons = AntigravityIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
        let isPluginReady = reasons.isEmpty
        let isDSHPluginReady = DSHIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            dshHomeURL: paths.dshHomeDirectoryURL,
            dshBinaryURL: dshBinaryURLProvider()
        ).isEmpty
        let pluginSummary = isPluginReady
            ? L10n.pluginInstalledSummary(in: language)
            : L10n.pluginNeedsRepairSummary(firstReason: reasons.first, in: language)

        let checkedCount = cards.reduce(into: 0) { count, card in
            if checkedCardIDs.contains(card.id) {
                count += 1
            }
        }
        let pendingCount = outbox.loadEntries().count
        let recent = cards.prefix(5).map { card in
            MenuStatusSnapshot.RecentCardItem(
                id: card.id,
                titlePreview: Self.makeMenuPreviewText(for: card),
                sourcePlatform: card.sourcePlatform,
                isChecked: checkedCardIDs.contains(card.id)
            )
        }

        return MenuStatusSnapshot(
            isHUDVisible: isHUDVisible,
            hotCardCount: cards.count,
            checkedCardCount: checkedCount,
            pendingOutboxCount: pendingCount,
            connection: connection,
            isPluginReady: isPluginReady,
            isDSHPluginReady: isDSHPluginReady,
            pluginSummary: pluginSummary,
            isAccessibilityTrusted: isAccessibilityTrusted,
            recentCards: recent,
            conversationHost: effectiveConversationHost,
            language: language
        )
    }

    private static func makeMenuPreviewText(for card: RewindCard, maxCharacters: Int = 36) -> String {
        let rawSource: String
        if let title = card.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            rawSource = title
        } else {
            rawSource = card.verbatimText
        }
        let collapsed = rawSource
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxCharacters else {
            return collapsed
        }
        let prefix = String(collapsed.prefix(maxCharacters)).trimmingCharacters(in: .whitespaces)
        return "\(prefix)…"
    }
}
