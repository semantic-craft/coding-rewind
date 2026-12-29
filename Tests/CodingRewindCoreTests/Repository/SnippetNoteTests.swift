// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Foundation
import Testing

@Test("Note merges keep the latest supplied version and sort equal timestamps by ID")
func mergedNotesPreserveReplacementBytes() {
    let time = Date(timeIntervalSince1970: 42)
    let stale = SnippetNote(id: "b", author: "user", content: "stale", createdAt: time)
    let replacement = SnippetNote(id: "b", author: "user", content: "e\u{301}\r\n", createdAt: time)
    let peer = SnippetNote(id: "a", author: "user", content: "peer", createdAt: time)
    let first = SnippetNote(id: "z", author: "user", content: "first", createdAt: time.addingTimeInterval(-1))
    let merged = SnippetNote.merged([stale, peer, first, replacement])
    #expect(merged.map(\.id) == ["z", "a", "b"])
    #expect(merged.last?.content.utf8.elementsEqual([101, 204, 129, 13, 10]) == true)
    #expect(LocalNotesStore.sortAndDeduplicate([stale, peer, first, replacement]) == merged)
}
