// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import CodingRewindCore
import Foundation

@MainActor
enum NativeChatAXCapture {
    package struct TraversalBudget: Sendable {
        package static let defaultChatGPTMaxDepth = 48
        package static let defaultChatGPTMaxNodes = 1_200
        package static let defaultChatGPTTimeBudget: Duration = .milliseconds(250)

        package let maxDepth: Int
        package let maxNodes: Int
        package let timeBudget: Duration
        package let deadline: ContinuousClock.Instant

        package init(
            maxDepth: Int = defaultChatGPTMaxDepth,
            maxNodes: Int = defaultChatGPTMaxNodes,
            timeBudget: Duration = defaultChatGPTTimeBudget,
            now: ContinuousClock.Instant = .now
        ) {
            self.maxDepth = max(1, maxDepth)
            self.maxNodes = max(1, maxNodes)
            self.timeBudget = timeBudget
            self.deadline = now + timeBudget
        }

        package func isTimeExceeded(now: ContinuousClock.Instant = .now) -> Bool {
            now >= deadline
        }
    }

    package struct ExtractedMessage<Node> {
        package let entry: NativeConversationSnapshot.Entry
        package let element: Node
        package let selectedText: String?
        package let codeBlocks: [String]
    }

    package struct ExtractionReport<Node> {
        package let messages: [ExtractedMessage<Node>]
        package let visitedNodes: Int
        package let hitBudgetLimit: Bool
    }

    @MainActor
    struct Observation {
        let host: NativeChatHost
        let title: String
        let window: AXUIElement
        let messages: [ObservedEntry]

        func isCodeSelection(_ selectedText: String) -> Bool {
            let matching = messages.filter { message in
                guard case .message(let entry) = message.entry,
                      let range = entry.renderedText.range(of: selectedText, options: .literal),
                      entry.renderedText.range(
                          of: selectedText,
                          options: .literal,
                          range: range.upperBound..<entry.renderedText.endIndex
                      ) == nil else { return false }
                return message.codeBlocks.contains { $0.range(of: selectedText, options: .literal) != nil }
            }
            return matching.count == 1
        }

        func result(app: AXUIElement, selectedText: String, backlink: URL? = nil) -> NativeChatCapture {
            guard let currentWindow = AXSupport.focusedWindow(app), CFEqual(window, currentWindow) else {
                return NativeChatCapture(host: host, title: title)
            }
            let currentTitle = NativeChatAXCapture.title(host: host, windowTitle: AXSupport.title(currentWindow))
            guard currentTitle == title else {
                return NativeChatCapture(host: host, title: title)
            }

            let metadata = NativeChatCapture(host: host, title: title, backlink: backlink)
            let selection = selectedText.replacingOccurrences(of: "\r\n", with: "\n")
            let matches = messages.indices.filter { index in
                guard case .message(let message) = messages[index].entry else { return false }
                return message.renderedText.replacingOccurrences(of: "\r\n", with: "\n")
                    .range(of: selection, options: .literal) != nil
            }
            let direct = matches.filter { messages[$0].selectedText == selectedText }
            let anchor: NativeConversationSnapshot.Anchor
            let selectedIndex: Int
            if direct.count == 1, let index = direct.first {
                anchor = .message(index)
                selectedIndex = index
            } else if matches.count == 1, let index = matches.first {
                anchor = .uniqueText
                selectedIndex = index
            } else {
                return metadata
            }

            // Lightweight O(1) session verification instead of a second full-tree AX scan:
            // confirm the anchored message element and trailing message element remain mounted.
            guard isElementStillMounted(messages[selectedIndex].element, host: host) else {
                return metadata
            }
            if let last = messages.last, !CFEqual(last.element, messages[selectedIndex].element),
               !isElementStillMounted(last.element, host: host) {
                return metadata
            }

            return NativeChatCapture(
                host: host,
                title: title,
                backlink: backlink,
                snapshot: .init(entries: messages.map(\.entry), anchor: anchor),
                renderedSelection: selectedText
            )
        }

        private func isElementStillMounted(_ element: AXUIElement, host: NativeChatHost) -> Bool {
            guard let role = AXSupport.role(element), !role.isEmpty else {
                return false
            }
            switch host {
            case .chatGPT:
                return role == "AXHeading"
            case .gemini:
                return role == kAXRowRole
            }
        }
    }

    struct ObservedEntry {
        let entry: NativeConversationSnapshot.Entry
        let element: AXUIElement
        let selectedText: String?
        var codeBlocks: [String] = []
    }

    static func observe(
        app: AXUIElement,
        bundleIdentifier: String,
        windowTitle: String?,
        focused: AXUIElement?,
        chatGPTBudget: TraversalBudget = TraversalBudget()
    ) -> Observation? {
        guard let host = host(bundleIdentifier: bundleIdentifier),
              let window = AXSupport.focusedWindow(app) else { return nil }
        let reader = LiveAXNodeReader.shared
        let focusDisallowed: Bool = switch host {
        case .chatGPT:
            ChatGPTAX.isCaptureFocusDisallowed(focused: focused, using: reader)
        case .gemini:
            GeminiAX.isCaptureFocusDisallowed(focused: focused, using: reader)
        }
        if focusDisallowed {
            return Observation(host: host, title: title(host: host, windowTitle: windowTitle), window: window, messages: [])
        }
        return Observation(
            host: host,
            title: title(host: host, windowTitle: windowTitle),
            window: window,
            messages: read(host: host, window: window, chatGPTBudget: chatGPTBudget) ?? []
        )
    }

    static func host(bundleIdentifier: String) -> NativeChatHost? {
        if AppBundleID.isChatGPTDesktop(bundleIdentifier) {
            return .chatGPT
        }
        if bundleIdentifier == AppBundleID.gemini {
            return .gemini
        }
        return nil
    }

    nonisolated static func title(host: NativeChatHost, windowTitle: String?) -> String {
        var title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if host == .gemini, title.hasPrefix("Gemini - ") {
            title = String(title.dropFirst("Gemini - ".count))
        }
        return title.isEmpty ? (host == .chatGPT ? "ChatGPT" : "Gemini") : title
    }

    private static func read(
        host: NativeChatHost,
        window: AXUIElement,
        chatGPTBudget: TraversalBudget
    ) -> [ObservedEntry]? {
        switch host {
        case .chatGPT: chatGPTMessages(window: window, budget: chatGPTBudget)
        case .gemini: geminiMessages(window: window)
        }
    }

    private static func chatGPTMessages(
        window: AXUIElement,
        budget: TraversalBudget
    ) -> [ObservedEntry]? {
        let reader = LiveAXNodeReader.shared
        guard let area = ChatGPTWebAreaClassification.findShellWebArea(in: window, using: reader),
              let conversation = ChatGPTAX.findConversationLandmark(
                  in: area,
                  using: reader,
                  maxDepth: budget.maxDepth,
                  maxNodes: max(200, budget.maxNodes / 2),
                  shouldStop: { budget.isTimeExceeded() }
              ) else { return nil }
        let report = extractChatGPTMessages(
            from: conversation,
            using: reader,
            budget: budget,
            nowProvider: { .now },
            renderBody: { node, remainingNodes in
                renderedBody(node: node, area: area, maxNodes: remainingNodes, budget: budget)
            }
        )
        return report.messages.map {
            ObservedEntry(
                entry: $0.entry,
                element: $0.element,
                selectedText: $0.selectedText,
                codeBlocks: $0.codeBlocks
            )
        }
    }

    /// Single bounded pass over a ChatGPT conversation landmark with explicit depth, node, and time budgets.
    package static func extractChatGPTMessages<Reader: AXNodeReading>(
        from conversation: Reader.Node,
        using reader: Reader,
        budget: TraversalBudget = TraversalBudget(),
        nowProvider: () -> ContinuousClock.Instant = { .now },
        renderBody: (Reader.Node, Int) -> RenderedBody?
    ) -> ExtractionReport<Reader.Node> {
        var visited = 0
        var hitBudget = false
        var extracted: [ExtractedMessage<Reader.Node>] = []

        func budgetExceeded() -> Bool {
            if visited >= budget.maxNodes {
                hitBudget = true
                return true
            }
            if visited & 15 == 0, budget.isTimeExceeded(now: nowProvider()) {
                hitBudget = true
                return true
            }
            return false
        }

        AXTreeTraversal.walkNativeChat(
            from: conversation,
            excludingWebAreas: true,
            using: reader,
            maxDepth: budget.maxDepth,
            maxNodes: budget.maxNodes,
            shouldStop: budgetExceeded
        ) { node, _ in
            visited += 1
            if budgetExceeded() {
                return .stop
            }

            let children = reader.children(of: node)
            let hasMessageHeading = children.contains { messageRole($0, using: reader) != nil }
            guard hasMessageHeading else {
                return .continue
            }

            var heading: Reader.Node?
            var role: NativeConversationSnapshot.Message.Role?
            var renderedBodies: [RenderedBody] = []
            var selected: String?

            func flushMessage() {
                guard let heading, let role else { return }
                let text = renderedBodies.map(\.text).joined(separator: "\n\n")
                let contextText = renderedBodies.map(\.contextText).joined(separator: "\n\n")
                let codeBlocks = renderedBodies.flatMap(\.codeBlocks)
                let entry: NativeConversationSnapshot.Entry = text.isEmpty
                    ? .gap
                    : .message(.init(role: role, renderedText: text, contextText: contextText))
                extracted.append(ExtractedMessage(
                    entry: entry,
                    element: heading,
                    selectedText: selected,
                    codeBlocks: codeBlocks
                ))
            }

            for child in children {
                visited += 1
                if budgetExceeded() {
                    break
                }
                if let nextRole = messageRole(child, using: reader) {
                    flushMessage()
                    heading = child
                    role = nextRole
                    renderedBodies = []
                    selected = nil
                } else if role != nil {
                    let childRole = reader.role(of: child) ?? ""
                    guard childRole == kAXGroupRole || childRole == kAXStaticTextRole else { continue }
                    let remainingNodes = max(1, budget.maxNodes - visited)
                    guard let rendered = renderBody(child, remainingNodes), !rendered.text.isEmpty else { continue }
                    visited += rendered.visitedNodes
                    renderedBodies.append(rendered)
                    if let selection = reader.selectedText(of: child), !selection.isEmpty {
                        selected = selection
                    }
                }
            }
            flushMessage()
            return hitBudget ? .stop : .skipChildren
        }

        return ExtractionReport(messages: extracted, visitedNodes: visited, hitBudgetLimit: hitBudget)
    }

    package struct RenderedBody: Equatable, Sendable {
        package let text: String
        package let contextText: String
        package let codeBlocks: [String]
        package let visitedNodes: Int

        package init(text: String, contextText: String, codeBlocks: [String] = [], visitedNodes: Int = 0) {
            self.text = text
            self.contextText = contextText
            self.codeBlocks = codeBlocks
            self.visitedNodes = visitedNodes
        }
    }

    private static func renderedBody(
        node: AXUIElement,
        area: AXUIElement,
        maxNodes: Int,
        budget: TraversalBudget
    ) -> RenderedBody? {
        let reader = LiveAXNodeReader.shared
        let nodeBudget = min(maxNodes, 256)
        let descendants = AXTreeTraversal.nativeChatDescendants(
            from: node,
            excludingWebAreas: true,
            using: reader,
            maxDepth: min(budget.maxDepth, 24),
            maxNodes: nodeBudget,
            shouldStop: { budget.isTimeExceeded() }
        )
        let hasEditor = descendants.contains { ChatGPTAX.isCodeEditor($0, using: reader) }
        guard hasEditor else {
            return renderedText(bodies: [node], area: area).map {
                RenderedBody(text: $0, contextText: $0, codeBlocks: [], visitedNodes: descendants.count)
            }
        }

        var localVisited = descendants.count
        func renderSubtree(_ current: AXUIElement, depth: Int) -> RenderedBody? {
            guard depth < min(budget.maxDepth, 24), !budget.isTimeExceeded() else { return nil }
            let subtreeNodes = AXTreeTraversal.nativeChatDescendants(
                from: current,
                excludingWebAreas: true,
                using: reader,
                maxDepth: min(budget.maxDepth, 20),
                maxNodes: max(1, nodeBudget - localVisited),
                shouldStop: { budget.isTimeExceeded() }
            )
            localVisited += subtreeNodes.count
            if ChatGPTSurfaceClassification.isCodeSurface(domClasses: reader.domClasses(of: current)),
               let editor = subtreeNodes.first(where: { ChatGPTAX.isCodeEditor($0, using: reader) }),
               let code = ChatGPTAX.codeBlock(fromEditor: editor, using: reader) {
                return RenderedBody(
                    text: code.text,
                    contextText: NativeSelectionMarkdown.codeBlock(code.text),
                    codeBlocks: [code.text],
                    visitedNodes: 0
                )
            }
            guard subtreeNodes.contains(where: { ChatGPTAX.isCodeEditor($0, using: reader) }) else {
                return renderedText(bodies: [current], area: area).map {
                    RenderedBody(text: $0, contextText: $0)
                }
            }
            let parts = reader.children(of: current).compactMap { renderSubtree($0, depth: depth + 1) }
            return RenderedBody(
                text: parts.map(\.text).joined(separator: "\n\n"),
                contextText: parts.map(\.contextText).joined(separator: "\n\n"),
                codeBlocks: parts.flatMap(\.codeBlocks),
                visitedNodes: 0
            )
        }

        guard let rendered = renderSubtree(node, depth: 0) else { return nil }
        return RenderedBody(
            text: rendered.text,
            contextText: rendered.contextText,
            codeBlocks: rendered.codeBlocks,
            visitedNodes: localVisited
        )
    }

    private static func renderedText(bodies: [AXUIElement], area: AXUIElement) -> String? {
        guard let first = bodies.first, let last = bodies.last else { return nil }
        let range: CFTypeRef?
        if bodies.count == 1 {
            range = AXSupport.parameterizedValue(area, "AXTextMarkerRangeForUIElement", first)
        } else if let start = AXSupport.value(first, "AXStartTextMarker"),
                  let end = AXSupport.value(last, "AXEndTextMarker") {
            range = AXSupport.parameterizedValue(area, "AXTextMarkerRangeForUnorderedTextMarkers", [start, end] as CFArray)
        } else {
            range = nil
        }
        guard let range else { return nil }
        return AXSupport.parameterizedValue(area, "AXStringForTextMarkerRange", range) as? String
    }

    static func chatGPTMessageRole(label: String?) -> NativeConversationSnapshot.Message.Role? {
        switch label {
        case "You said:", "你说：", "你说:":
            return .user
        case "ChatGPT said:", "ChatGPT 说：", "ChatGPT 说:":
            return .assistant
        default:
            return nil
        }
    }

    private static func messageRole<Reader: AXNodeReading>(
        _ node: Reader.Node,
        using reader: Reader
    ) -> NativeConversationSnapshot.Message.Role? {
        guard reader.role(of: node) == "AXHeading" else { return nil }
        let label = [reader.title(of: node), reader.descriptionText(of: node), reader.valueText(of: node)]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        return chatGPTMessageRole(label: label)
    }

    private static func geminiMessages(window: AXUIElement) -> [ObservedEntry]? {
        let reader = LiveAXNodeReader.shared
        guard let rows = GeminiAX.conversationRows(in: window, using: reader) else { return nil }
        return rows.map { row in
            let nodes = AXTreeTraversal.nativeChatDescendants(from: row, using: reader)
            if let heading = nodes.first(where: { reader.role(of: $0) == "AXHeading" }),
               let text = reader.descriptionText(of: heading), !text.isEmpty {
                return ObservedEntry(
                    entry: .message(.init(role: .user, renderedText: text)),
                    element: row,
                    selectedText: reader.selectedText(of: heading)
                )
            }
            let staticTexts = nodes.filter { reader.role(of: $0) == kAXStaticTextRole }
            let parts = nodes.compactMap { node -> RenderedBody? in
                if reader.role(of: node) == kAXStaticTextRole,
                   let text = reader.valueText(of: node), !text.isEmpty {
                    return RenderedBody(text: text, contextText: reader.descriptionText(of: node) ?? text)
                }
                guard let attachment = GeminiAX.codeAttachment(for: node, using: reader) else { return nil }
                return RenderedBody(text: attachment.text, contextText: attachment.markdown)
            }
            let text = parts.map(\.text).joined(separator: "\n")
            guard !text.isEmpty else { return ObservedEntry(entry: .gap, element: row, selectedText: nil) }
            let description = parts.map(\.contextText).joined(separator: "\n")
            let descriptions = description.hasSuffix("\n") ? [description, String(description.dropLast())] : [description]
            let contextText = descriptions.first {
                !NativeSelectionMarkdown.boldRanges(description: $0, renderedText: text, selectedText: text).isEmpty
            } ?? (nodes.contains(where: { GeminiAX.isCodeAttachment($0, using: reader) }) ? description : text)
            return ObservedEntry(
                entry: .message(.init(role: .assistant, renderedText: text, contextText: contextText)),
                element: row,
                selectedText: staticTexts.compactMap { reader.selectedText(of: $0) }.first { !$0.isEmpty }
            )
        }
    }
}
