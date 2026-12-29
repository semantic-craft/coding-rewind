// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

public struct PlacesCache: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func load() -> [PlaceRecord] {
        (try? readPlaces()) ?? []
    }

    private func readPlaces() throws -> [PlaceRecord] {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return []
        }
        return (try? JSONDecoder().decode([PlaceRecord].self, from: data)) ?? []
    }

    public func save(_ places: [PlaceRecord]) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writePlaces(places)
        }
    }

    func saveSnapshot(_ places: [PlaceRecord], replacing previous: Data?) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            guard (try SidecarFile.read(at: fileURL)) == previous else { return }
            try writePlaces(places)
        }
    }

    public func upsert(_ place: PlaceRecord) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writePlaces(readPlaces().filter { $0.ref != place.ref } + [place])
        }
    }

    private func writePlaces(_ places: [PlaceRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(places.sorted { $0.ref < $1.ref })
        try SidecarFile.write(data, to: fileURL)
    }
}

public struct LibraryCache: Sendable {
    public static let currentVersion = 1
    public static let defaultFreshTTL: TimeInterval = 300

    public struct Entry: Codable, Equatable, Sendable {
        public let version: Int
        public let memosBaseURL: String
        public let credentialDigest: String
        public let syncedAt: Date
        public let isStale: Bool
        public let snippets: [SnippetRecord]
        public let places: [PlaceRecord]

        public init(
            version: Int = LibraryCache.currentVersion,
            memosBaseURL: String,
            credentialDigest: String,
            syncedAt: Date,
            isStale: Bool = false,
            snippets: [SnippetRecord],
            places: [PlaceRecord]
        ) {
            self.version = version
            self.memosBaseURL = memosBaseURL
            self.credentialDigest = credentialDigest
            self.syncedAt = syncedAt
            self.isStale = isStale
            self.snippets = snippets
            self.places = places
        }
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public static func credentialDigest(for token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func load() -> Entry? {
        try? readEntry()
    }

    public func loadFresh(
        baseURL: URL,
        token: String,
        ttl: TimeInterval = LibraryCache.defaultFreshTTL,
        now: Date = Date()
    ) -> Entry? {
        guard let entry = loadOfflineFallback(baseURL: baseURL, token: token),
              !entry.isStale else {
            return nil
        }
        let age = now.timeIntervalSince(entry.syncedAt)
        guard age >= -60, age <= ttl else {
            return nil
        }
        return entry
    }

    public func loadOfflineFallback(baseURL: URL, token: String) -> Entry? {
        guard let entry = load(),
              entry.version == Self.currentVersion else {
            return nil
        }
        let normalizedBase = MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString)
        guard entry.memosBaseURL == normalizedBase,
              entry.credentialDigest == Self.credentialDigest(for: token) else {
            return nil
        }
        return entry
    }

    public func save(
        snippets: [SnippetRecord],
        places: [PlaceRecord],
        baseURL: URL,
        token: String,
        syncedAt: Date = Date()
    ) throws {
        let entry = Entry(
            version: Self.currentVersion,
            memosBaseURL: MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString),
            credentialDigest: Self.credentialDigest(for: token),
            syncedAt: syncedAt,
            isStale: false,
            snippets: snippets,
            places: places.sorted { $0.ref < $1.ref }
        )
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writeEntry(entry)
        }
    }

    func saveSnapshot(
        snippets: [SnippetRecord],
        places: [PlaceRecord],
        baseURL: URL,
        token: String,
        replacing previous: Data?,
        syncedAt: Date = Date()
    ) throws {
        let entry = Entry(
            version: Self.currentVersion,
            memosBaseURL: MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString),
            credentialDigest: Self.credentialDigest(for: token),
            syncedAt: syncedAt,
            isStale: false,
            snippets: snippets,
            places: places.sorted { $0.ref < $1.ref }
        )
        try SidecarFileLock.withFileLock(at: fileURL) {
            guard (try SidecarFile.read(at: fileURL)) == previous else { return }
            try writeEntry(entry)
        }
    }

    public func markStale(
        removingSnippetIDs: Set<String> = [],
        upsertingPlace: PlaceRecord? = nil
    ) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            guard let existing = try readEntry() else { return }
            let updatedSnippets = removingSnippetIDs.isEmpty
                ? existing.snippets
                : existing.snippets.filter { !removingSnippetIDs.contains($0.id) }
            let updatedPlaces: [PlaceRecord]
            if let upsertingPlace {
                updatedPlaces = (existing.places.filter { $0.ref != upsertingPlace.ref } + [upsertingPlace])
                    .sorted { $0.ref < $1.ref }
            } else {
                updatedPlaces = existing.places
            }
            let updated = Entry(
                version: existing.version,
                memosBaseURL: existing.memosBaseURL,
                credentialDigest: existing.credentialDigest,
                syncedAt: existing.syncedAt,
                isStale: true,
                snippets: updatedSnippets,
                places: updatedPlaces
            )
            try writeEntry(updated)
        }
    }

    public func clear() throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private func readEntry() throws -> Entry? {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Entry.self, from: data)
    }

    private func writeEntry(_ entry: Entry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(entry)
        try SidecarFile.write(data, to: fileURL)
    }
}
