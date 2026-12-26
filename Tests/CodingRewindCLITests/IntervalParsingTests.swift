// SPDX-License-Identifier: MIT
@testable import CodingRewindCLI
import CodingRewindCore
import Testing

@Test func intervalParsing() throws {
    let flags = ["coding-rewind", "list", "--fresh", "--json"]
    let range = ["--since", "2026-12-25T16:00:00.000Z", "--before", "2026-12-27T00:00:00+08:00"]
    let command = try CLIParser.parse(arguments: flags + range + ["--limit", "500", "--cursor", "token"])
    guard case .list(let query, _, _, _) = command else { Issue.record("Expected list"); return }
    #expect(query.interval?.cursor == "token")
    #expect(query.windowHours == nil)
    let interval = try #require(query.interval)
    #expect(interval.end.timeIntervalSince(interval.start) == 86400)
    for bad in [flags + ["--cursor", "abc"], flags + range + ["--window", "24h"],
                flags + range + ["--before", "bad"], Array(flags.dropLast()) + range] {
        #expect(throws: CLIValidationError.self) { _ = try CLIParser.parse(arguments: bad) }
    }
}
