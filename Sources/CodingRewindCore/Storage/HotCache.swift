// SPDX-License-Identifier: MIT

import Foundation

public struct HotCache: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let rawData: Data?
        public let cards: [RewindCard]

        public init(rawData: Data?, cards: [RewindCard]) {
            self.rawData = rawData
            self.cards = cards
        }
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func loadCards(now: Date = Date()) -> [RewindCard] {
        hotCards((try? readCards()) ?? [], now: now)
    }

    public func loadSnapshot(now: Date = Date()) -> Snapshot {
        let data = try? SidecarFile.read(at: fileURL)
        return Snapshot(rawData: data, cards: hotCards(decodeCards(from: data), now: now))
    }

    public func saveCards(_ cards: [RewindCard], now: Date = Date()) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writeCards(hotCards(cards, now: now))
        }
    }

    @discardableResult
    public func mergeSnapshot(
        _ incomingCards: [RewindCard],
        replacing previous: Snapshot,
        removing removedIDs: Set<String> = [],
        preferIncomingOnConflict: Bool = false,
        now: Date = Date()
    ) throws -> [RewindCard] {
        try commitMergedSnapshot(
            incomingCards, baselineCards: previous.cards, fastPathBaselineData: .some(previous.rawData),
            removing: removedIDs, preferIncomingOnConflict: preferIncomingOnConflict, now: now
        )
    }

    @discardableResult
    public func mergeSnapshot(
        _ incomingCards: [RewindCard],
        replacingCards previousCards: [RewindCard],
        removing removedIDs: Set<String> = [],
        preferIncomingOnConflict: Bool = true,
        now: Date = Date()
    ) throws -> [RewindCard] {
        try commitMergedSnapshot(
            incomingCards, baselineCards: previousCards,
            removing: removedIDs, preferIncomingOnConflict: preferIncomingOnConflict, now: now
        )
    }

    private func commitMergedSnapshot(
        _ incomingCards: [RewindCard],
        baselineCards: [RewindCard],
        fastPathBaselineData: Data?? = nil,
        removing removedIDs: Set<String>,
        preferIncomingOnConflict: Bool,
        now: Date
    ) throws -> [RewindCard] {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let currentData = try SidecarFile.read(at: fileURL)
            let nextCards: [RewindCard]
            if let expectedData = fastPathBaselineData, currentData == expectedData {
                nextCards = incomingCards.filter { !removedIDs.contains($0.id) }
            } else {
                nextCards = Self.threeWayMerge(
                    incoming: incomingCards, disk: decodeCards(from: currentData), baseline: baselineCards,
                    removedIDs: removedIDs, preferIncomingOnConflict: preferIncomingOnConflict
                )
            }
            let result = hotCards(nextCards, now: now)
            try writeCards(result)
            return result
        }
    }

    public func upsertCard(_ card: RewindCard, now: Date = Date()) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let existing = try readCards().filter { $0.id != card.id }
            try writeCards(hotCards([card] + existing, now: now))
        }
    }

    @discardableResult
    public func removeCard(id: String) throws -> Bool {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let cards = try readCards()
            let remaining = cards.filter { $0.id != id }
            guard remaining.count != cards.count else { return false }
            try writeCards(remaining)
            return true
        }
    }

    private static func cardsEquivalentIgnoringSubsecondDate(_ lhs: RewindCard, _ rhs: RewindCard) -> Bool {
        lhs.id == rhs.id
            && lhs.isOfflinePending == rhs.isOfflinePending
            && lhs.status == rhs.status
            && lhs.title == rhs.title
            && lhs.rawContent.utf8.elementsEqual(rhs.rawContent.utf8)
            && lhs.verbatimText.utf8.elementsEqual(rhs.verbatimText.utf8)
            && abs(lhs.createdAt.timeIntervalSince(rhs.createdAt)) < 1.0
    }

    private static func threeWayMerge(
        incoming: [RewindCard],
        disk: [RewindCard],
        baseline: [RewindCard],
        removedIDs: Set<String>,
        preferIncomingOnConflict: Bool
    ) -> [RewindCard] {
        let baseByID = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let diskByID = Dictionary(disk.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let incomingByID = Dictionary(
            incoming.filter { !removedIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var merged: [RewindCard] = []
        let allIDs = Set(diskByID.keys).union(incomingByID.keys)
        merged.reserveCapacity(allIDs.count)

        for id in allIDs {
            if removedIDs.contains(id) { continue }
            let base = baseByID[id]
            let onDisk = diskByID[id]
            let next = incomingByID[id]

            switch (base, onDisk, next) {
            case (nil, let d?, nil):
                merged.append(d)
            case (nil, nil, let i?):
                merged.append(i)
            case (nil, let d?, let i?):
                if d.isOfflinePending && !i.isOfflinePending {
                    merged.append(i)
                } else {
                    merged.append(preferIncomingOnConflict ? i : d)
                }
            case (let b?, let d?, nil):
                if !cardsEquivalentIgnoringSubsecondDate(d, b) && !preferIncomingOnConflict {
                    merged.append(d)
                }
            case (let b?, nil, let i?):
                if preferIncomingOnConflict && !cardsEquivalentIgnoringSubsecondDate(i, b) {
                    merged.append(i)
                }
            case (let b?, let d?, let i?):
                if cardsEquivalentIgnoringSubsecondDate(d, b) {
                    merged.append(i)
                } else if cardsEquivalentIgnoringSubsecondDate(i, b) {
                    merged.append(d)
                } else if d.isOfflinePending && !i.isOfflinePending {
                    merged.append(i)
                } else {
                    merged.append(preferIncomingOnConflict ? i : d)
                }
            case (_, nil, nil):
                break
            }
        }
        return merged
    }

    private func decodeCards(from data: Data?) -> [RewindCard] {
        guard let data, !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RewindCard].self, from: data)) ?? []
    }

    private func readCards() throws -> [RewindCard] {
        decodeCards(from: try SidecarFile.read(at: fileURL))
    }

    private func writeCards(_ cards: [RewindCard]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        try SidecarFile.write(encoder.encode(cards), to: fileURL)
    }

    private func hotCards(_ cards: [RewindCard], now: Date) -> [RewindCard] {
        cards.compactMap { card in
            MemosWireFormat.parseMemo(
                id: card.id,
                rawContent: card.rawContent,
                createdAt: card.createdAt,
                now: now,
                isOfflinePending: card.isOfflinePending
            )
        }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
    }
}
