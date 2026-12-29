// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Foundation
import Testing

@Suite("AntigravityCaptureContext Fastpath Tests")
struct AntigravityCaptureContextFastpathTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-agfast-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func readMessages(fromRaw raw: String, prefix: String) throws -> [ConversationContextSlicer.Message] {
        let dir = try makeTempDir(prefix)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl")
        try Data(raw.utf8).write(to: file)
        return try AntigravityCaptureContext.readMessages(from: file)
    }

    private func assertPair(_ pair: String, at leftOffset: Int, in line: String) {
        let bytes = Array(line.utf8)
        let needle = Array(pair.utf8)
        #expect(needle.count == 2)
        #expect(leftOffset >= 0 && leftOffset + 1 < bytes.count)
        #expect(bytes[leftOffset] == needle[0])
        #expect(bytes[leftOffset + 1] == needle[1])
    }

    private func mightYield(_ line: String) -> Bool {
        let bytes = Array(line.utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return false }
            return AntigravityCaptureContext.mightYieldMessage(base, count: buffer.count)
        }
    }

    @Test("AntigravityCaptureContext parses pretty whitespace, unicode escapes, step_index floats, and nested shapes")
    func adversarialFormatsAndTypes() throws {
        let lines = [
            #"   { "type" : "USER_INPUT" , "source" : "USER_EXPLICIT" , "step_index" : 0 , "content" : "pretty user" }   "#,
            #"{"type":"\u0055SER_INPUT","content":"escaped user","step_index":3.0}"#,
            #"{"type":"\u0050LANNER_RESPONSE","content":"escaped planner","step_index":7}"#,
            #"{"type":"PLANNER_RESPONSE","\u0063ontent":"escaped content key","step_index":3.5}"#,
            #"{"event":{"type":"MODEL_OUTPUT"},"text":"nested model text","step_index":true}"#,
            #"{"type":"PLANNER_RESPONSE","userInput":{"content":"nested userInput content"},"step_index":-4}"#,
            #"{"type":"USER_INPUT","userInput":{"source":"USER","content":"userInput nested"}}"#,
            #"{"type":"USER_INPUT"}"#,
            #"{"type":"PLANNER_RESPONSE","content":[{"text":"part one"},{"text":"part two"}]}"#,
            #"{"type":"PLANNER_RESPONSE","thinking":"tool call only without content"}"#,
            #"{"type":"USER_INPUT","source":"SYSTEM","content":"ignored system source"}"#,
            #"{"type":"GENERIC","content":"ignored generic line"}"#
        ]

        let parsed = try readMessages(fromRaw: lines.joined(separator: "\n") + "\n", prefix: "adversarial")
        #expect(parsed == [
            .init(role: .user, matchText: "pretty user", stepIndex: 0),
            .init(role: .user, matchText: "escaped user", stepIndex: nil),
            .init(role: .assistant, matchText: "escaped planner", stepIndex: 7),
            .init(role: .assistant, matchText: "escaped content key", stepIndex: nil),
            .init(role: .assistant, matchText: "nested model text", stepIndex: nil),
            .init(role: .assistant, matchText: "nested userInput content", stepIndex: nil),
            .init(role: .user, matchText: "userInput nested", stepIndex: nil),
            .init(role: .user, matchText: "", stepIndex: nil),
            .init(role: .assistant, matchText: "part one\npart two", stepIndex: nil)
        ])
    }

    @Test("AntigravityCaptureContext handles malformed lines, CRLF framing, empty lines, short lines, and missing trailing newline")
    func framingFaultToleranceAndShortLines() throws {
        let raw = [
            "",
            "x",
            "{}",
            #"{"a":1}"#,
            "123456789012345",
            #"{"type":"USER_INPUT","content":"line1\r\nline2\rline3\u2028sep\u2029e\u0301"}"# + "\r",
            "",
            "\r",
            #"{"type":"PLANNER_RESPONSE","content":"broken"#,
            #"{"type":"MODEL_OUTPUT","text":"tail without newline"}"#
        ].joined(separator: "\n")

        let parsed = try readMessages(fromRaw: raw, prefix: "framing")
        #expect(parsed == [
            .init(role: .user, matchText: "line1\nline2\nline3\u{2028}sep\u{2029}e\u{0301}"),
            .init(role: .assistant, matchText: "tail without newline")
        ])
    }

    @Test("AntigravityCaptureContext SIMD16 prefilter never misses tokens straddling 15..16 or 31..32 chunk boundaries")
    func simd16ChunkBoundaryCoverage() throws {
        let userAt15 = #"  {"type":"USER_INPUT","content":"u15"}"#
        assertPair("_I", at: 15, in: userAt15)

        let userAt31 = String(repeating: " ", count: 18) + #"{"type":"USER_INPUT","content":"u31"}"#
        assertPair("_I", at: 31, in: userAt31)

        let modelAt15 = #" {"type":"MODEL_OUTPUT","content":"m15"}"#
        assertPair("_O", at: 15, in: modelAt15)

        let modelAt31 = String(repeating: " ", count: 17) + #"{"type":"MODEL_OUTPUT","content":"m31"}"#
        assertPair("_O", at: 31, in: modelAt31)

        let plannerAt31 = String(repeating: " ", count: 15) + #"{"type":"PLANNER_RESPONSE","content":"p31"}"#
        assertPair("_R", at: 31, in: plannerAt31)

        let escapeAt15 = #"{"type":"PLANNE\u0052_RESPONSE","content":"e15"}"#
        assertPair(#"\u"#, at: 15, in: escapeAt15)

        let escapeAt31 = String(repeating: " ", count: 16) + #"{"type":"PLANNE\u0052_RESPONSE","content":"e31"}"#
        assertPair(#"\u"#, at: 31, in: escapeAt31)

        let contentQuoteAt30 = #"{"type":"MODEL_OUTPUT","k":12,"content":"c30"}"#
        assertPair(#""c"#, at: 30, in: contentQuoteAt30)
        let contentQuoteAt31 = #"{"type":"MODEL_OUTPUT","k":123,"content":"c31"}"#
        assertPair(#""c"#, at: 31, in: contentQuoteAt31)

        let textQuoteAt31 = #"{"type":"MODEL_OUTPUT","k":123,"text":"t31"}"#
        assertPair(#""t"#, at: 31, in: textQuoteAt31)

        let userInputQuoteAt31 = #"{"type":"MODEL_OUTPUT","k":123,"userInput":{"content":"ui31"}}"#
        assertPair(#""u"#, at: 31, in: userInputQuoteAt31)

        let plannerDirectAt15 = #"{"aaa":"PLANNER_RESPONSE","content":"r15"}"#
        assertPair("_R", at: 15, in: plannerDirectAt15)
        #expect(mightYield(plannerDirectAt15))

        let plannerDirectAt15NoContent = #"{"aaa":"PLANNER_RESPONSE","thinking":"none"}"#
        assertPair("_R", at: 15, in: plannerDirectAt15NoContent)
        #expect(!mightYield(plannerDirectAt15NoContent))

        let shortTextAt15 = #"{"aaa":"MODEL_OUTPUT"}"#
        #expect(!mightYield(shortTextAt15))
        let directTextBoundary15 = #"{"a":"text","b":"MODEL_OUTPUT"}"#
        #expect(mightYield(directTextBoundary15))

        let lines = [
            userAt15,
            userAt31,
            modelAt15,
            modelAt31,
            plannerAt31,
            escapeAt15,
            escapeAt31,
            contentQuoteAt30,
            contentQuoteAt31,
            textQuoteAt31,
            userInputQuoteAt31
        ]
        let parsed = try readMessages(fromRaw: lines.joined(separator: "\n") + "\n", prefix: "simd-bounds")
        #expect(parsed.map(\.matchText) == [
            "u15", "u31", "m15", "m31", "p31", "e15", "e31", "c30", "c31", "t31", "ui31"
        ])
        #expect(parsed.map(\.role) == [
            .user, .user, .assistant, .assistant, .assistant,
            .assistant, .assistant, .assistant, .assistant, .assistant, .assistant
        ])
    }

    @Test("AntigravityCaptureContext SIMD16 prefilter holds across every alignment offset 0...35")
    func simd16ExhaustiveAlignmentSweep() throws {
        var lines: [String] = []
        var expectedTexts: [String] = []
        for pad in 0...35 {
            let ws = String(repeating: " ", count: pad)
            lines.append(#"\#(ws){"type":"USER_INPUT","content":"u\#(pad)"}"#)
            expectedTexts.append("u\(pad)")
            lines.append(#"\#(ws){"type":"PLANNER_RESPONSE","content":"p\#(pad)"}"#)
            expectedTexts.append("p\(pad)")
            lines.append(#"\#(ws){"type":"MODEL_OUTPUT","text":"m\#(pad)"}"#)
            expectedTexts.append("m\(pad)")
            lines.append(#"\#(ws){"type":"PLANNER_RESPONSE","userInput":{"content":"ui\#(pad)"}}"#)
            expectedTexts.append("ui\(pad)")
            lines.append(#"\#(ws){"type":"\u0055SER_INPUT","content":"eu\#(pad)"}"#)
            expectedTexts.append("eu\(pad)")
            lines.append(#"\#(ws){"type":"PLANNER_RESPONSE","\u0063ontent":"ec\#(pad)"}"#)
            expectedTexts.append("ec\(pad)")
            lines.append(#"\#(ws){"type":"GENERIC","content":"skip\#(pad)"}"#)
            lines.append(#"\#(ws){"type":"PLANNER_RESPONSE","thinking":"skip\#(pad)"}"#)
        }
        let parsed = try readMessages(fromRaw: lines.joined(separator: "\n") + "\n", prefix: "simd-sweep")
        #expect(parsed.map(\.matchText) == expectedTexts)
    }
}

@Suite("ConversationContextSlicer Line Ending Fastpath Tests")
struct ConversationContextSlicerLineEndingTests {
    @Test("ConversationContextSlicer.normalizeLineEndings preserves Unicode scalars while normalizing CRLF and CR")
    func normalizeLineEndingsEquivalence() throws {
        let cases: [(input: String, expected: String)] = [
            ("", ""),
            ("plain\nlines\nonly", "plain\nlines\nonly"),
            ("a\r\nb\r\nc", "a\nb\nc"),
            ("a\rb\rc", "a\nb\nc"),
            ("mix\r\nthen\rthen\nend", "mix\nthen\nthen\nend"),
            ("line\u{2028}para\u{2029}kept", "line\u{2028}para\u{2029}kept"),
            ("line\u{2028}\r\npara\u{2029}\rkept", "line\u{2028}\npara\u{2029}\nkept"),
            ("cafe\u{0301}\nplain", "cafe\u{0301}\nplain"),
            ("cafe\u{0301}\r\ncrlf", "cafe\u{0301}\ncrlf"),
            ("中文\n世界", "中文\n世界"),
            ("中文\r\n世界\r结束", "中文\n世界\n结束"),
            ("中文\r\u{0301}世界", "中文\r\u{0301}世界")
        ]

        for sample in cases {
            let actual = ConversationContextSlicer.normalizeLineEndings(sample.input)
            #expect(actual == sample.expected)
            #expect(Array(actual.utf8) == Array(sample.expected.utf8))

            let jsonData = try JSONSerialization.data(withJSONObject: ["text": sample.input])
            let decoded = try #require(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
            let bridged = try #require(decoded["text"] as? String)
            let bridgedActual = ConversationContextSlicer.normalizeLineEndings(bridged)
            #expect(bridgedActual == sample.expected)
            #expect(Array(bridgedActual.utf8) == Array(sample.expected.utf8))
        }
    }
}
