// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import os

public struct OutboxEntry: Codable, Equatable, Sendable {
    public let clientClipId: String
    public let memoContent: String
    public let commentContent: String?
    public let createdAt: Date
    public let original: ClipOriginal?
    public private(set) var originalUploadAttempted: Bool?
    public private(set) var remoteMemoID: String?

    public var remoteMemoCreated: Bool { remoteMemoID != nil }

    public init(
        clientClipId: String, memoContent: String, commentContent: String?,
        createdAt: Date = Date(), original: ClipOriginal? = nil
    ) {
        self.clientClipId = clientClipId
        self.memoContent = memoContent
        self.commentContent = commentContent
        self.createdAt = createdAt
        self.original = original
    }

    func markingOriginalUploadAttempt() -> Self {
        var entry = self
        entry.originalUploadAttempted = true
        return entry
    }

    func markingRemoteMemoCreated(id: String) -> Self {
        var entry = self
        entry.remoteMemoID = id
        return entry
    }

    fileprivate func matchesExcludingConcurrentDeliveryFlags(_ expected: Self) -> Bool {
        clientClipId == expected.clientClipId &&
        createdAt == expected.createdAt &&
        original == expected.original &&
        memoContent.utf8.elementsEqual(expected.memoContent.utf8) &&
        commentContent.map { Data($0.utf8) } == expected.commentContent.map { Data($0.utf8) } &&
        (originalUploadAttempted == expected.originalUploadAttempted
            || (expected.original != nil && expected.originalUploadAttempted == nil && originalUploadAttempted == true)) &&
        (remoteMemoID == expected.remoteMemoID || (expected.remoteMemoID == nil && remoteMemoID != nil))
    }

    fileprivate var persistedSnapshot: Self {
        var entry = Self(
            clientClipId: clientClipId, memoContent: memoContent, commentContent: commentContent,
            createdAt: Date(timeIntervalSince1970: floor(createdAt.timeIntervalSince1970)), original: original
        )
        entry.originalUploadAttempted = originalUploadAttempted
        entry.remoteMemoID = remoteMemoID
        return entry
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.clientClipId == rhs.clientClipId &&
        lhs.createdAt == rhs.createdAt &&
        lhs.original == rhs.original &&
        lhs.originalUploadAttempted == rhs.originalUploadAttempted &&
        lhs.remoteMemoID == rhs.remoteMemoID &&
        lhs.memoContent.utf8.elementsEqual(rhs.memoContent.utf8) &&
        lhs.commentContent.map { Data($0.utf8) } == rhs.commentContent.map { Data($0.utf8) }
    }
}

final class OriginalOperationLease: Sendable {
    private let fdLock: OSAllocatedUnfairLock<Int32>
    let clipID: String

    init(fd: Int32, clipID: String) {
        self.fdLock = OSAllocatedUnfairLock(initialState: fd)
        self.clipID = clipID
    }

    func release() {
        fdLock.withLock { fd in
            guard fd >= 0 else { return }
            let descriptor = fd
            fd = -1
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    deinit {
        release()
    }
}

public struct OutboxDeadLetterEntry: Codable, Equatable, Sendable {
    public let entry: OutboxEntry
    public let statusCode: Int?
    public let reason: String
    public let quarantinedAt: Date

    public init(
        entry: OutboxEntry,
        statusCode: Int?,
        reason: String,
        quarantinedAt: Date = Date()
    ) {
        self.entry = entry
        self.statusCode = statusCode
        self.reason = reason
        self.quarantinedAt = quarantinedAt
    }
}

public struct OfflineOutbox: Sendable {
    public let fileURL: URL

    public var deadLetterFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("outbox_dead_letter.jsonl", isDirectory: false)
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func loadDeadLetterEntries() -> [OutboxDeadLetterEntry] {
        (try? readDeadLetterEntries()) ?? []
    }

    private func readDeadLetterEntries() throws -> [OutboxDeadLetterEntry] {
        guard let data = try SidecarFile.read(at: deadLetterFileURL), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                try? decoder.decode(OutboxDeadLetterEntry.self, from: Data(line.utf8))
            }
    }

    public func quarantine(
        _ entry: OutboxEntry,
        statusCode: Int?,
        reason: String,
        now: Date = Date()
    ) throws {
        try appendDeadLetters([
            OutboxDeadLetterEntry(
                entry: entry,
                statusCode: statusCode,
                reason: reason,
                quarantinedAt: now
            )
        ])
    }

    private func appendDeadLetters(_ newEntries: [OutboxDeadLetterEntry]) throws {
        guard !newEntries.isEmpty else { return }
        try SidecarFileLock.withFileLock(at: deadLetterFileURL) {
            var existing = try readDeadLetterEntries()
            existing.append(contentsOf: newEntries)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let lines = try existing.map { record -> String in
                let lineData = try encoder.encode(record)
                return String(decoding: lineData, as: UTF8.self)
            }
            try SidecarFile.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: deadLetterFileURL)
        }
    }

    /// Returns deterministic non-retryable failure metadata for poison-pill outbox entries,
    /// or nil when the error is transient (network, 5xx, 401, 403, 408, 409, ordinary 429 rate-limit) and should retry.
    public static func nonRetryableFailure(for error: any Error) -> (statusCode: Int?, reason: String)? {
        if let rewindError = error as? RewindError {
            switch rewindError {
            case .httpError(let statusCode, let body):
                guard (400..<500).contains(statusCode) else {
                    return nil
                }
                if statusCode == 401 || statusCode == 403 || statusCode == 408 || statusCode == 409 {
                    return nil
                }
                if statusCode == 429 {
                    guard isDeterministic429Body(body) else {
                        return nil
                    }
                    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (statusCode: 429, reason: trimmed.isEmpty ? "HTTP 429 RESOURCE_EXHAUSTED" : trimmed)
                }
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                return (statusCode: statusCode, reason: trimmed.isEmpty ? "HTTP \(statusCode)" : trimmed)
            case .invalidClipID(let clipID):
                return (statusCode: nil, reason: "Invalid clip ID: \(clipID)")
            case .invalidOriginal:
                return (statusCode: nil, reason: "Invalid original attachment")
            default:
                return nil
            }
        }
        return nil
    }

    private static func isDeterministic429Body(_ body: String) -> Bool {
        let lower = body.lowercased()
        let directSignals = [
            "resource_exhausted",
            "content length",
            "content_length",
            "content too long",
            "too large",
            "exceeds maximum",
            "exceeds the maximum",
            "exceeds limit",
            "length limit",
            "max length",
            "maximum length",
            "character limit",
            "byte limit",
            "max_length",
            "payload too large"
        ]
        if directSignals.contains(where: { lower.contains($0) }) {
            return true
        }
        let hasGRPCResourceExhaustedCode = lower.contains("\"code\":8") || lower.contains("\"code\": 8")
        if hasGRPCResourceExhaustedCode {
            let sizeHints = ["content", "length", "limit", "exceed", "too long", "too large", "bytes", "characters"]
            return sizeHints.contains(where: { lower.contains($0) })
        }
        return false
    }

    public func loadEntries() -> [OutboxEntry] {
        (try? readEntries()) ?? []
    }

    // A metadata projection must never be used for delivery or a queue rewrite.
    struct Metadata {
        let clientClipId: String
        let memoContent: String
        let createdAt: Date

        init(_ entry: OutboxEntry) {
            clientClipId = entry.clientClipId
            memoContent = entry.memoContent
            createdAt = entry.createdAt
        }
    }

    func loadMetadataEntries(environment: [String: String] = [:]) -> [Metadata] {
        guard SnippetRepository.queryFastPath(environment) else { return loadEntries().map(Metadata.init) }
        guard let data = try? SidecarFile.read(at: fileURL), !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Reuse the full schema (including optional fields), replacing only the attachment decoder.
        decoder.dataDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let encoded = try container.decode(String.self)
            guard Self.validBase64(encoded) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid original data")
            }
            return Data()
        }
        var result: [Metadata] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data.withUnsafeBytes { bytes -> Int in
                guard let base = bytes.baseAddress,
                      let newline = memchr(base + start, 10, bytes.count - start) else { return data.endIndex }
                return UnsafeRawPointer(newline) - base
            }
            if start < end, let entry = try? decoder.decode(OutboxEntry.self, from: data[start..<end]) {
                result.append(Metadata(entry))
            }
            start = end + 1
        }
        return result
    }

    private static let base64Alphabet: [Bool] = {
        var table = Array(repeating: false, count: 256)
        for byte in 65...90 { table[byte] = true }   // A-Z
        for byte in 97...122 { table[byte] = true }  // a-z
        for byte in 48...57 { table[byte] = true }   // 0-9
        table[43] = true                             // +
        table[47] = true                             // /
        return table
    }()

    private static func validBase64(_ encoded: String) -> Bool {
        var encoded = encoded
        return encoded.withUTF8 { bytes in
            if bytes.isEmpty { return true }
            guard bytes.count.isMultiple(of: 4) else { return false }
            let padding = bytes.last == 61 ? (bytes.dropLast().last == 61 ? 2 : 1) : 0
            return bytes.dropLast(padding).allSatisfy { base64Alphabet[Int($0)] }
        }
    }

    private func readEntries() throws -> [OutboxEntry] {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                try? decoder.decode(OutboxEntry.self, from: Data(line.utf8))
            }
    }

    public func enqueue(_ entry: OutboxEntry) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            var existing = try readEntries()
            if let idx = existing.firstIndex(where: { $0.clientClipId == entry.clientClipId }) {
                let previous = existing[idx]
                var merged = previous.originalUploadAttempted == true && previous.original == entry.original
                    ? entry.markingOriginalUploadAttempt()
                    : entry
                if merged.remoteMemoID == nil, let prevRemoteID = previous.remoteMemoID {
                    merged = merged.markingRemoteMemoCreated(id: prevRemoteID)
                }
                existing[idx] = merged
            } else {
                existing.append(entry)
            }
            guard existing.reduce(0, { $0 + ($1.original?.data.count ?? 0) }) <= 64 * 1024 * 1024 else {
                throw RewindError.ioError("Originals waiting to sync exceed 64 MiB.")
            }
            try writeEntries(existing)
        }
    }

    @discardableResult
    public func removeEntry(clientClipId: String) throws -> Bool {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let current = try readEntries()
            let remaining = current.filter { $0.clientClipId != clientClipId }
            let removed = remaining.count != current.count
            if removed {
                try writeEntries(remaining)
            }
            return removed
        }
    }

    func replaceEntry(_ original: OutboxEntry, with updated: OutboxEntry) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            var entries = try readEntries()
            guard let index = entries.firstIndex(where: {
                $0 == original || $0.matchesExcludingConcurrentDeliveryFlags(original)
            }) else {
                throw RewindError.snippetNotFound(original.clientClipId)
            }
            var merged = entries[index].originalUploadAttempted == true
                ? updated.markingOriginalUploadAttempt() : updated
            if let remoteID = entries[index].remoteMemoID ?? updated.remoteMemoID {
                merged = merged.markingRemoteMemoCreated(id: remoteID)
            }
            entries[index] = merged
            try writeEntries(entries)
        }
    }

    func removeEntry(matching entry: OutboxEntry) throws {
        let snapshot = entry.persistedSnapshot
        try SidecarFileLock.withFileLock(at: fileURL) {
            let current = try readEntries()
            let remaining = current.filter {
                !($0 == snapshot
                    || $0.matchesExcludingConcurrentDeliveryFlags(snapshot)
                    || snapshot.matchesExcludingConcurrentDeliveryFlags($0))
            }
            if remaining.count != current.count {
                try writeEntries(remaining)
            }
        }
    }

    func beginOriginalOperation(clipID: String) throws -> OriginalOperationLease {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bucket = ClipOriginal.attachmentID(for: clipID).suffix(2)
        let lockURL = directory.appendingPathComponent("original-\(bucket).lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RewindError.ioError("open original operation lease errno=\(errno)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(fd)
            if error == EWOULDBLOCK { throw RewindError.originalBusy }
            throw RewindError.ioError("flock original operation lease errno=\(error)")
        }
        return OriginalOperationLease(fd: fd, clipID: clipID)
    }

    private func markRemoteMemoCreated(matching entry: OutboxEntry, remoteMemoID: String) throws {
        let snapshot = entry.persistedSnapshot
        let marked = snapshot.markingRemoteMemoCreated(id: remoteMemoID)
        guard snapshot != marked else { return }
        try SidecarFileLock.withFileLock(at: fileURL) {
            var current = try readEntries()
            guard let index = current.firstIndex(where: { $0 == snapshot }) else { return }
            current[index] = marked
            try writeEntries(current)
        }
    }

    func deliver(
        _ entry: OutboxEntry, using client: MemosClient, baseURL: URL, token: String,
        originalLease: OriginalOperationLease? = nil,
        onRemoteMemoCreated: (@Sendable (String) -> Void)? = nil
    ) async throws -> (entry: OutboxEntry, card: RewindCard) {
        let ownedLease = (entry.original != nil && originalLease?.clipID != entry.clientClipId)
            ? try beginOriginalOperation(clipID: entry.clientClipId)
            : nil
        defer { ownedLease?.release() }
        let (sending, originalUploadAlreadyAttempted): (OutboxEntry, Bool) = if entry.original != nil {
            try SidecarFileLock.withFileLock(at: fileURL) {
                var current = try readEntries()
                let marked = entry.markingOriginalUploadAttempt()
                guard let index = current.firstIndex(where: { $0 == entry || $0 == marked }) else {
                    throw RewindError.snippetNotFound(entry.clientClipId)
                }
                let alreadyAttempted = current[index].originalUploadAttempted == true
                if current[index] != marked {
                    current[index] = marked
                    try writeEntries(current)
                }
                return (marked, alreadyAttempted)
            }
        } else {
            (entry, false)
        }
        let createdRemoteIDBox = OSAllocatedUnfairLock<String?>(initialState: sending.remoteMemoID)
        let card = try await client.createClip(
            clientClipId: sending.clientClipId,
            content: sending.memoContent,
            contextComment: sending.commentContent,
            baseURL: baseURL,
            token: token,
            fallbackCreatedAt: sending.createdAt,
            original: sending.original,
            originalUploadAlreadyAttempted: originalUploadAlreadyAttempted,
            onRemoteMemoCreated: { serverID in
                createdRemoteIDBox.withLock { $0 = serverID }
                onRemoteMemoCreated?(serverID)
                _ = try? self.markRemoteMemoCreated(matching: sending, remoteMemoID: serverID)
            }
        )
        let finalEntry = createdRemoteIDBox.withLock { $0 }.map { sending.markingRemoteMemoCreated(id: $0) } ?? sending
        return (finalEntry, card)
    }

    @discardableResult
    public func flush(
        using client: MemosClient,
        baseURL: URL,
        token: String
    ) async throws -> (flushed: [(clientClipId: String, card: RewindCard)], remaining: [OutboxEntry]) {
        let result = try await flushDetailed(using: client, baseURL: baseURL, token: token)
        return (result.flushed, result.remaining)
    }

    func flushDetailed(
        using client: MemosClient,
        baseURL: URL,
        token: String,
        now: Date = Date()
    ) async throws -> (
        flushed: [(clientClipId: String, card: RewindCard)],
        remaining: [OutboxEntry],
        quarantined: [OutboxDeadLetterEntry]
    ) {
        let entries = try readEntries()
        guard !entries.isEmpty else { return ([], [], []) }

        var flushed: [(clientClipId: String, card: RewindCard)] = []
        var sentEntries: [String: OutboxEntry] = [:]
        var deadLetterCandidates: [String: (entry: OutboxEntry, statusCode: Int?, reason: String)] = [:]

        for entry in entries {
            do {
                let delivered = try await deliver(entry, using: client, baseURL: baseURL, token: token)
                flushed.append((clientClipId: entry.clientClipId, card: delivered.card))
                sentEntries[entry.clientClipId] = delivered.entry
            } catch {
                if let failure = Self.nonRetryableFailure(for: error) {
                    deadLetterCandidates[entry.clientClipId] = (entry, failure.statusCode, failure.reason)
                }
                continue
            }
        }

        let (remaining, quarantined) = try SidecarFileLock.withFileLock(at: fileURL) {
            let current = try readEntries()
            var nextRemaining: [OutboxEntry] = []
            var toQuarantine: [OutboxDeadLetterEntry] = []
            nextRemaining.reserveCapacity(current.count)

            for entry in current {
                if let sent = sentEntries[entry.clientClipId]?.persistedSnapshot,
                   entry == sent
                    || entry.matchesExcludingConcurrentDeliveryFlags(sent)
                    || sent.matchesExcludingConcurrentDeliveryFlags(entry) {
                    continue
                }
                if let candidate = deadLetterCandidates[entry.clientClipId] {
                    let snapshot = candidate.entry.persistedSnapshot
                    if entry == snapshot
                        || entry.matchesExcludingConcurrentDeliveryFlags(snapshot)
                        || snapshot.matchesExcludingConcurrentDeliveryFlags(entry) {
                        toQuarantine.append(
                            OutboxDeadLetterEntry(
                                entry: entry,
                                statusCode: candidate.statusCode,
                                reason: candidate.reason,
                                quarantinedAt: now
                            )
                        )
                        continue
                    }
                }
                nextRemaining.append(entry)
            }

            if !toQuarantine.isEmpty {
                try appendDeadLetters(toQuarantine)
            }
            if nextRemaining.count != current.count {
                try writeEntries(nextRemaining)
            }
            return (nextRemaining, toQuarantine)
        }
        return (flushed, remaining, quarantined)
    }

    private func writeEntries(_ entries: [OutboxEntry]) throws {
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let lines = try entries.map { entry -> String in
            let lineData = try encoder.encode(entry)
            return String(decoding: lineData, as: UTF8.self)
        }
        try SidecarFile.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: fileURL)
    }
}
