// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import CodingRewindCore
import Foundation

@MainActor
enum NativeChatAXCapture {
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
                      entry.renderedText.range(of: selectedText, options: .literal,
                          range: range.upperBound..<entry.renderedText.endIndex) == nil else { return false }
                return message.codeBlocks.contains { $0.range(of: selectedText, options: .literal) != nil }
            }
            return matching.count == 1
        }

        func result(app: AXUIElement, selectedText: String, backlink: URL? = nil) -> NativeChatCapture {
            guard let currentWindow = AXSupport.focusedWindow(app), CFEqual(window, currentWindow),
                  let current = read(host: host, window: currentWindow),
                  messages.map(\.entry) == current.map(\.entry) else { return NativeChatCapture(host: host, title: title) }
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
            guard CFEqual(messages[selectedIndex].element, current[selectedIndex].element) else { return metadata }
            return NativeChatCapture(host: host, title: title, backlink: backlink,
                snapshot: .init(entries: messages.map(\.entry), anchor: anchor), renderedSelection: selectedText)
        }
    }

    struct ObservedEntry {
        let entry: NativeConversationSnapshot.Entry
        let element: AXUIElement
        let selectedText: String?
        var codeBlocks: [String] = []
    }

    static func observe(app: AXUIElement, bundleIdentifier: String, windowTitle: String?, focused: AXUIElement?) -> Observation? {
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
        return Observation(host: host, title: title(host: host, windowTitle: windowTitle), window: window,
            messages: read(host: host, window: window) ?? [])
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

    private static func read(host: NativeChatHost, window: AXUIElement) -> [ObservedEntry]? {
        switch host {
        case .chatGPT: chatGPTMessages(window: window)
        case .gemini: geminiMessages(window: window)
        }
    }

    private static func chatGPTMessages(window: AXUIElement) -> [ObservedEntry]? {
        let reader = LiveAXNodeReader.shared
        guard let area = ChatGPTWebAreaClassification.findShellWebArea(in: window, using: reader),
              let conversation = ChatGPTAX.findConversationLandmark(in: area, using: reader) else { return nil }
        let groups = AXTreeTraversal.nativeChatDescendants(from: conversation, excludingWebAreas: true, using: reader)
            .filter { reader.children(of: $0).contains { messageRole($0) != nil } }
        var result: [ObservedEntry] = []
        for group in groups {
            var heading: AXUIElement?
            var role: NativeConversationSnapshot.Message.Role?
            var bodies: [AXUIElement] = []
            var selected: String?
            func appendMessage() {
                guard let heading, let role else { return }
                let rendered = renderedMessage(bodies: bodies, area: area)
                let text = rendered?.text ?? ""
                let entry: NativeConversationSnapshot.Entry = text.isEmpty ? .gap : .message(.init(
                    role: role, renderedText: text, contextText: rendered?.contextText))
                result.append(ObservedEntry(entry: entry, element: heading, selectedText: selected, codeBlocks: rendered?.codeBlocks ?? []))
            }
            for node in reader.children(of: group) {
                if let nextRole = messageRole(node) {
                    appendMessage()
                    heading = node
                    role = nextRole
                    bodies = []
                    selected = nil
                } else if role != nil {
                    guard [kAXGroupRole, kAXStaticTextRole].contains(reader.role(of: node) ?? ""),
                          let text = renderedMessage(bodies: [node], area: area)?.text, !text.isEmpty else { continue }
                    bodies.append(node)
                    if let selection = reader.selectedText(of: node), !selection.isEmpty {
                        selected = selection
                    }
                }
            }
            appendMessage()
        }
        return result
    }

    private struct RenderedMessage {
        let text: String
        let contextText: String
        var codeBlocks: [String] = []
    }

    private static func renderedMessage(bodies: [AXUIElement], area: AXUIElement) -> RenderedMessage? {
        let reader = LiveAXNodeReader.shared
        let hasCodeEditor: (AXUIElement) -> Bool = { node in
            AXTreeTraversal.nativeChatDescendants(from: node, using: reader).contains {
                ChatGPTAX.isCodeEditor($0, using: reader)
            }
        }
        guard bodies.contains(where: hasCodeEditor) else {
            return renderedText(bodies: bodies, area: area).map { RenderedMessage(text: $0, contextText: $0) }
        }
        func render(_ node: AXUIElement) -> RenderedMessage? {
            let nodes = AXTreeTraversal.nativeChatDescendants(from: node, using: reader)
            if ChatGPTSurfaceClassification.isCodeSurface(domClasses: reader.domClasses(of: node)),
               let editor = nodes.first(where: { ChatGPTAX.isCodeEditor($0, using: reader) }),
               let code = ChatGPTAX.codeBlock(fromEditor: editor, using: reader) {
                return RenderedMessage(text: code.text, contextText: NativeSelectionMarkdown.codeBlock(code.text), codeBlocks: [code.text])
            }
            guard nodes.contains(where: { ChatGPTAX.isCodeEditor($0, using: reader) }) else {
                return renderedText(bodies: [node], area: area).map { RenderedMessage(text: $0, contextText: $0) }
            }
            let parts = reader.children(of: node).compactMap(render)
            return RenderedMessage(text: parts.map(\.text).joined(separator: "\n\n"),
                contextText: parts.map(\.contextText).joined(separator: "\n\n"), codeBlocks: parts.flatMap(\.codeBlocks))
        }
        let parts = bodies.compactMap(render)
        return RenderedMessage(text: parts.map(\.text).joined(separator: "\n\n"),
            contextText: parts.map(\.contextText).joined(separator: "\n\n"), codeBlocks: parts.flatMap(\.codeBlocks))
    }

    private static func renderedText(bodies: [AXUIElement], area: AXUIElement) -> String? {
        guard let first = bodies.first, let last = bodies.last else { return nil }
        let range: CFTypeRef?
        if bodies.count == 1 {
            range = AXSupport.parameterizedValue(area, "AXTextMarkerRangeForUIElement", first)
        } else if let start = AXSupport.value(first, "AXStartTextMarker"), let end = AXSupport.value(last, "AXEndTextMarker") {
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

    private static func messageRole(_ node: AXUIElement) -> NativeConversationSnapshot.Message.Role? {
        guard AXSupport.role(node) == "AXHeading" else { return nil }
        let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { AXSupport.string(node, $0) }.first { !$0.isEmpty }
        return chatGPTMessageRole(label: label)
    }

    private static func geminiMessages(window: AXUIElement) -> [ObservedEntry]? {
        let reader = LiveAXNodeReader.shared
        guard let rows = GeminiAX.conversationRows(in: window, using: reader) else { return nil }
        return rows.map { row in
            let nodes = AXTreeTraversal.nativeChatDescendants(from: row, using: reader)
            if let heading = nodes.first(where: { reader.role(of: $0) == "AXHeading" }),
               let text = reader.descriptionText(of: heading), !text.isEmpty {
                return ObservedEntry(entry: .message(.init(role: .user, renderedText: text)), element: row,
                    selectedText: reader.selectedText(of: heading))
            }
            let staticTexts = nodes.filter { reader.role(of: $0) == kAXStaticTextRole }
            let parts = nodes.compactMap { node -> RenderedMessage? in
                if reader.role(of: node) == kAXStaticTextRole,
                   let text = reader.valueText(of: node), !text.isEmpty {
                    return RenderedMessage(text: text, contextText: reader.descriptionText(of: node) ?? text)
                }
                guard let attachment = GeminiAX.codeAttachment(for: node, using: reader) else { return nil }
                return RenderedMessage(text: attachment.text, contextText: attachment.markdown)
            }
            let text = parts.map(\.text).joined(separator: "\n")
            guard !text.isEmpty else { return ObservedEntry(entry: .gap, element: row, selectedText: nil) }
            let description = parts.map(\.contextText).joined(separator: "\n")
            let descriptions = description.hasSuffix("\n") ? [description, String(description.dropLast())] : [description]
            let contextText = descriptions.first {
                !NativeSelectionMarkdown.boldRanges(description: $0, renderedText: text, selectedText: text).isEmpty
            } ?? (nodes.contains(where: { GeminiAX.isCodeAttachment($0, using: reader) }) ? description : text)
            return ObservedEntry(entry: .message(.init(role: .assistant, renderedText: text, contextText: contextText)), element: row,
                selectedText: staticTexts.compactMap { reader.selectedText(of: $0) }.first { !$0.isEmpty })
        }
    }
}
