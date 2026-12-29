// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("Synthesizing changes only exact first-line state tokens and preserves the remaining bytes", arguments: ["pending", "ready"])
    func synthesizedTagPreservesVerbatimBytes(state: String) {
        let header = "#rewind/\(state) #rewind/has-ctx #source/macos #rewind/pending-extra #rewind/ready-made #rewind/has-ctx-more"
        let suffix = "\r\n\r\n> **Source:** [Notes](macos://macos)\r\n\r\n#rewind/pending #rewind/ready #rewind/has-ctx #rewind/synthesized\n  原样 e\u{301} 😀\t\r\n"
        let expected = "#rewind/synthesized #source/macos #rewind/pending-extra #rewind/ready-made #rewind/has-ctx-more" + suffix
        let actual = MemosWireFormat.replacingWithSynthesizedTag(header + suffix)
        #expect(Data(actual.utf8) == Data(expected.utf8))
        #expect(MemosWireFormat.replacingWithSynthesizedTag(actual) == actual)

        let unrelated = "#rewind/ready-made #source/macos\n\n#rewind/pending"
        #expect(MemosWireFormat.replacingWithSynthesizedTag(unrelated) == unrelated)
    }

    @Test("Memo state comes only from exact first-line tokens")
    func memoStateIgnoresBodyTags() {
        let now = Date(timeIntervalSince1970: 1_794_452_400)
        let cases: [(String, CardStatus?)] = [
            ("#rewind/pending\t#source/macos\n\n#rewind/ready", .pending),
            ("#rewind/ready #source/macos\n\n#rewind/synthesized", .ready),
            ("#rewind/pending #rewind/synthesized-extra\n\nbody", .pending),
            ("#rewind/pending-extra #source/macos\n\nbody", nil),
            ("#rewind/ready-made #source/macos\n\nbody", nil),
            ("#rewind/has-ctx #source/macos\n\nbody", nil),
            ("ordinary first line\n\n#rewind/ready", nil),
            ("\n#rewind/ready #source/macos\n\nbody", nil),
            ("#rewind/synthesized #source/macos\n\n#rewind/pending", nil)
        ]
        for (raw, expectedStatus) in cases {
            let card = MemosWireFormat.parseMemo(id: "memo-state", rawContent: raw, createdAt: now, now: now)
            #expect(card?.status == expectedStatus, "Input: \(raw)")
            if let card {
                #expect(card.rawContent == raw)
                #expect(card.verbatimText == raw.components(separatedBy: "\n\n").last)
            }
        }
    }

    @Test("HotCache repairs cached state from the first line and ignores body state tags")
    func hotCacheUsesHeaderState() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = HotCache(fileURL: dir.appendingPathComponent("hot_cache.json"))
        let now = Date(timeIntervalSince1970: 1_794_452_400)
        func card(_ id: String, _ raw: String, createdAt: Date? = nil) -> RewindCard {
            RewindCard(
                id: id, rawContent: raw, status: .ready, sourcePlatform: "macos",
                sourceTitle: "macos", verbatimText: "body", createdAt: createdAt ?? now,
                isOfflinePending: true
            )
        }
        let cards = [
            card("pending", "#rewind/pending #source/macos\n\n#rewind/ready"),
            card("ready", "#rewind/ready #source/macos\n\n#rewind/synthesized"),
            card("synthesized", "#rewind/synthesized #source/macos\n\n#rewind/pending"),
            card("prefix", "#rewind/pending-extra #source/macos\n\nbody"),
            card("body-only", "body\n\n#rewind/pending"),
            card("old", "#rewind/ready #source/macos\n\nbody", createdAt: now.addingTimeInterval(-RewindCard.hotWindowSeconds - 1))
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(cards).write(to: cache.fileURL)
        let loaded = cache.loadCards(now: now)
        #expect(Set(loaded.map(\.id)) == Set(["pending", "ready"]))
        #expect(loaded.first { $0.id == "pending" }?.status == .pending)
        #expect(loaded.first { $0.id == "ready" }?.verbatimText == "#rewind/synthesized")
        #expect(loaded.allSatisfy { $0.isOfflinePending })

        try cache.saveCards(cards, now: now)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode([RewindCard].self, from: Data(contentsOf: cache.fileURL))
        #expect(Set(saved.map(\.id)) == Set(["pending", "ready"]))
        #expect(saved.first { $0.id == "pending" }?.status == .pending)
    }

    @Test("MemosWireFormat round-trips middle dots and brackets in source titles and caps client clip IDs at 32 chars")
    func sourceLineRoundTripsMiddleDotsAndBracketsAndCapsClientClipID() throws {
        let now = try #require(MemosWireFormat.parseISO8601("2026-11-14T08:00:00Z"))
        let titles: [(title: String, url: String?, expectedURL: String?)] = [
            ("A · B", "https://chatgpt.com/c/1", "https://chatgpt.com/c/1"),
            ("[Draft v2] · Notes [WIP]", "https://claude.ai/chat/abc", "https://claude.ai/chat/abc"),
            ("[fn](args) · Session", "conversation://aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "conversation://aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
            ("Local · Window [1]", nil, nil)
        ]

        for sample in titles {
            let raw = try MemosWireFormat.formatRawMemoContent(
                verbatimText: "Verbatim body",
                sourcePlatform: "chatgpt",
                sourceTitle: sample.title,
                sourceURL: sample.url,
                capturedAt: now,
                hasContext: false
            )
            let parsed = try #require(MemosWireFormat.parseMemo(id: "memo-rt", rawContent: raw, createdAt: now, now: now))
            #expect(parsed.sourceTitle == sample.title)
            #expect(parsed.sourceURL == sample.expectedURL)
            #expect(parsed.verbatimText == "Verbatim body")
        }

        let noTimestamp = MemosWireFormat.parseSourceLine("[A · B](https://chatgpt.com/c/1)")
        #expect(noTimestamp.title == "A · B")
        #expect(noTimestamp.url == "https://chatgpt.com/c/1")

        let plainEscaped = MemosWireFormat.parseSourceLine("Draft \\[v2\\] · Notes · 2026-11-14T08:00:00Z")
        #expect(plainEscaped.title == "Draft [v2] · Notes")
        #expect(plainEscaped.url == nil)

        for candidateDate in [
            now,
            Date(timeIntervalSince1970: -500),
            Date.distantFuture,
            Date(timeIntervalSince1970: 1e25)
        ] {
            let clipID = MemosWireFormat.makeClientClipID(now: candidateDate)
            #expect(clipID.utf8.count <= 32)
            #expect(!clipID.hasSuffix("-"))
            #expect(MemosWireFormat.isValidMemoID(clipID))
            #expect(MemosWireFormat.isValidMemoID("\(clipID)-ctx"))
        }
    }

    @Test("MemosWireFormat parses CRLF enriched memos identically to LF while sanitizing and splitting Markdown source links safely")
    func crlfMemoParsingAndSourceURLSanitization() throws {
        let now = try #require(MemosWireFormat.parseISO8601("2026-11-14T12:00:00Z"))
        let verbatim = "\r\n  line one with CRLF\r\n\r\nline two"
        let crlfContent = [
            "#rewind/ready #source/chatgpt",
            "",
            "> **Title:** CRLF 卡片标题",
            "> **Session:** 跨平台换行解析",
            "> **Context:** 验证回车符不会破坏元数据匹配或污染正文。",
            "> **Keywords:** CRLF, WireFormat, Swift",
            "> **Source:** [ChatGPT \\[fn\\](x)](https://chatgpt.com/c/123) · 2026-11-14T11:55:00Z",
            ""
        ].joined(separator: "\r\n") + "\r\n" + verbatim

        let parsed = try #require(MemosWireFormat.parseMemo(
            id: "memos/crlf-card",
            rawContent: crlfContent,
            createdAt: now,
            now: now
        ))
        #expect(parsed.id == "crlf-card")
        #expect(parsed.status == .ready)
        #expect(parsed.sourcePlatform == "chatgpt")
        #expect(parsed.title == "CRLF 卡片标题")
        #expect(parsed.sessionTopic == "跨平台换行解析")
        #expect(parsed.contextSummary == "验证回车符不会破坏元数据匹配或污染正文。")
        #expect(parsed.keywords == ["CRLF", "WireFormat", "Swift"])
        #expect(parsed.sourceTitle == "ChatGPT [fn](x)")
        #expect(parsed.sourceURL == "https://chatgpt.com/c/123")
        #expect(parsed.verbatimText == verbatim)

        let sourceLine = MemosWireFormat.formatSourceLine(
            sourceTitle: "Spec [v1](draft)",
            sourcePlatform: "claude",
            sourceURL: "https://claude.ai/chat/a (b)/c",
            capturedAt: now
        )
        #expect(sourceLine == "> **Source:** [Spec \\[v1\\](draft)](https://claude.ai/chat/a%20%28b%29/c) · 2026-11-14T12:00:00Z")
        let roundTripped = MemosWireFormat.parseSourceLine(String(sourceLine.dropFirst("> **Source:** ".count)))
        #expect(roundTripped.title == "Spec [v1](draft)")
        #expect(roundTripped.url == "https://claude.ai/chat/a%20%28b%29/c")

        let unencodedBracketURL = MemosWireFormat.parseSourceLine("[Label \\[ok\\](1)](https://example.com/path?[inner](val) · 2026-11-14T12:00:00Z")
        #expect(unencodedBracketURL.title == "Label [ok](1)")
        #expect(unencodedBracketURL.url == "https://example.com/path?[inner](val")
    }
}
