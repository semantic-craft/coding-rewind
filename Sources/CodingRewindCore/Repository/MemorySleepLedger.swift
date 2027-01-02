// SPDX-License-Identifier: MIT

import Foundation

public struct MemorySleepBatchRecord: Codable, Equatable, Sendable {
    public let batchID: String
    public let createdAt: Date
    public let memoNames: [String]
    public let clusterCount: Int
    public let olderThanHours: Double
    public let similarityThreshold: Double
    public let undoneAt: Date?

    public init(
        batchID: String,
        createdAt: Date,
        memoNames: [String],
        clusterCount: Int,
        olderThanHours: Double,
        similarityThreshold: Double,
        undoneAt: Date? = nil
    ) {
        self.batchID = batchID
        self.createdAt = createdAt
        self.memoNames = memoNames
        self.clusterCount = clusterCount
        self.olderThanHours = olderThanHours
        self.similarityThreshold = similarityThreshold
        self.undoneAt = undoneAt
    }

    func markingUndone(at date: Date) -> MemorySleepBatchRecord {
        MemorySleepBatchRecord(
            batchID: batchID,
            createdAt: createdAt,
            memoNames: memoNames,
            clusterCount: clusterCount,
            olderThanHours: olderThanHours,
            similarityThreshold: similarityThreshold,
            undoneAt: undoneAt ?? date
        )
    }
}

public struct MemorySleepLedger: Sendable {
    public static let retentionSeconds: TimeInterval = 30 * 24 * 3600

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func loadBatches(now: Date = Date()) throws -> [MemorySleepBatchRecord] {
        // Writers atomically replace the ledger. A snapshot read needs no lock file.
        try readBatches().filter { !Self.isExpired($0, now: now) }.sorted(by: Self.newestFirst)
    }

    @discardableResult
    public func recordBatch(
        batchID: String = "sleep-\(UUID().uuidString.lowercased())",
        memoNames: [String],
        clusterCount: Int,
        olderThanHours: Double,
        similarityThreshold: Double,
        now: Date = Date()
    ) throws -> MemorySleepBatchRecord {
        var uniqueNames: [String] = []
        var seen: Set<String> = []
        for rawName in memoNames where seen.insert(rawName).inserted {
            uniqueNames.append(rawName)
        }
        let record = MemorySleepBatchRecord(
            batchID: batchID,
            createdAt: now,
            memoNames: uniqueNames,
            clusterCount: clusterCount,
            olderThanHours: olderThanHours,
            similarityThreshold: similarityThreshold,
            undoneAt: nil
        )
        try SidecarFileLock.withFileLock(at: fileURL) {
            var batches = try readBatches().filter { !Self.isExpired($0, now: now) }
            batches.append(record)
            batches.sort(by: Self.newestFirst)
            try writeLocked(batches)
        }
        return record
    }

    @discardableResult
    public func markUndone(batchID: String, now: Date = Date()) throws -> MemorySleepBatchRecord? {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let loaded = try readBatches()
            var retained = loaded.filter { !Self.isExpired($0, now: now) }
            var changed = retained.count != loaded.count
            var updatedRecord: MemorySleepBatchRecord?
            for idx in retained.indices where retained[idx].batchID == batchID {
                if retained[idx].undoneAt == nil {
                    retained[idx] = retained[idx].markingUndone(at: now)
                    changed = true
                }
                updatedRecord = retained[idx]
                break
            }
            if changed {
                retained.sort(by: Self.newestFirst)
                try writeLocked(retained)
            }
            return updatedRecord
        }
    }

    public func findBatch(id batchID: String, now: Date = Date()) throws -> MemorySleepBatchRecord? {
        try loadBatches(now: now).first { $0.batchID == batchID }
    }

    private static func isExpired(_ record: MemorySleepBatchRecord, now: Date) -> Bool {
        now.timeIntervalSince(record.createdAt) > retentionSeconds
    }

    private static func newestFirst(_ lhs: MemorySleepBatchRecord, _ rhs: MemorySleepBatchRecord) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.batchID < rhs.batchID
    }

    private func readBatches() throws -> [MemorySleepBatchRecord] {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode([MemorySleepBatchRecord].self, from: data)
        } catch {
            throw RewindError.ioError("Failed to decode sleep ledger \(fileURL.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func writeLocked(_ batches: [MemorySleepBatchRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(batches)
        try SidecarFile.write(data, to: fileURL)
    }
}
