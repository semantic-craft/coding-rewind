// SPDX-License-Identifier: MIT

import ApplicationServices
import CodingRewindCore
import Foundation

// MARK: - Native Chat Bounded Traversal & Pure Code Predicates

extension AXTreeTraversal {
    package static func walkNativeChat<Reader: AXNodeReading>(
        from root: Reader.Node,
        excludingWebAreas: Bool = false,
        using reader: Reader,
        maxDepth: Int = 96,
        maxNodes: Int = Int.max,
        shouldStop: () -> Bool = { false },
        visit: (Reader.Node, String?) -> VisitAction
    ) {
        let skippedRoles: Set<String> = [kAXOutlineRole, kAXMenuBarRole, kAXTextFieldRole]
        var visitedCount = 0
        walk(
            from: root,
            using: reader,
            maxDepth: maxDepth,
            shouldPrune: { node, role in
                if visitedCount >= maxNodes || (visitedCount & 31 == 0 && shouldStop()) {
                    return true
                }
                if excludingWebAreas, role == "AXWebArea" { return true }
                if let role, skippedRoles.contains(role) { return true }
                if role == kAXButtonRole, !GeminiAX.isCodeAttachment(node, using: reader) { return true }
                if role == kAXTextAreaRole, !ChatGPTAX.isCodeEditor(node, using: reader) { return true }
                return false
            },
            visit: { node, role in
                visitedCount += 1
                if visitedCount > maxNodes || (visitedCount & 31 == 0 && shouldStop()) {
                    return .stop
                }
                return visit(node, role)
            }
        )
    }

    package static func nativeChatDescendants<Reader: AXNodeReading>(
        from root: Reader.Node,
        excludingWebAreas: Bool = false,
        using reader: Reader,
        maxDepth: Int = 96,
        maxNodes: Int = Int.max,
        shouldStop: () -> Bool = { false }
    ) -> [Reader.Node] {
        var result: [Reader.Node] = []
        walkNativeChat(
            from: root,
            excludingWebAreas: excludingWebAreas,
            using: reader,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            shouldStop: shouldStop
        ) { node, _ in
            result.append(node)
            return .continue
        }
        return result
    }
}

struct NativeChatCodeBlock {
    let lines: [[String]]

    var text: String { lines.map { $0.joined() }.joined(separator: "\n") }

    static func geminiAttachment(
        identifier: String?, description: String?, renderedText: String?
    ) -> (text: String, markdown: String)? {
        guard identifier == "code-widget-download-button-code-widget-download-button-code-widget-copy-button-code-widget-copy-button",
              let description, let renderedText, let attachment = renderedText.range(of: "\u{fffc}"),
              let fence = description.range(of: "```"),
              let start = description[fence.upperBound...].firstIndex(of: "\n"),
              let end = description.range(of: "\n```", options: .backwards), start < end.lowerBound else { return nil }
        let code = String(description[description.index(after: start)..<end.lowerBound])
        return (renderedText.replacingCharacters(in: attachment, with: code), description)
    }

    static func isEditor(role: String?, title: String?, classes: [String]) -> Bool {
        role == "AXTextArea" && title == "Edit code" && classes.contains("cm-content")
    }
}

// MARK: - Antigravity Host Classification & Resolution

package enum AntigravityWebAreaClassification: Equatable, Sendable {
    case conversation
    case childFrame
    case disallowed

    package static func classify(url: URL?) -> AntigravityWebAreaClassification {
        guard let url else { return .disallowed }
        if AntigravityConversationID(webAreaURL: url) != nil {
            return .conversation
        }
        if let scheme = url.scheme?.lowercased(), scheme == "data" || scheme == "about" {
            return .childFrame
        }
        return .disallowed
    }

    package static func classify(rawURLString: String?) -> AntigravityWebAreaClassification {
        guard let rawURLString, let url = URL(string: rawURLString) else {
            return .disallowed
        }
        return classify(url: url)
    }

    @MainActor
    package static func classify<Reader: AXNodeReading>(
        webArea: Reader.Node,
        using reader: Reader
    ) -> AntigravityWebAreaClassification {
        classify(url: reader.url(of: webArea))
    }
}

package struct AntigravityConversationDocument<Node> {
    package let webArea: Node
    package let url: URL
    package let conversationID: AntigravityConversationID

    @MainActor
    package func matches<Reader: AXNodeReading>(
        _ other: AntigravityConversationDocument<Node>?,
        using reader: Reader
    ) -> Bool where Reader.Node == Node {
        guard let other else { return false }
        return reader.nodesEqual(webArea, other.webArea) && url == other.url
    }
}

/// Explicitly separates confirmed conversation attribution (safe for capture binding)
/// from child-frame popup eligibility (eligible to show the floating selection capsule,
/// but NEVER attributable to a sibling conversation in the same window).
package enum AntigravityWebAreaResolution<Node> {
    /// Confirmed ownership by a conversation `AXWebArea`: `webArea` is either the conversation
    /// area itself or a `.childFrame` nested inside `conversation.webArea`.
    case confirmedConversation(webArea: Node, conversation: AntigravityConversationDocument<Node>)
    /// A `.childFrame` with no enclosing conversation `AXWebArea`, in a window that contains an
    /// active conversation `AXWebArea`. Eligible for showing the selection popup ONLY; never
    /// confirmed for conversation attribution.
    case popupEligibleChildFrame(webArea: Node)
    /// Explicitly disallowed (editable ancestor, disallowed web area, or child frame without
    /// any active conversation in the window).
    case disallowed
    /// Element is not inside any `AXWebArea` and has no editable ancestor.
    case outsideWebArea

    package var confirmedConversation: AntigravityConversationDocument<Node>? {
        if case .confirmedConversation(_, let conversation) = self { return conversation }
        return nil
    }

    package var popupEligibleWebArea: Node? {
        switch self {
        case .confirmedConversation(let webArea, _), .popupEligibleChildFrame(let webArea): webArea
        case .disallowed, .outsideWebArea: nil
        }
    }

    package var isPopupEligible: Bool { popupEligibleWebArea != nil }

    package var isDisallowed: Bool {
        if case .disallowed = self { return true }
        return false
    }
}

@MainActor
package enum AntigravityAX {
    private static let editableRoles: Set<String> = [
        kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole
    ]

    package static func conversationDocument<Reader: AXNodeReading>(
        forWebArea area: Reader.Node,
        using reader: Reader
    ) -> AntigravityConversationDocument<Reader.Node>? {
        guard let url = reader.url(of: area),
              let id = AntigravityConversationID(webAreaURL: url) else {
            return nil
        }
        return AntigravityConversationDocument(webArea: area, url: url, conversationID: id)
    }

    /// Resolves Antigravity web area ownership for `element`.
    /// Pass `window` when child-frame popup eligibility fallback should be evaluated; pass `nil`
    /// when only confirmed conversation attribution matters.
    package static func resolveWebArea<Reader: AXNodeReading>(
        for element: Reader.Node?,
        in window: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 48
    ) -> AntigravityWebAreaResolution<Reader.Node> {
        resolveWebArea(for: element, using: reader, maxDepth: maxDepth) {
            guard let window else { return false }
            return containsActiveConversationWebArea(in: window, using: reader)
        }
    }

    private static func resolveWebArea<Reader: AXNodeReading>(
        for element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 48,
        windowHasActiveConversation: () -> Bool
    ) -> AntigravityWebAreaResolution<Reader.Node> {
        guard let element else { return .outsideWebArea }
        var current: Reader.Node? = element
        var firstChildFrame: Reader.Node?
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            let role = reader.role(of: node)
            if let role, editableRoles.contains(role) { return .disallowed }
            if reader.hasEditableAncestor(of: node) { return .disallowed }
            if role == "AXWebArea" {
                switch AntigravityWebAreaClassification.classify(webArea: node, using: reader) {
                case .conversation:
                    guard let document = conversationDocument(forWebArea: node, using: reader) else {
                        return .disallowed
                    }
                    return .confirmedConversation(webArea: firstChildFrame ?? node, conversation: document)
                case .disallowed:
                    return .disallowed
                case .childFrame:
                    if firstChildFrame == nil { firstChildFrame = node }
                }
            }
            current = reader.parent(of: node)
        }
        if let childFrame = firstChildFrame {
            return windowHasActiveConversation() ? .popupEligibleChildFrame(webArea: childFrame) : .disallowed
        }
        return .outsideWebArea
    }

    package static func containsActiveConversationWebArea<Reader: AXNodeReading>(
        in root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24
    ) -> Bool {
        var found = false
        AXTreeTraversal.walkWebAreaContainers(from: root, using: reader, maxDepth: maxDepth) { node, role in
            if role == "AXWebArea",
               !reader.hasEditableAncestor(of: node),
               AntigravityWebAreaClassification.classify(webArea: node, using: reader) == .conversation {
                found = true
                return .stop
            }
            return .continue
        }
        return found
    }

    /// Capture-attribution window fallback: only confirmed `.conversation` web areas qualify,
    /// and ambiguity (>1 selected conversation in the window) yields `nil`.
    package static func uniqueSelectedConversation<Reader: AXNodeReading>(
        in window: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24
    ) -> (document: AntigravityConversationDocument<Reader.Node>, selectedText: String)? {
        var matches: [(document: AntigravityConversationDocument<Reader.Node>, selectedText: String)] = []
        AXTreeTraversal.walkWebAreaContainers(from: window, using: reader, maxDepth: maxDepth) { node, role in
            if role == "AXWebArea",
               !reader.hasEditableAncestor(of: node),
               let document = conversationDocument(forWebArea: node, using: reader),
               let selected = reader.selectedText(of: node),
               !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !matches.contains(where: { $0.document.matches(document, using: reader) }) {
                matches.append((document, selected))
                if matches.count > 1 { return .stop }
            }
            return .continue
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Popup-eligibility window fallback: accepts any popup-eligible web area (confirmed
    /// conversation or child frame in an active-conversation window) if uniquely selected.
    package static func uniqueSelectedPopupWebArea<Reader: AXNodeReading>(
        in window: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24
    ) -> Reader.Node? {
        var matches: [Reader.Node] = []
        var cachedWindowHasConversation: Bool?
        func windowHasConversation() -> Bool {
            if let cached = cachedWindowHasConversation { return cached }
            let computed = containsActiveConversationWebArea(in: window, using: reader, maxDepth: maxDepth)
            cachedWindowHasConversation = computed
            return computed
        }

        AXTreeTraversal.walkWebAreaContainers(from: window, using: reader, maxDepth: maxDepth) { node, role in
            guard role == "AXWebArea",
                  !reader.hasEditableAncestor(of: node),
                  reader.hasNonEmptySelectedText(of: node),
                  !matches.contains(where: { reader.nodesEqual($0, node) }) else {
                return .continue
            }
            let resolution = resolveWebArea(
                for: node,
                using: reader,
                windowHasActiveConversation: windowHasConversation
            )
            if resolution.isPopupEligible {
                matches.append(node)
                if matches.count > 1 { return .stop }
            }
            return .continue
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

// MARK: - ChatGPT Host Classification & Traversal

package enum ChatGPTWebAreaClassification: Equatable, Sendable {
    case shell
    case disallowed

    package static func classify(rawURLString: String?) -> Self {
        guard let rawURLString else { return .disallowed }
        if rawURLString == "app://-/index.html"
            || rawURLString.hasPrefix("app://-/index.html#") {
            return .shell
        }
        guard rawURLString.hasPrefix("app://-/index.html?") else {
            return .disallowed
        }
        let afterQuery = rawURLString.dropFirst("app://-/index.html?".count)
        let queryString = String(afterQuery.prefix(while: { $0 != "#" }))
        let queryItems = URLComponents(string: "https://localhost/?" + queryString)?.queryItems ?? []
        let hasCodexView = queryItems.contains {
            $0.name.lowercased() == "view" && $0.value?.lowercased() == "codex"
        }
        return hasCodexView ? .disallowed : .shell
    }

    @MainActor
    package static func classify<Reader: AXNodeReading>(
        webArea: Reader.Node,
        using reader: Reader
    ) -> Self {
        classify(rawURLString: reader.urlString(of: webArea))
    }

    @MainActor
    package static func findShellWebArea<Reader: AXNodeReading>(
        in root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24
    ) -> Reader.Node? {
        var found: Reader.Node?
        AXTreeTraversal.walkWebAreaContainers(from: root, using: reader, maxDepth: maxDepth) { node, role in
            if role == "AXWebArea", classify(webArea: node, using: reader) == .shell {
                found = node
                return .stop
            }
            return .continue
        }
        return found
    }

    @MainActor
    package static func findShellWebArea(in root: AXUIElement) -> AXUIElement? {
        findShellWebArea(in: root, using: LiveAXNodeReader.shared)
    }

    @MainActor
    package static func containsAnyWebArea<Reader: AXNodeReading>(
        in root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24
    ) -> Bool {
        var found = false
        AXTreeTraversal.walkWebAreaContainers(from: root, using: reader, maxDepth: maxDepth) { _, role in
            if role == "AXWebArea" {
                found = true
                return .stop
            }
            return .continue
        }
        return found
    }
}

package enum ChatGPTSurfaceClassification {
    package static func isConversationLandmark(subrole: String?, title: String?) -> Bool {
        subrole == "AXLandmarkRegion" && (title == "Conversation" || title == "对话")
    }

    package static func isCodeSurface(domClasses: [String]) -> Bool {
        domClasses.contains { $0.hasPrefix("CodeSurface-") }
    }

    package static func isMarkdownRoot(domClasses: [String]) -> Bool {
        domClasses.contains { $0.hasPrefix("MarkdownRoot-") }
    }

    package static func isSelectableContainer(
        role: String?,
        subrole: String?,
        title: String?,
        domClasses: [String]
    ) -> Bool {
        isConversationLandmark(subrole: subrole, title: title)
            || isMarkdownRoot(domClasses: domClasses)
            || isCodeSurface(domClasses: domClasses)
    }

    package static func isDisallowedNode(
        role: String?,
        subrole: String?,
        title: String?,
        domClasses: [String],
        hasEditableAncestor: Bool,
        isAllowedCodeEditor: Bool
    ) -> Bool {
        if isAllowedCodeEditor { return false }
        if let role, [kAXTextFieldRole, kAXComboBoxRole, kAXOutlineRole, kAXTextAreaRole].contains(role) {
            return true
        }
        if hasEditableAncestor { return true }
        if let subrole, ["AXLandmarkNavigation", "AXLandmarkComplementary", "AXLandmarkBanner"].contains(subrole) {
            return true
        }
        return false
    }

    package static func isSidebarNode(
        role: String?,
        subrole: String?,
        domIdentifier: String?
    ) -> Bool {
        ["AXList", "AXOutline", "AXButton"].contains(role ?? "")
            || (subrole?.lowercased().contains("navigation") == true)
            || domIdentifier == "app-shell-sidebar"
            || subrole == "AXLandmarkComplementary"
    }
}

@MainActor
package enum ChatGPTAX {
    package struct AncestryInspection<Node> {
        package let hasDisallowedAncestor: Bool
        package let hasSelectableContainer: Bool
        package let allowedCodeEditor: Node?

        package static var empty: Self {
            Self(hasDisallowedAncestor: false, hasSelectableContainer: false, allowedCodeEditor: nil)
        }
    }

    private struct AncestryNode<Node> {
        let node: Node
        let role: String?
        let subrole: String?
        let title: String?
        let domClasses: [String]
        let hasEditableAncestor: Bool
        let isSelectable: Bool
        let isCodeEditorCandidate: Bool
    }

    package static func isShellWebArea<Reader: AXNodeReading>(
        _ node: Reader.Node,
        using reader: Reader
    ) -> Bool {
        reader.role(of: node) == "AXWebArea"
            && ChatGPTWebAreaClassification.classify(webArea: node, using: reader) == .shell
    }

    package static func hasDisallowedWebArea<Reader: AXNodeReading>(
        for element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> Bool {
        guard let webArea = AXTreeTraversal.nearestWebArea(of: element, using: reader, maxDepth: maxDepth) else {
            return false
        }
        return ChatGPTWebAreaClassification.classify(webArea: webArea, using: reader) == .disallowed
    }

    package static func owningShellWebArea<Reader: AXNodeReading>(
        for element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> Reader.Node? {
        guard let webArea = AXTreeTraversal.nearestWebArea(of: element, using: reader, maxDepth: maxDepth),
              ChatGPTWebAreaClassification.classify(webArea: webArea, using: reader) == .shell else {
            return nil
        }
        return webArea
    }

    package static func isCodeEditor<Reader: AXNodeReading>(
        _ node: Reader.Node,
        using reader: Reader
    ) -> Bool {
        NativeChatCodeBlock.isEditor(
            role: reader.role(of: node),
            title: reader.title(of: node),
            classes: reader.domClasses(of: node)
        )
    }

    package static func inspectAncestry<Reader: AXNodeReading>(
        of element: Reader.Node?,
        shellWebArea: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> AncestryInspection<Reader.Node> {
        guard let element, !reader.nodesEqual(element, shellWebArea) else {
            return .empty
        }

        var chain: [AncestryNode<Reader.Node>] = []
        var reachedShell = false
        var current: Reader.Node? = element
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            if reader.nodesEqual(node, shellWebArea) {
                reachedShell = true
                break
            }
            let role = reader.role(of: node)
            let subrole = reader.subrole(of: node)
            let title = reader.title(of: node)
            let domClasses = reader.domClasses(of: node)
            chain.append(AncestryNode(
                node: node,
                role: role,
                subrole: subrole,
                title: title,
                domClasses: domClasses,
                hasEditableAncestor: reader.hasEditableAncestor(of: node),
                isSelectable: ChatGPTSurfaceClassification.isSelectableContainer(
                    role: role, subrole: subrole, title: title, domClasses: domClasses
                ),
                isCodeEditorCandidate: NativeChatCodeBlock.isEditor(
                    role: role, title: title, classes: domClasses
                )
            ))
            if role == "AXWebArea" { break }
            current = reader.parent(of: node)
        }

        let editorIndex: Int? = if reachedShell,
                                   let idx = chain.firstIndex(where: \.isCodeEditorCandidate),
                                   chain[idx...].contains(where: \.isSelectable) {
            idx
        } else {
            nil
        }

        for (index, item) in chain.enumerated() {
            let insideAllowedEditor = editorIndex.map { index <= $0 } ?? false
            if ChatGPTSurfaceClassification.isDisallowedNode(
                role: item.role,
                subrole: item.subrole,
                title: item.title,
                domClasses: item.domClasses,
                hasEditableAncestor: item.hasEditableAncestor,
                isAllowedCodeEditor: insideAllowedEditor
            ) {
                return AncestryInspection(hasDisallowedAncestor: true, hasSelectableContainer: false, allowedCodeEditor: nil)
            }
        }

        return AncestryInspection(
            hasDisallowedAncestor: false,
            hasSelectableContainer: reachedShell && chain.contains(where: \.isSelectable),
            allowedCodeEditor: editorIndex.map { chain[$0].node }
        )
    }

    package static func renderedCodeEditor<Reader: AXNodeReading>(
        owning focused: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> Reader.Node? {
        var node: Reader.Node? = focused
        var editor: Reader.Node?
        var inConversation = false
        var depth = 0
        while let current = node, depth < maxDepth {
            depth += 1
            if isCodeEditor(current, using: reader) { editor = current }
            if ChatGPTSurfaceClassification.isConversationLandmark(
                subrole: reader.subrole(of: current),
                title: reader.title(of: current)
            ) {
                inConversation = true
            }
            if isShellWebArea(current, using: reader) {
                return inConversation ? editor : nil
            }
            node = reader.parent(of: current)
        }
        return nil
    }

    package static func isCaptureFocusDisallowed<Reader: AXNodeReading>(
        focused: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> Bool {
        let selectedCode = focused.flatMap { renderedCodeEditor(owning: $0, using: reader, maxDepth: maxDepth) }
        var current = focused
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            let role = reader.role(of: node) ?? ""
            let isAllowedEditor = selectedCode.map { reader.nodesEqual(node, $0) } ?? false
            if ([kAXTextAreaRole, kAXTextFieldRole, kAXOutlineRole].contains(role) && !isAllowedEditor)
                || (role == "AXWebArea" && !isShellWebArea(node, using: reader)) {
                return true
            }
            current = reader.parent(of: node)
        }
        return false
    }

    package static func findConversationLandmark<Reader: AXNodeReading>(
        in shellWebArea: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 48,
        maxNodes: Int = 600,
        shouldStop: () -> Bool = { false }
    ) -> Reader.Node? {
        var match: Reader.Node?
        for child in reader.children(of: shellWebArea) {
            if shouldStop() { break }
            AXTreeTraversal.walkNativeChat(
                from: child,
                excludingWebAreas: true,
                using: reader,
                maxDepth: maxDepth,
                maxNodes: maxNodes,
                shouldStop: shouldStop
            ) { node, _ in
                if ChatGPTSurfaceClassification.isConversationLandmark(
                    subrole: reader.subrole(of: node),
                    title: reader.title(of: node)
                ) {
                    match = node
                    return .stop
                }
                return .continue
            }
            if let match { return match }
        }
        return nil
    }

    static func codeBlock<Reader: AXNodeReading>(
        fromEditor editor: Reader.Node,
        using reader: Reader
    ) -> NativeChatCodeBlock? {
        let lines = reader.children(of: editor).filter { reader.domClasses(of: $0).contains("cm-line") }
        guard !lines.isEmpty else { return nil }
        return NativeChatCodeBlock(lines: lines.map { line in
            AXTreeTraversal.nativeChatDescendants(from: line, using: reader)
                .filter { reader.role(of: $0) == kAXStaticTextRole }
                .compactMap { reader.valueText(of: $0) }
        })
    }

    package static func isSidebarElement<Reader: AXNodeReading>(
        _ node: Reader.Node,
        withinWindow window: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> Bool {
        var current = reader.parent(of: node)
        var depth = 0
        while let ancestor = current, !reader.nodesEqual(ancestor, window), depth < maxDepth {
            depth += 1
            if ChatGPTSurfaceClassification.isSidebarNode(
                role: reader.role(of: ancestor),
                subrole: reader.subrole(of: ancestor),
                domIdentifier: reader.domIdentifier(of: ancestor)
            ) {
                return true
            }
            current = reader.parent(of: ancestor)
        }
        return false
    }
}

// MARK: - Gemini Host Classification & Traversal

@MainActor
package enum GeminiAX {
    private static let disallowedPopupRoles: Set<String> = [
        kAXTextAreaRole, kAXTextFieldRole, kAXOutlineRole,
        kAXToolbarRole, kAXScrollBarRole, kAXSplitterRole
    ]
    private static let disallowedCaptureRoles: Set<String> = [
        kAXTextAreaRole, kAXTextFieldRole, kAXOutlineRole
    ]
    private static let rejectedMessageIdentifiers: Set<String> = [
        "copy-button", "thumb-up-unselected", "thumb-down-unselected"
    ]
    private static let rejectedMessageLabels: Set<String> = [
        "更多操作", "重新生成", "More actions", "More options", "Regenerate", "Redo"
    ]

    package static func codeAttachment<Reader: AXNodeReading>(
        for node: Reader.Node,
        using reader: Reader
    ) -> (text: String, markdown: String)? {
        NativeChatCodeBlock.geminiAttachment(
            identifier: reader.identifier(of: node),
            description: reader.descriptionText(of: node),
            renderedText: reader.valueText(of: node)
        )
    }

    package static func isCodeAttachment<Reader: AXNodeReading>(
        _ node: Reader.Node,
        using reader: Reader
    ) -> Bool {
        reader.role(of: node) == kAXButtonRole && codeAttachment(for: node, using: reader) != nil
    }

    package static func isContentColumn<Reader: AXNodeReading>(
        _ node: Reader.Node,
        using reader: Reader
    ) -> Bool {
        reader.role(of: node) == kAXColumnRole && reader.identifier(of: node) == "content"
    }

    package static func isConversationRow<Reader: AXNodeReading>(
        _ node: Reader.Node,
        using reader: Reader
    ) -> Bool {
        guard reader.role(of: node) == kAXRowRole,
              let parent = reader.parent(of: node) else {
            return false
        }
        return reader.children(of: parent).contains { isContentColumn($0, using: reader) }
    }

    package static func conversationRows<Reader: AXNodeReading>(
        in window: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 96
    ) -> [Reader.Node]? {
        guard let column = AXTreeTraversal.nativeChatDescendants(
            from: window,
            using: reader,
            maxDepth: maxDepth
        ).first(where: { isContentColumn($0, using: reader) }),
              let content = reader.parent(of: column) else {
            return nil
        }
        return reader.children(of: content).filter { reader.role(of: $0) == kAXRowRole }
    }

    package static func hasDisallowedAncestor<Reader: AXNodeReading>(
        of element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 48
    ) -> Bool {
        var current = element
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            if let role = reader.role(of: node), disallowedPopupRoles.contains(role) { return true }
            if reader.hasEditableAncestor(of: node) { return true }
            current = reader.parent(of: node)
        }
        return false
    }

    package static func isCaptureFocusDisallowed<Reader: AXNodeReading>(
        focused: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 64
    ) -> Bool {
        var current = focused
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            if let role = reader.role(of: node), disallowedCaptureRoles.contains(role) { return true }
            current = reader.parent(of: node)
        }
        return false
    }

    package static func isMessageContentElement<Reader: AXNodeReading>(
        _ element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 40
    ) -> Bool {
        guard let element else { return false }

        var matchedMessageContent = false
        var insideConversationRow = false
        var current: Reader.Node? = element
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            let role = reader.role(of: node) ?? ""
            let identifier = reader.identifier(of: node) ?? ""
            let title = reader.title(of: node) ?? ""
            let desc = reader.descriptionText(of: node) ?? ""

            if rejectedMessageIdentifiers.contains(identifier)
                || rejectedMessageLabels.contains(title)
                || rejectedMessageLabels.contains(desc) {
                return false
            }
            if [kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole].contains(role),
               !isCodeAttachment(node, using: reader) {
                return false
            }
            if role == kAXStaticTextRole,
               let text = reader.valueText(of: node),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                matchedMessageContent = true
            } else if role == "AXHeading",
                      !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                matchedMessageContent = true
            } else if isCodeAttachment(node, using: reader) {
                matchedMessageContent = true
            }

            if isConversationRow(node, using: reader) {
                insideConversationRow = true
                break
            }
            current = reader.parent(of: node)
        }
        return matchedMessageContent && insideConversationRow
    }
}
