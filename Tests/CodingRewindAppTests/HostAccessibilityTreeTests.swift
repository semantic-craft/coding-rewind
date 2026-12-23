// SPDX-License-Identifier: MIT

import ApplicationServices
import CodingRewindCore
import Foundation
import Testing
@testable import CodingRewindApp

@Suite
@MainActor
struct HostAccessibilityTreeTests {
    private static let convUUID1 = "f7ecea74-ad04-4857-9e98-9468ba725e79"
    private static let convUUID2 = "6af73726-57f0-83ea-867d-2d978b46c049"
    private static let geminiAttachmentID = "code-widget-download-button-code-widget-download-button-code-widget-copy-button-code-widget-copy-button"

    // MARK: - Antigravity

    @Test("Antigravity separates confirmed conversation attribution from popup-only sibling child-frame fallback")
    func antigravityConfirmedConversationVsSiblingChildFrame() throws {
        let convURL = "http://127.0.0.1:49807/c/\(Self.convUUID1)"
        let tree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(
                    id: "conv",
                    role: "AXWebArea",
                    urlString: convURL,
                    children: [
                        .init(id: "directText", role: kAXStaticTextRole, valueText: "Answer body"),
                        .init(
                            id: "nestedChildFrame",
                            role: "AXWebArea",
                            urlString: "about:srcdoc",
                            children: [
                                .init(id: "nestedText", role: kAXStaticTextRole, valueText: "Rendered diagram")
                            ]
                        ),
                        .init(
                            id: "composer",
                            role: kAXTextAreaRole,
                            children: [
                                .init(id: "composerText", role: kAXStaticTextRole, valueText: "Draft")
                            ]
                        ),
                        .init(
                            id: "editableSpan",
                            role: kAXStaticTextRole,
                            valueText: "Inline edit",
                            hasEditableAncestor: true
                        )
                    ]
                ),
                .init(
                    id: "siblingChildFrame",
                    role: "AXWebArea",
                    urlString: "about:blank",
                    children: [
                        .init(id: "siblingText", role: kAXStaticTextRole, valueText: "Unrelated sibling frame")
                    ]
                ),
                .init(
                    id: "externalWeb",
                    role: "AXWebArea",
                    urlString: "https://github.com/semantic-craft/coding-rewind/pull/14",
                    children: [
                        .init(
                            id: "externalChildFrame",
                            role: "AXWebArea",
                            urlString: "data:text/html,<p>embed</p>",
                            children: [
                                .init(id: "externalEmbedText", role: kAXStaticTextRole, valueText: "PR embed")
                            ]
                        )
                    ]
                ),
                .init(id: "chromeGroup", role: kAXGroupRole)
            ]
        ))

        let window = tree.node("window")
        let expectedID = try #require(AntigravityConversationID(conversationID: Self.convUUID1))

        // Direct text inside .conversation -> confirmed attribution AND popup eligible.
        let direct = AntigravityAX.resolveWebArea(for: tree.node("directText"), in: window, using: tree)
        #expect(direct.isPopupEligible)
        #expect(direct.popupEligibleWebArea == tree.node("conv"))
        #expect(direct.confirmedConversation?.webArea == tree.node("conv"))
        #expect(direct.confirmedConversation?.conversationID == expectedID)

        // Nested .childFrame inside .conversation -> confirmed attribution to enclosing conversation,
        // popup web area stays on the childFrame.
        let nested = AntigravityAX.resolveWebArea(for: tree.node("nestedText"), in: window, using: tree)
        #expect(nested.isPopupEligible)
        #expect(nested.popupEligibleWebArea == tree.node("nestedChildFrame"))
        #expect(nested.confirmedConversation?.webArea == tree.node("conv"))
        #expect(nested.confirmedConversation?.conversationID == expectedID)

        // Unrelated sibling .childFrame in a window with an active conversation:
        // popup-eligible ONLY — NEVER confirmed conversation attribution and NEVER `.outsideWebArea`!
        let siblingForPopup = AntigravityAX.resolveWebArea(for: tree.node("siblingText"), in: window, using: tree)
        if case .popupEligibleChildFrame(let frame) = siblingForPopup {
            #expect(frame == tree.node("siblingChildFrame"))
        } else {
            Issue.record("Expected popupEligibleChildFrame for sibling frame, got \(siblingForPopup)")
        }
        #expect(siblingForPopup.isPopupEligible)
        #expect(siblingForPopup.confirmedConversation == nil)

        // Capture path (`in: nil`) rejects sibling child frame without falling back to window conversation.
        let siblingForCapture = AntigravityAX.resolveWebArea(for: tree.node("siblingText"), in: nil, using: tree)
        #expect(siblingForCapture.isDisallowed)
        #expect(siblingForCapture.confirmedConversation == nil)

        // Child frame nested inside a disallowed external webview stays disallowed even though
        // the window contains an active conversation elsewhere.
        let externalEmbed = AntigravityAX.resolveWebArea(for: tree.node("externalEmbedText"), in: window, using: tree)
        #expect(externalEmbed.isDisallowed)
        #expect(!externalEmbed.isPopupEligible)
        #expect(externalEmbed.confirmedConversation == nil)

        // Editable descendants (AXTextArea and hasEditableAncestor) are disallowed.
        #expect(AntigravityAX.resolveWebArea(for: tree.node("composerText"), in: window, using: tree).isDisallowed)
        #expect(AntigravityAX.resolveWebArea(for: tree.node("editableSpan"), in: window, using: tree).isDisallowed)

        // Non-editable element outside any AXWebArea resolves to `.outsideWebArea`.
        let chrome = AntigravityAX.resolveWebArea(for: tree.node("chromeGroup"), in: window, using: tree)
        if case .outsideWebArea = chrome {
            #expect(!chrome.isPopupEligible)
            #expect(chrome.confirmedConversation == nil)
        } else {
            Issue.record("Expected outsideWebArea for chromeGroup, got \(chrome)")
        }
    }

    @Test("Antigravity rejects child frame when window has no active non-editable conversation")
    func antigravityChildFrameWithoutActiveConversation() {
        let tree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(
                    id: "editableConv",
                    role: "AXWebArea",
                    urlString: "http://127.0.0.1:49807/c/\(Self.convUUID1)",
                    hasEditableAncestor: true
                ),
                .init(
                    id: "orphanFrame",
                    role: "AXWebArea",
                    urlString: "about:blank",
                    children: [
                        .init(id: "orphanText", role: kAXStaticTextRole, valueText: "hello")
                    ]
                )
            ]
        ))

        let resolution = AntigravityAX.resolveWebArea(
            for: tree.node("orphanText"),
            in: tree.node("window"),
            using: tree
        )
        #expect(resolution.isDisallowed)
        #expect(!resolution.isPopupEligible)
    }

    @Test("Antigravity window fallback enforces uniqueness across multi-conversation windows and excludes child frames from capture attribution")
    func antigravityMultiConversationWindowFallback() throws {
        let conv1URL = "http://127.0.0.1:49807/c/\(Self.convUUID1)"
        let conv2URL = "http://127.0.0.1:49807/c/\(Self.convUUID2)"

        // Window with 1 active conversation (unselected) + 1 sibling child frame (selected):
        // popup fallback allows the unique selected child frame; capture fallback refuses to bind it!
        let siblingSelectedTree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(id: "conv1", role: "AXWebArea", urlString: conv1URL),
                .init(id: "siblingFrame", role: "AXWebArea", urlString: "about:blank", selectedText: "picked")
            ]
        ))
        #expect(AntigravityAX.uniqueSelectedConversation(in: siblingSelectedTree.root, using: siblingSelectedTree) == nil)
        #expect(AntigravityAX.uniqueSelectedPopupWebArea(in: siblingSelectedTree.root, using: siblingSelectedTree) == siblingSelectedTree.node("siblingFrame"))

        // Window with 1 selected conversation -> both capture and popup fallbacks resolve uniquely.
        let singleSelectedTree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(id: "conv1", role: "AXWebArea", urlString: conv1URL, selectedText: "chosen snippet"),
                .init(id: "conv2", role: "AXWebArea", urlString: conv2URL, selectedText: "   \n ")
            ]
        ))
        let uniqueCapture = try #require(
            AntigravityAX.uniqueSelectedConversation(in: singleSelectedTree.root, using: singleSelectedTree)
        )
        #expect(uniqueCapture.document.webArea == singleSelectedTree.node("conv1"))
        #expect(uniqueCapture.document.conversationID == AntigravityConversationID(conversationID: Self.convUUID1))
        #expect(uniqueCapture.selectedText == "chosen snippet")
        #expect(AntigravityAX.uniqueSelectedPopupWebArea(in: singleSelectedTree.root, using: singleSelectedTree) == singleSelectedTree.node("conv1"))

        // Multi-conversation window with 2 selected conversations -> ambiguous, both fallbacks return nil.
        let ambiguousTree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(id: "conv1", role: "AXWebArea", urlString: conv1URL, selectedText: "first"),
                .init(id: "conv2", role: "AXWebArea", urlString: conv2URL, selectedText: "second")
            ]
        ))
        #expect(AntigravityAX.uniqueSelectedConversation(in: ambiguousTree.root, using: ambiguousTree) == nil)
        #expect(AntigravityAX.uniqueSelectedPopupWebArea(in: ambiguousTree.root, using: ambiguousTree) == nil)
    }

    // MARK: - ChatGPT

    @Test("ChatGPT classifies shell vs disallowed web areas and distinguishes warmup from disallowed views")
    func chatGPTWebAreaDiscovery() {
        let warmingWindow = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(id: "group", role: kAXGroupRole)
            ]
        ))
        #expect(ChatGPTWebAreaClassification.findShellWebArea(in: warmingWindow.root, using: warmingWindow) == nil)
        #expect(!ChatGPTWebAreaClassification.containsAnyWebArea(in: warmingWindow.root, using: warmingWindow))

        let codexOnlyWindow = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(id: "codexArea", role: "AXWebArea", urlString: "app://-/index.html?view=codex")
            ]
        ))
        #expect(ChatGPTWebAreaClassification.findShellWebArea(in: codexOnlyWindow.root, using: codexOnlyWindow) == nil)
        #expect(ChatGPTWebAreaClassification.containsAnyWebArea(in: codexOnlyWindow.root, using: codexOnlyWindow))

        let mixedWindow = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(
                    id: "toolbar",
                    role: kAXToolbarRole,
                    children: [
                        .init(id: "prunedWebArea", role: "AXWebArea", urlString: "app://-/index.html")
                    ]
                ),
                .init(id: "codexArea", role: "AXWebArea", urlString: "app://-/index.html?view=codex"),
                .init(id: "shellArea", role: "AXWebArea", urlString: "app://-/index.html#thread-9")
            ]
        ))
        #expect(ChatGPTWebAreaClassification.findShellWebArea(in: mixedWindow.root, using: mixedWindow) == mixedWindow.node("shellArea"))
    }

    @Test("ChatGPT ancestry and capture checks allow Conversation/CodeSurface read-only cm-content while excluding composer, sidebar, and disallowed frames")
    func chatGPTAncestryCodeBlockAndExclusions() throws {
        let tree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(
                    id: "shell",
                    role: "AXWebArea",
                    urlString: "app://-/index.html",
                    children: [
                        .init(
                            id: "sidebar",
                            role: kAXGroupRole,
                            subrole: "AXLandmarkNavigation",
                            domIdentifier: "app-shell-sidebar",
                            children: [
                                .init(id: "sidebarItem", role: kAXStaticTextRole, valueText: "Thread 1"),
                                .init(id: "sidebarActions", role: "AXPopUpButton", title: "Chat actions")
                            ]
                        ),
                        .init(
                            id: "header",
                            role: kAXGroupRole,
                            children: [
                                .init(id: "mainChatActions", role: "AXPopUpButton", title: "Chat actions")
                            ]
                        ),
                        .init(
                            id: "conversation",
                            role: kAXGroupRole,
                            subrole: "AXLandmarkRegion",
                            title: "对话",
                            children: [
                                .init(
                                    id: "markdown",
                                    role: kAXGroupRole,
                                    domClasses: ["MarkdownRoot-rZKhxa"],
                                    children: [
                                        .init(id: "proseText", role: kAXStaticTextRole, valueText: "普通段落")
                                    ]
                                ),
                                .init(
                                    id: "codeSurface",
                                    role: kAXGroupRole,
                                    domClasses: ["CodeSurface-abc123"],
                                    children: [
                                        .init(
                                            id: "codeEditor",
                                            role: kAXTextAreaRole,
                                            title: "Edit code",
                                            domClasses: ["cm-content"],
                                            hasEditableAncestor: true,
                                            children: [
                                                .init(
                                                    id: "line1",
                                                    role: kAXGroupRole,
                                                    domClasses: ["cm-line"],
                                                    hasEditableAncestor: true,
                                                    children: [
                                                        .init(id: "tok1", role: kAXStaticTextRole, valueText: "def", hasEditableAncestor: true),
                                                        .init(id: "tok2", role: kAXStaticTextRole, valueText: " f():", hasEditableAncestor: true)
                                                    ]
                                                ),
                                                .init(id: "line2", role: kAXGroupRole, domClasses: ["cm-line"], hasEditableAncestor: true),
                                                .init(
                                                    id: "line3",
                                                    role: kAXGroupRole,
                                                    domClasses: ["cm-line"],
                                                    hasEditableAncestor: true,
                                                    children: [
                                                        .init(id: "tok3", role: kAXStaticTextRole, valueText: "    return 1", hasEditableAncestor: true)
                                                    ]
                                                )
                                            ]
                                        )
                                    ]
                                )
                            ]
                        ),
                        .init(
                            id: "composer",
                            role: kAXTextAreaRole,
                            title: "Ask ChatGPT",
                            domClasses: ["ProseMirror"],
                            hasEditableAncestor: true,
                            children: [
                                .init(id: "composerText", role: kAXStaticTextRole, valueText: "draft prompt", hasEditableAncestor: true)
                            ]
                        ),
                        .init(
                            id: "strayCodeEditor",
                            role: kAXTextAreaRole,
                            title: "Edit code",
                            domClasses: ["cm-content"],
                            hasEditableAncestor: true,
                            children: [
                                .init(id: "strayCodeText", role: kAXStaticTextRole, valueText: "not in conversation", hasEditableAncestor: true)
                            ]
                        ),
                        .init(
                            id: "nestedCodex",
                            role: "AXWebArea",
                            urlString: "app://-/index.html?view=codex",
                            children: [
                                .init(
                                    id: "codexConv",
                                    role: kAXGroupRole,
                                    subrole: "AXLandmarkRegion",
                                    title: "Conversation",
                                    children: [
                                        .init(id: "codexText", role: kAXStaticTextRole, valueText: "Codex pane")
                                    ]
                                )
                            ]
                        )
                    ]
                )
            ]
        ))

        let shell = tree.node("shell")
        #expect(ChatGPTAX.findConversationLandmark(in: shell, using: tree) == tree.node("conversation"))

        // Ordinary prose inside Conversation + MarkdownRoot-*
        let prose = ChatGPTAX.inspectAncestry(of: tree.node("proseText"), shellWebArea: shell, using: tree)
        #expect(!prose.hasDisallowedAncestor)
        #expect(prose.hasSelectableContainer)
        #expect(prose.allowedCodeEditor == nil)
        #expect(!ChatGPTAX.isCaptureFocusDisallowed(focused: tree.node("proseText"), using: tree))

        // Read-only cm-content code editor inside CodeSurface- + 对话 landmark
        let codeToken = ChatGPTAX.inspectAncestry(of: tree.node("tok1"), shellWebArea: shell, using: tree)
        #expect(!codeToken.hasDisallowedAncestor)
        #expect(codeToken.hasSelectableContainer)
        #expect(codeToken.allowedCodeEditor == tree.node("codeEditor"))
        #expect(ChatGPTAX.renderedCodeEditor(owning: tree.node("tok1"), using: tree) == tree.node("codeEditor"))
        #expect(!ChatGPTAX.isCaptureFocusDisallowed(focused: tree.node("tok1"), using: tree))

        let block = try #require(ChatGPTAX.codeBlock(fromEditor: tree.node("codeEditor"), using: tree))
        #expect(block.text == "def f():\n\n    return 1")

        // Composer is disallowed for both popup and capture
        let composer = ChatGPTAX.inspectAncestry(of: tree.node("composerText"), shellWebArea: shell, using: tree)
        #expect(composer.hasDisallowedAncestor)
        #expect(!composer.hasSelectableContainer)
        #expect(composer.allowedCodeEditor == nil)
        #expect(ChatGPTAX.isCaptureFocusDisallowed(focused: tree.node("composerText"), using: tree))

        // cm-content outside any selectable container is disallowed
        let stray = ChatGPTAX.inspectAncestry(of: tree.node("strayCodeText"), shellWebArea: shell, using: tree)
        #expect(stray.hasDisallowedAncestor)
        #expect(stray.allowedCodeEditor == nil)
        #expect(ChatGPTAX.renderedCodeEditor(owning: tree.node("strayCodeText"), using: tree) == nil)
        #expect(ChatGPTAX.isCaptureFocusDisallowed(focused: tree.node("strayCodeText"), using: tree))

        // Sidebar exclusion (popup ancestry AND backlink sidebar check)
        let sidebarItem = ChatGPTAX.inspectAncestry(of: tree.node("sidebarItem"), shellWebArea: shell, using: tree)
        #expect(sidebarItem.hasDisallowedAncestor)
        #expect(ChatGPTAX.isSidebarElement(tree.node("sidebarActions"), withinWindow: tree.root, using: tree))
        #expect(!ChatGPTAX.isSidebarElement(tree.node("mainChatActions"), withinWindow: tree.root, using: tree))

        // Disallowed nested AXWebArea (view=codex)
        #expect(ChatGPTAX.hasDisallowedWebArea(for: tree.node("codexText"), using: tree))
        #expect(ChatGPTAX.owningShellWebArea(for: tree.node("codexText"), using: tree) == nil)
        let codexInspection = ChatGPTAX.inspectAncestry(of: tree.node("codexText"), shellWebArea: shell, using: tree)
        #expect(!codexInspection.hasSelectableContainer)
        #expect(ChatGPTAX.isCaptureFocusDisallowed(focused: tree.node("codexText"), using: tree))
    }

    // MARK: - Gemini

    @Test("Gemini detects content column rows, message content, and code attachment buttons while excluding chrome and composers")
    func geminiContentColumnRowsAndCodeAttachments() throws {
        let attachmentMarkdown = "```swift\nlet answer = 42\n```\n"
        let tree = InMemoryAXTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                .init(
                    id: "sidebarTable",
                    role: kAXTableRole,
                    children: [
                        .init(id: "historyCol", role: kAXColumnRole, identifier: "history"),
                        .init(
                            id: "historyRow",
                            role: kAXRowRole,
                            children: [
                                .init(id: "historyText", role: kAXStaticTextRole, valueText: "Old thread")
                            ]
                        )
                    ]
                ),
                .init(
                    id: "conversationTable",
                    role: kAXTableRole,
                    children: [
                        .init(id: "contentCol", role: kAXColumnRole, identifier: "content"),
                        .init(
                            id: "userRow",
                            role: kAXRowRole,
                            children: [
                                .init(id: "userHeading", role: "AXHeading", descriptionText: "Explain ARC")
                            ]
                        ),
                        .init(
                            id: "assistantRow",
                            role: kAXRowRole,
                            children: [
                                .init(id: "assistantText", role: kAXStaticTextRole, valueText: "ARC tracks references."),
                                .init(
                                    id: "codeAttachmentButton",
                                    role: kAXButtonRole,
                                    identifier: Self.geminiAttachmentID,
                                    descriptionText: attachmentMarkdown,
                                    valueText: "\u{fffc}"
                                ),
                                .init(
                                    id: "nonButtonAttachment",
                                    role: kAXGroupRole,
                                    identifier: Self.geminiAttachmentID,
                                    descriptionText: attachmentMarkdown,
                                    valueText: "\u{fffc}"
                                ),
                                .init(id: "copyButton", role: kAXButtonRole, identifier: "copy-button", title: "Copy"),
                                .init(id: "regenGroup", role: kAXGroupRole, descriptionText: "重新生成", children: [
                                    .init(id: "regenText", role: kAXStaticTextRole, valueText: "重新生成")
                                ])
                            ]
                        )
                    ]
                ),
                .init(
                    id: "composer",
                    role: kAXTextAreaRole,
                    children: [
                        .init(id: "composerText", role: kAXStaticTextRole, valueText: "typing...")
                    ]
                ),
                .init(
                    id: "toolbar",
                    role: kAXToolbarRole,
                    children: [
                        .init(id: "toolbarLabel", role: kAXStaticTextRole, valueText: "Gemini")
                    ]
                )
            ]
        ))

        let rows = try #require(GeminiAX.conversationRows(in: tree.root, using: tree))
        #expect(rows == [tree.node("userRow"), tree.node("assistantRow")])
        #expect(GeminiAX.isConversationRow(tree.node("assistantRow"), using: tree))
        #expect(!GeminiAX.isConversationRow(tree.node("historyRow"), using: tree))

        // Code attachment detection
        #expect(GeminiAX.isCodeAttachment(tree.node("codeAttachmentButton"), using: tree))
        #expect(GeminiAX.codeAttachment(for: tree.node("codeAttachmentButton"), using: tree)?.text == "let answer = 42")
        #expect(!GeminiAX.isCodeAttachment(tree.node("copyButton"), using: tree))
        #expect(!GeminiAX.isCodeAttachment(tree.node("nonButtonAttachment"), using: tree))

        // NativeChat descendant traversal keeps code attachment button while pruning ordinary buttons
        let assistantDescendants = AXTreeTraversal.nativeChatDescendants(from: tree.node("assistantRow"), using: tree)
        #expect(assistantDescendants.contains(tree.node("codeAttachmentButton")))
        #expect(!assistantDescendants.contains(tree.node("copyButton")))

        // Message content eligibility
        #expect(GeminiAX.isMessageContentElement(tree.node("userHeading"), using: tree))
        #expect(GeminiAX.isMessageContentElement(tree.node("assistantText"), using: tree))
        #expect(GeminiAX.isMessageContentElement(tree.node("codeAttachmentButton"), using: tree))
        #expect(!GeminiAX.isMessageContentElement(tree.node("copyButton"), using: tree))
        #expect(!GeminiAX.isMessageContentElement(tree.node("regenText"), using: tree))
        #expect(!GeminiAX.isMessageContentElement(tree.node("historyText"), using: tree))

        // Disallowed ancestors for popup & capture
        #expect(GeminiAX.hasDisallowedAncestor(of: tree.node("composerText"), using: tree))
        #expect(GeminiAX.hasDisallowedAncestor(of: tree.node("toolbarLabel"), using: tree))
        #expect(!GeminiAX.hasDisallowedAncestor(of: tree.node("assistantText"), using: tree))
        #expect(GeminiAX.isCaptureFocusDisallowed(focused: tree.node("composerText"), using: tree))
        #expect(!GeminiAX.isCaptureFocusDisallowed(focused: tree.node("assistantText"), using: tree))
    }

    // MARK: - Bounded DFS

    @Test("Bounded traversal terminates cleanly at maxDepth without visiting deeper nodes")
    func boundedTraversalRespectsMaxDepth() {
        var spec = InMemoryAXTree.Spec(id: "leaf", role: "AXWebArea", urlString: "app://-/index.html")
        for level in (0..<30).reversed() {
            spec = InMemoryAXTree.Spec(id: "g\(level)", role: kAXGroupRole, children: [spec])
        }
        let tree = InMemoryAXTree(root: spec)

        #expect(ChatGPTWebAreaClassification.findShellWebArea(in: tree.root, using: tree, maxDepth: 24) == nil)
        #expect(ChatGPTWebAreaClassification.findShellWebArea(in: tree.root, using: tree, maxDepth: 32) == tree.node("leaf"))
    }

    @Test("Bounded nativeChat traversal enforces maxNodes and shouldStop budgets")
    func boundedNativeChatTraversalEnforcesNodeAndStopBudgets() {
        let children = (0..<50).map { idx in
            InMemoryAXTree.Spec(id: "item-\(idx)", role: kAXStaticTextRole, valueText: "Text \(idx)")
        }
        let tree = InMemoryAXTree(root: .init(id: "root", role: kAXGroupRole, children: children))

        let capped = AXTreeTraversal.nativeChatDescendants(from: tree.root, using: tree, maxDepth: 8, maxNodes: 10)
        #expect(capped.count == 10)

        let stoppedImmediately = AXTreeTraversal.nativeChatDescendants(
            from: tree.root,
            using: tree,
            maxDepth: 8,
            maxNodes: 100,
            shouldStop: { true }
        )
        #expect(stoppedImmediately.isEmpty)

        // findConversationLandmark respects maxNodes/shouldStop too
        let shellTree = InMemoryAXTree(root: .init(
            id: "shell",
            role: "AXWebArea",
            urlString: "app://-/index.html",
            children: [
                .init(
                    id: "container",
                    role: kAXGroupRole,
                    children: (0..<20).map { InMemoryAXTree.Spec(id: "pad-\($0)", role: kAXGroupRole) } + [
                        .init(id: "conv", role: kAXGroupRole, subrole: "AXLandmarkRegion", title: "Conversation")
                    ]
                )
            ]
        ))
        #expect(ChatGPTAX.findConversationLandmark(in: shellTree.root, using: shellTree, maxNodes: 5) == nil)
        #expect(ChatGPTAX.findConversationLandmark(in: shellTree.root, using: shellTree, shouldStop: { true }) == nil)
        #expect(ChatGPTAX.findConversationLandmark(in: shellTree.root, using: shellTree, maxNodes: 50) == shellTree.node("conv"))
    }
}
