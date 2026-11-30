// SPDX-License-Identifier: MIT

import AppKit
@testable import CodingRewindApp
import Testing

@MainActor
struct StatusTextTrayTests {
    @Test("The tray accepts selected text with its original UTF-8 bytes")
    func preservesText() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = "  if ready:\n\tsend(\"你好\")  \n"
        board.setString(original, forType: .string)
        let dropped = try #require(StatusTextDropView.text(from: board))
        #expect(Array(dropped.utf8) == Array(original.utf8))
    }

    @Test("Files and the tray's own cards cannot create a new text clip")
    func rejectsNonSelectionDrags() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("reference.txt", forType: .string)
        board.setString("file:///reference.txt", forType: .fileURL)
        #expect(StatusTextDropView.text(from: board) == nil)

        board.clearContents()
        board.setString("already saved", forType: .string)
        board.setData(Data(), forType: StatusTextDropView.cardMarker)
        #expect(StatusTextDropView.text(from: board) == nil)
    }
}
