// SPDX-License-Identifier: MIT

@testable import CodingRewindApp
import CodingRewindCore
import ApplicationServices
import Testing

struct NativeChatCaptureTests {
    @Test("Native ChatGPT selected HTML retains inline Markdown and exact line breaks")
    func selectedHTMLMarkdown() {
        let plain = "REWIND-NATIVE-A-20261114\n第二行：蓝色叶子与 alpha = 42。\n第三行：中文原文保持完整。"
        let html = "<meta charset='utf-8'><span>REWIND-NATIVE-A-20261114</span><br><span>第二行：</span><strong><span>蓝色叶子</span></strong><span>与 </span><code dir=\"ltr\">alpha = 42</code><span>。</span><br><span>第三行：中文原文保持完整。</span>"
        #expect(NativeSelectionMarkdown.convert(html: html, plainText: plain) == "REWIND-NATIVE-A-20261114\n第二行：**蓝色叶子**与 `alpha = 42`。\n第三行：中文原文保持完整。")
        #expect(NativeSelectionMarkdown.convert(html: html, plainText: "A different selection") == nil)
    }

    @Test("Gemini HTML wrapper whitespace is omitted only around the exact copied plain selection")
    func geminiHTMLWrapper() {
        let plain = "REWIND-WEB-QA-20261113-GEMINI\n第二行：绿色叶子与 alpha = 42。\n第三行：中文原文保持完整。"
        let html = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"></head><body style=\"font-family: -apple-system, system-ui, sans-serif; font-size: 14px;\">\n  REWIND-WEB-QA-20261113-GEMINI<br>第二行：绿色叶子与 <code style=\"font-family: ui-monospace, monospace;\">alpha = 42</code>。<br>第三行：中文原文保持完整。\n</body></html>"
        #expect(NativeSelectionMarkdown.convert(html: html, plainText: plain) == "REWIND-WEB-QA-20261113-GEMINI\n第二行：绿色叶子与 `alpha = 42`。\n第三行：中文原文保持完整。")
        #expect(NativeSelectionMarkdown.convert(html: html, plainText: "  " + plain) == nil)
        let description = "REWIND-WEB-QA-20261113-GEMINI\n第二行：**绿色叶子**与 alpha = 42。\n第三行：中文原文保持完整。"
        let bold = NativeSelectionMarkdown.boldRanges(description: description, renderedText: plain, selectedText: plain)
        #expect(NativeSelectionMarkdown.convert(html: html, plainText: plain, boldRanges: bold) == description.replacingOccurrences(of: "alpha = 42", with: "`alpha = 42`"))
        let partial = "色叶"
        let partialBold = NativeSelectionMarkdown.boldRanges(description: description, renderedText: plain, selectedText: partial)
        #expect(NativeSelectionMarkdown.convert(html: "<span>色叶</span>", plainText: partial, boldRanges: partialBold) == "**色叶**")
        #expect(NativeSelectionMarkdown.boldRanges(description: description, renderedText: "Different message", selectedText: partial).isEmpty)
    }

    @Test("ChatGPT rendered code preserves token spaces and empty CodeMirror lines")
    func chatGPTCodeLines() {
        let code = NativeChatCodeBlock(lines: [
            ["# REWIND-NATIVE-B-20261114"],
            ["def", " ", "example", "():"],
            ["    ", "return", " ", "\"橙色叶子\""],
            [],
            ["print", "(", "example", "())"]
        ])
        let expected = "# REWIND-NATIVE-B-20261114\ndef example():\n    return \"橙色叶子\"\n\nprint(example())"
        #expect(code.text == expected)
        #expect(NativeSelectionMarkdown.codeBlock(code.text) == "```\n" + expected + "\n```")
        #expect(NativeSelectionMarkdown.codeBlock("    return \"橙色叶子\"\n\n") == "```\n    return \"橙色叶子\"\n\n\n```")
        #expect(NativeSelectionMarkdown.codeBlock("print(\"```\")") == "````\nprint(\"```\")\n````")
    }

    @Test("ChatGPT code surface excludes the observed Ask ChatGPT composer")
    func chatGPTCodeComposerExclusion() {
        #expect(NativeChatCodeBlock.isEditor(role: "AXTextArea", title: "Edit code", classes: ["cm-content"]))
        #expect(!NativeChatCodeBlock.isEditor(role: "AXTextArea", title: "Ask ChatGPT", classes: ["ProseMirror"]))
    }

    @Test("Gemini code attachment retains its actual Markdown and does not match ordinary buttons")
    func geminiCodeAttachment() {
        let markdown = "```python\n# REWIND-NATIVE-GEMINI-B-20261114\ndef example():\n    return \"橙色叶子\"\n\nprint(example())\n\n```\n"
        let code = NativeChatCodeBlock.geminiAttachment(
            identifier: "code-widget-download-button-code-widget-download-button-code-widget-copy-button-code-widget-copy-button",
            description: markdown, renderedText: "\u{fffc}")
        #expect(code?.text == "# REWIND-NATIVE-GEMINI-B-20261114\ndef example():\n    return \"橙色叶子\"\n\nprint(example())\n")
        #expect(code?.markdown == markdown)
        #expect(NativeChatCodeBlock.geminiAttachment(identifier: "copy-button", description: markdown, renderedText: "\u{fffc}") == nil)
    }

    @Test("Gemini mixed attachment selection keeps surrounding text, code whitespace, and explicit language")
    func geminiMixedCodeSelection() {
        let prefix = "REWIND-NATIVE-GEMINI-B-MIXED-20261114\n"
        let code = "# REWIND-NATIVE-GEMINI-B-20261114\ndef example():\n    return \"橙色叶子\"\n\nprint(example())\n"
        let plain = prefix + code + "\n中文结束"
        let markdown = prefix + "```python\n" + code + "\n```\n中文结束\n"
        let attachment = NativeChatCodeBlock.geminiAttachment(
            identifier: "code-widget-download-button-code-widget-download-button-code-widget-copy-button-code-widget-copy-button",
            description: markdown, renderedText: prefix + "\u{fffc}\n中文结束")
        #expect(attachment?.text == plain)
        #expect(attachment?.markdown == markdown)
        let html = """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head><body style="font-family: -apple-system, system-ui, sans-serif; font-size: 14px;">
          REWIND-NATIVE-GEMINI-B-MIXED-20261114<br><pre style="background-color: #f5f5f5; padding: 12px; border-radius: 6px; overflow-x: auto;"><code class="language-python" style="font-family: ui-monospace, monospace; font-size: 13px;"># REWIND-NATIVE-GEMINI-B-20261114<br>def example():<br>    return &quot;橙色叶子&quot;<br><br>print(example())<br></code></pre><br>中文结束
        </body></html>
        """
        #expect(NativeSelectionMarkdown.convert(html: html, plainText: plain) == String(markdown.dropLast()))
    }

    @Test("ChatGPT code formatting follows the copied message selection after focus moves")
    @MainActor
    func chatGPTCodeSelectionAfterFocusMoves() {
        let code = "# REWIND-NATIVE-B-20261114\ndef example():\n    return \"橙色叶子\"\n\nprint(example())"
        let element = AXUIElementCreateApplication(0)
        let codeMessage = NativeChatAXCapture.ObservedEntry(
            entry: .message(.init(role: .assistant, renderedText: code)), element: element,
            selectedText: "# REWIND-NATIVE-B-20261114def example():    return \"橙色叶子\"\nprint(example())",
            codeBlocks: [code])
        let observation = NativeChatAXCapture.Observation(host: .chatGPT, title: "生成Python代码", window: element,
            messages: [codeMessage])
        #expect(observation.isCodeSelection(code))
        #expect(observation.isCodeSelection("    return \"橙色叶子\"\n\n"))
        #expect(!observation.isCodeSelection(codeMessage.selectedText!))
        let ordinaryMessage = NativeChatAXCapture.ObservedEntry(
            entry: .message(.init(role: .assistant, renderedText: "原文保持完整。")), element: element, selectedText: nil)
        let ordinary = NativeChatAXCapture.Observation(host: .chatGPT, title: "生成Python代码", window: element,
            messages: [ordinaryMessage])
        #expect(!ordinary.isCodeSelection("原文保持完整。"))
    }

    @Test("Installed native chat apps retain their source and conversation titles")
    @MainActor
    func nativeSourceMetadata() {
        #expect(AppBundleID.isChatGPTDesktop("com.openai.codex"))
        #expect(AppBundleID.isChatGPTDesktop("com.openai.chat"))
        #expect(!AppBundleID.isChatGPTDesktop("com.google.Chrome"))
        #expect(NativeChatAXCapture.host(bundleIdentifier: "com.openai.codex") == .chatGPT)
        #expect(NativeChatAXCapture.host(bundleIdentifier: "com.openai.chat") == .chatGPT)
        #expect(NativeChatAXCapture.host(bundleIdentifier: "com.google.GeminiMacOS") == .gemini)
        #expect(NativeChatAXCapture.host(bundleIdentifier: "com.google.Chrome") == nil)
        #expect(NativeChatAXCapture.title(host: .chatGPT, windowTitle: "  Current Chat  ") == "Current Chat")
        #expect(NativeChatAXCapture.title(host: .gemini, windowTitle: "Gemini - Current Chat") == "Current Chat")
        #expect(NativeChatAXCapture.title(host: .gemini, windowTitle: nil) == "Gemini")
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "You said:") == .user)
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "你说：") == .user)
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "你说:") == .user)
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "ChatGPT said:") == .assistant)
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "ChatGPT 说：") == .assistant)
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "ChatGPT 说:") == .assistant)
        #expect(NativeChatAXCapture.chatGPTMessageRole(label: "Other") == nil)
    }

    @Test("NativeSelectionMarkdown disables XML external entity loading (XXE)")
    func nativeSelectionMarkdownBlocksExternalEntities() throws {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/xxe-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let secretFile = dir.appendingPathComponent("secret.txt")
        let sentinel = "XXE_LOCAL_FILE_SECRET_SENTINEL"
        try sentinel.write(to: secretFile, atomically: true, encoding: .utf8)

        let xxeHTML = """
        <?xml version="1.0"?>
        <!DOCTYPE html [
          <!ENTITY ext SYSTEM "\(secretFile.absoluteString)">
        ]>
        <html><body><span>Prefix &ext; Suffix</span></body></html>
        """
        let expandedAttempt = NativeSelectionMarkdown.convert(
            html: xxeHTML,
            plainText: "Prefix \(sentinel) Suffix"
        )
        #expect(expandedAttempt == nil)
        let normalAttempt = NativeSelectionMarkdown.convert(
            html: xxeHTML,
            plainText: "Prefix  Suffix"
        )
        #expect(normalAttempt?.contains(sentinel) != true)
    }

    @Test("ChatGPT single bounded pass extracts messages once and enforces node and time budgets")
    @MainActor
    func chatGPTBoundedSinglePassExtraction() throws {
        let tree = InMemoryAXTree(root: .init(
            id: "conversation",
            role: kAXGroupRole,
            subrole: "AXLandmarkRegion",
            title: "Conversation",
            children: [
                .init(
                    id: "turnGroup",
                    role: kAXGroupRole,
                    children: [
                        .init(id: "uHeading", role: "AXHeading", title: "You said:"),
                        .init(id: "uBody", role: kAXGroupRole, valueText: "How does actor isolation work?"),
                        .init(id: "aHeading", role: "AXHeading", title: "ChatGPT said:"),
                        .init(
                            id: "aBody",
                            role: kAXGroupRole,
                            valueText: "Actors serialize mutable state access.",
                            selectedText: "serialize mutable state"
                        )
                    ]
                )
            ]
        ))

        var renderedBodyCalls = 0
        let report = NativeChatAXCapture.extractChatGPTMessages(
            from: tree.root,
            using: tree,
            budget: NativeChatAXCapture.TraversalBudget(maxDepth: 16, maxNodes: 100, timeBudget: .seconds(5)),
            renderBody: { node, _ in
                renderedBodyCalls += 1
                guard let text = tree.valueText(of: node) else { return nil }
                return NativeChatAXCapture.RenderedBody(text: text, contextText: text, visitedNodes: 1)
            }
        )

        #expect(!report.hitBudgetLimit)
        #expect(renderedBodyCalls == 2)
        #expect(report.messages.count == 2)
        if case .message(let userMsg) = report.messages[0].entry {
            #expect(userMsg.role == .user)
            #expect(userMsg.renderedText == "How does actor isolation work?")
        } else {
            Issue.record("Expected user message")
        }
        if case .message(let assistantMsg) = report.messages[1].entry {
            #expect(assistantMsg.role == .assistant)
            #expect(assistantMsg.renderedText == "Actors serialize mutable state access.")
            #expect(report.messages[1].selectedText == "serialize mutable state")
        } else {
            Issue.record("Expected assistant message")
        }

        // Enforce tight node budget on a large conversation tree.
        let manyTurns = (0..<60).flatMap { idx -> [InMemoryAXTree.Spec] in
            [
                .init(id: "h-\(idx)", role: "AXHeading", title: idx.isMultiple(of: 2) ? "You said:" : "ChatGPT said:"),
                .init(id: "b-\(idx)", role: kAXGroupRole, valueText: "Message \(idx)")
            ]
        }
        let largeTree = InMemoryAXTree(root: .init(
            id: "convLarge",
            role: kAXGroupRole,
            children: [.init(id: "groupLarge", role: kAXGroupRole, children: manyTurns)]
        ))
        let nodeCapped = NativeChatAXCapture.extractChatGPTMessages(
            from: largeTree.root,
            using: largeTree,
            budget: NativeChatAXCapture.TraversalBudget(maxDepth: 16, maxNodes: 15, timeBudget: .seconds(5)),
            renderBody: { node, _ in
                guard let text = largeTree.valueText(of: node) else { return nil }
                return NativeChatAXCapture.RenderedBody(text: text, contextText: text, visitedNodes: 1)
            }
        )
        #expect(nodeCapped.hitBudgetLimit)
        #expect(nodeCapped.messages.count < 20)

        // Enforce time budget immediately when clock has passed deadline.
        let startInstant = ContinuousClock.now
        let expiredBudget = NativeChatAXCapture.TraversalBudget(
            maxDepth: 16,
            maxNodes: 1_000,
            timeBudget: .milliseconds(5),
            now: startInstant
        )
        let timeCapped = NativeChatAXCapture.extractChatGPTMessages(
            from: largeTree.root,
            using: largeTree,
            budget: expiredBudget,
            nowProvider: { startInstant + .milliseconds(50) },
            renderBody: { node, _ in
                guard let text = largeTree.valueText(of: node) else { return nil }
                return NativeChatAXCapture.RenderedBody(text: text, contextText: text, visitedNodes: 1)
            }
        )
        #expect(timeCapped.hitBudgetLimit)
        #expect(timeCapped.messages.isEmpty)
    }

    @Test("ChatGPT single-pass renderBodyTree preserves cm-line code blocks in >150 node messages without double scanning")
    @MainActor
    func chatGPTLargeMessageCodeBlockPreservedInSinglePass() throws {
        // Build >160 prose nodes before a CodeSurface + cm-content code block so any redundant
        // second scan over a 256-node cap would truncate before reaching the code editor.
        let proseChildren: [InMemoryAXTree.Spec] = (0..<160).map { idx in
            .init(id: "p-\(idx)", role: kAXStaticTextRole, valueText: "Line \(idx)")
        }
        let tree = InMemoryAXTree(root: .init(
            id: "msgBody",
            role: kAXGroupRole,
            children: [
                .init(id: "proseWrapper", role: kAXGroupRole, valueText: "Intro summary", children: proseChildren),
                .init(
                    id: "codeSurface",
                    role: kAXGroupRole,
                    domClasses: ["CodeSurface-abc"],
                    children: [
                        .init(id: "copyBtn", role: kAXButtonRole, title: "Copy code"),
                        .init(
                            id: "codeEditor",
                            role: kAXTextAreaRole,
                            title: "Edit code",
                            domClasses: ["cm-content"],
                            children: [
                                .init(
                                    id: "cmLine1",
                                    role: kAXGroupRole,
                                    domClasses: ["cm-line"],
                                    children: [
                                        .init(id: "tok1", role: kAXStaticTextRole, valueText: "let "),
                                        .init(id: "tok2", role: kAXStaticTextRole, valueText: "x = 1")
                                    ]
                                ),
                                .init(id: "cmLine2", role: kAXGroupRole, domClasses: ["cm-line"]),
                                .init(
                                    id: "cmLine3",
                                    role: kAXGroupRole,
                                    domClasses: ["cm-line"],
                                    children: [
                                        .init(id: "tok3", role: kAXStaticTextRole, valueText: "    print(x)")
                                    ]
                                )
                            ]
                        )
                    ]
                )
            ]
        ))

        let budget = NativeChatAXCapture.TraversalBudget(maxDepth: 48, maxNodes: 1_200, timeBudget: .seconds(5))
        let rendered = try #require(NativeChatAXCapture.renderBodyTree(
            node: tree.root,
            using: tree,
            maxNodes: 256,
            budget: budget,
            renderPlainText: { tree.valueText(of: $0) }
        ))

        let expectedCode = "let x = 1\n\n    print(x)"
        #expect(rendered.codeBlocks == [expectedCode])
        #expect(rendered.text == "Intro summary\n\n\(expectedCode)")
        #expect(rendered.contextText == "Intro summary\n\n```\n\(expectedCode)\n```")
        // Single pass visits ~165 nodes (well under 200, never double-counted past 256).
        #expect(rendered.visitedNodes > 160)
        #expect(rendered.visitedNodes < 200)
    }
}
