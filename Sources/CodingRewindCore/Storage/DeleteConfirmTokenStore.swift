// SPDX-License-Identifier: MIT

import Foundation
import Security

public struct DeleteConfirmPreparation: Codable, Equatable, Sendable {
    public let id: String
    public let confirmToken: String
    public let expiresAt: Date
    public let ttlSeconds: Int

    public init(id: String, confirmToken: String, expiresAt: Date, ttlSeconds: Int = DeleteConfirmTokenStore.defaultTTLSeconds) {
        self.id = id
        self.confirmToken = confirmToken
        self.expiresAt = expiresAt
        self.ttlSeconds = ttlSeconds
    }
}

public struct DeleteConfirmTokenStore: Sendable {
    public static let defaultTTLSeconds = 60
    private static let maxStoredTokens = 128

    private struct StoredToken: Codable, Equatable {
        let id: String
        let token: String
        let expiresAtUnix: Double
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func issue(
        for snippetID: String,
        now: Date = Date(),
        ttlSeconds: Int = DeleteConfirmTokenStore.defaultTTLSeconds
    ) throws -> DeleteConfirmPreparation {
        let normalizedID = try MemosWireFormat.normalizeSnippetID(snippetID)
        let effectiveTTL = max(1, ttlSeconds)
        let token = try Self.generateRandomHexToken()
        let expiresAt = now.addingTimeInterval(TimeInterval(effectiveTTL))
        let nowUnix = now.timeIntervalSince1970

        try SidecarFileLock.withFileLock(at: fileURL) {
            var entries = try loadTokensLocked().filter { nowUnix < $0.expiresAtUnix }
            entries.append(StoredToken(id: normalizedID, token: token, expiresAtUnix: expiresAt.timeIntervalSince1970))
            if entries.count > Self.maxStoredTokens {
                entries.removeFirst(entries.count - Self.maxStoredTokens)
            }
            try writeTokensLocked(entries)
        }
        return DeleteConfirmPreparation(
            id: normalizedID,
            confirmToken: token,
            expiresAt: expiresAt,
            ttlSeconds: effectiveTTL
        )
    }

    public func consume(token rawToken: String, for snippetID: String, now: Date = Date()) throws -> Bool {
        let normalizedID = try MemosWireFormat.normalizeSnippetID(snippetID)
        let candidate = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return false }
        let nowUnix = now.timeIntervalSince1970

        return try SidecarFileLock.withFileLock(at: fileURL) {
            let loaded = try loadTokensLocked()
            var live = loaded.filter { nowUnix < $0.expiresAtUnix }
            let hadExpired = live.count != loaded.count

            var matchedIndex: Int?
            for (idx, entry) in live.enumerated() {
                if entry.id == normalizedID && Self.constantTimeEquals(entry.token, candidate) {
                    matchedIndex = idx
                    break
                }
            }
            if let matchedIndex {
                live.remove(at: matchedIndex)
                try writeTokensLocked(live)
                return true
            }
            if hadExpired {
                try writeTokensLocked(live)
            }
            return false
        }
    }

    private func loadTokensLocked() throws -> [StoredToken] {
        guard let data = try SidecarFile.read(at: fileURL, maxBytes: 512 * 1024), !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([StoredToken].self, from: data)) ?? []
    }

    private func writeTokensLocked(_ entries: [StoredToken]) throws {
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(entries)
        try AtomicFile.writeData(data, to: fileURL, permissions: 0o600)
    }

    private static func generateRandomHexToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw RewindError.ioError("SecRandomCopyBytes status=\(status)")
        }
        let hexDigits: [Character] = Array("0123456789abcdef")
        var chars: [Character] = []
        chars.reserveCapacity(32)
        for byte in bytes {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(chars)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }
}
