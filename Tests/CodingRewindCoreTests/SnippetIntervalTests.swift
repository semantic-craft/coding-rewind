// SPDX-License-Identifier: MIT
@testable import CodingRewindCore
import Foundation
import Testing

struct SnippetIntervalTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    private func row(_ id: String, _ offset: Double = 0, _ origin: SnippetDataOrigin = .remote, body: String = "Test") -> SnippetRecord {
        SnippetRecord(id: id, status: .ready, sourcePlatform: "fixture",
                      sourceTitle: "QA", verbatimText: body, createdAt: epoch.addingTimeInterval(offset),
                      dataOrigin: origin)
    }

    private func page(_ rows: [SnippetRecord], cursor: String? = nil,
                      mode: SnippetResolutionMode = .online) throws -> SnippetQueryResult {
        try SnippetInterval(start: epoch, end: epoch.addingTimeInterval(60), cursor: cursor)
            .page(rows, limit: 500, status: .active, resolution: mode, pending: 0,
                  baseURL: URL(string: "https://example.invalid"))
    }

    @Test(arguments: [0, 49, 50, 51, 499, 500, 501])
    func equalTimestampsAndBoundaries(count: Int) throws {
        let eligible = (0..<count).map { row(String(format: "%04d", $0)) }
        let rows = [row("upper", 60)] + eligible + [row("local", 0, .offlinePending), row("early", -1)]
        let first = try page(rows)
        #expect(first.hasMore == (count > 500))
        #expect(first.snippets == Array(eligible.prefix(500)))
        if count > 500 {
            let cursor = try #require(first.nextCursor)
            let last = try page(rows, cursor: cursor)
            let edited = rows.map { $0.id == "0001" ? row("0001", body: "Changed") : $0 }
            #expect(throws: SnippetInterval.PageError.self) { _ = try page(edited, cursor: cursor) }
            #expect(last.coverage == "complete")
            #expect(last.nextCursor == nil)
            #expect(first.snippets + last.snippets == eligible)
            #expect(throws: SnippetInterval.PageError.self) {
                _ = try page(rows + [row("late")], cursor: cursor)
            }
        } else {
            #expect(first.coverage == "complete")
        }
        #expect(try page(rows, mode: .localOnly).coverage == "partial")
    }
}
