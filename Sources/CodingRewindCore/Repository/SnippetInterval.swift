// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

/// An absolute, half-open capture interval. A new snapshot must agree with the
/// previous page's ordering and membership before its offset can be reused.
public struct SnippetInterval: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let cursor: String?

    public init(start: Date, end: Date, cursor: String? = nil) {
        self.start = start
        self.end = end
        self.cursor = cursor
    }

    enum PageError: LocalizedError {
        case invalidCursor
        var errorDescription: String? { "The snapshot or cursor changed. Restart the interval from page one." }
    }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func page(_ records: [SnippetRecord], limit: Int, status: SnippetStatusFilter,
              resolution: SnippetResolutionMode, pending: Int, baseURL: URL?) throws -> SnippetQueryResult {
        let instance = baseURL.map { digest($0.absoluteString) }
        let online = resolution == .online && instance != nil
        let rows = records.filter {
            $0.dataOrigin == .remote && $0.createdAt >= start && $0.createdAt < end
        }
        var snapshot = SHA256()
        func include(_ value: String) {
            snapshot.update(data: Data("\(value.utf8.count):\(value)".utf8))
        }
        include(instance ?? "")
        include(status.rawValue)
        include(String(start.timeIntervalSince1970))
        include(String(end.timeIntervalSince1970))
        // Re-check edits and comments as well as membership across pages.
        if cursor != nil || rows.count > limit {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            for item in rows { snapshot.update(data: try encoder.encode(item)) }
        }
        let tag = Data(snapshot.finalize()).base64EncodedString()
        var offset = 0
        if let cursor {
            let parts = cursor.split(separator: ".", omittingEmptySubsequences: false)
            guard online, parts.count == 2, parts[0] == tag, let index = Int(parts[1]),
                  index > 0, index < rows.count else { throw PageError.invalidCursor }
            offset = index
        }
        let stop = min(offset + min(max(limit, 1), 500), rows.count)
        let more = online && stop < rows.count
        var result = SnippetQueryResult(snippets: Array(rows[offset..<stop]), resolution: resolution,
                                        pendingOutboxCount: pending)
        result.sourceInstance = instance
        result.hasMore = more
        result.nextCursor = more ? "\(tag).\(stop)" : nil
        result.coverage = online && !more ? "complete" : "partial"
        return result
    }
}
