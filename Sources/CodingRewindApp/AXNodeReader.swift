// SPDX-License-Identifier: MIT

import ApplicationServices
import Foundation

@MainActor
package protocol AXNodeReading {
    associatedtype Node

    func nodesEqual(_ lhs: Node, _ rhs: Node) -> Bool
    func parent(of node: Node) -> Node?
    func children(of node: Node) -> [Node]
    func role(of node: Node) -> String?
    func subrole(of node: Node) -> String?
    func identifier(of node: Node) -> String?
    func domIdentifier(of node: Node) -> String?
    func title(of node: Node) -> String?
    func descriptionText(of node: Node) -> String?
    func valueText(of node: Node) -> String?
    func url(of node: Node) -> URL?
    func urlString(of node: Node) -> String?
    func domClasses(of node: Node) -> [String]
    func selectedText(of node: Node) -> String?
    func hasEditableAncestor(of node: Node) -> Bool
}

extension AXNodeReading {
    package func url(of node: Node) -> URL? {
        urlString(of: node).flatMap(URL.init(string:))
    }

    package func hasNonEmptySelectedText(of node: Node?) -> Bool {
        guard let node, let text = selectedText(of: node) else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Live read-only adapter over macOS `AXUIElement`. All AX reads stay isolated on `@MainActor`.
@MainActor
package struct LiveAXNodeReader: AXNodeReading {
    package static let shared = LiveAXNodeReader()
    package init() {}

    package func nodesEqual(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool { CFEqual(lhs, rhs) }
    package func parent(of node: AXUIElement) -> AXUIElement? { AXSupport.parent(node) }
    package func children(of node: AXUIElement) -> [AXUIElement] { AXSupport.children(node) }
    package func role(of node: AXUIElement) -> String? { AXSupport.role(node) }
    package func subrole(of node: AXUIElement) -> String? { AXSupport.subrole(node) }
    package func identifier(of node: AXUIElement) -> String? { AXSupport.identifier(node) }
    package func domIdentifier(of node: AXUIElement) -> String? { AXSupport.domIdentifier(node) }
    package func title(of node: AXUIElement) -> String? { AXSupport.title(node) }
    package func descriptionText(of node: AXUIElement) -> String? { AXSupport.descriptionText(node) }
    package func valueText(of node: AXUIElement) -> String? { AXSupport.valueText(node) }
    package func url(of node: AXUIElement) -> URL? { AXSupport.url(node) }
    package func urlString(of node: AXUIElement) -> String? { AXSupport.urlString(node) }
    package func domClasses(of node: AXUIElement) -> [String] { AXSupport.domClasses(node) }
    package func selectedText(of node: AXUIElement) -> String? { AXSupport.selectedText(node) }
    package func hasEditableAncestor(of node: AXUIElement) -> Bool { AXSupport.hasEditableAncestorValue(node) }
}

/// Stable identifier for a node inside an immutable `InMemoryAXTree`.
package struct InMemoryAXNode: Equatable, Hashable, Sendable {
    package let id: String
    package init(_ id: String) { self.id = id }
}

/// Immutable in-memory AX tree adapter for deterministic host classification and traversal tests.
@MainActor
package struct InMemoryAXTree: AXNodeReading {
    package struct Spec: Sendable {
        package let id: String
        package let role: String?
        package let subrole: String?
        package let identifier: String?
        package let domIdentifier: String?
        package let title: String?
        package let descriptionText: String?
        package let valueText: String?
        package let urlString: String?
        package let domClasses: [String]
        package let selectedText: String?
        package let hasEditableAncestor: Bool
        package let children: [Spec]

        package init(
            id: String,
            role: String? = nil,
            subrole: String? = nil,
            identifier: String? = nil,
            domIdentifier: String? = nil,
            title: String? = nil,
            descriptionText: String? = nil,
            valueText: String? = nil,
            urlString: String? = nil,
            domClasses: [String] = [],
            selectedText: String? = nil,
            hasEditableAncestor: Bool = false,
            children: [Spec] = []
        ) {
            self.id = id
            self.role = role
            self.subrole = subrole
            self.identifier = identifier
            self.domIdentifier = domIdentifier
            self.title = title
            self.descriptionText = descriptionText
            self.valueText = valueText
            self.urlString = urlString
            self.domClasses = domClasses
            self.selectedText = selectedText
            self.hasEditableAncestor = hasEditableAncestor
            self.children = children
        }
    }

    private struct Record {
        let spec: Spec
        let parent: InMemoryAXNode?
        let children: [InMemoryAXNode]
    }

    package let root: InMemoryAXNode
    private let records: [InMemoryAXNode: Record]

    package init(root spec: Spec) {
        var built: [InMemoryAXNode: Record] = [:]
        func insert(_ spec: Spec, parent: InMemoryAXNode?) -> InMemoryAXNode {
            let node = InMemoryAXNode(spec.id)
            precondition(built[node] == nil, "Duplicate InMemoryAXTree node id: \(spec.id)")
            let childNodes = spec.children.map { insert($0, parent: node) }
            built[node] = Record(spec: spec, parent: parent, children: childNodes)
            return node
        }
        self.root = insert(spec, parent: nil)
        self.records = built
    }

    package func node(_ id: String) -> InMemoryAXNode {
        let candidate = InMemoryAXNode(id)
        precondition(records[candidate] != nil, "Unknown InMemoryAXTree node id: \(id)")
        return candidate
    }

    package func nodesEqual(_ lhs: InMemoryAXNode, _ rhs: InMemoryAXNode) -> Bool { lhs == rhs }
    package func parent(of node: InMemoryAXNode) -> InMemoryAXNode? { records[node]?.parent }
    package func children(of node: InMemoryAXNode) -> [InMemoryAXNode] { records[node]?.children ?? [] }
    package func role(of node: InMemoryAXNode) -> String? { records[node]?.spec.role }
    package func subrole(of node: InMemoryAXNode) -> String? { records[node]?.spec.subrole }
    package func identifier(of node: InMemoryAXNode) -> String? { records[node]?.spec.identifier }
    package func domIdentifier(of node: InMemoryAXNode) -> String? { records[node]?.spec.domIdentifier }
    package func title(of node: InMemoryAXNode) -> String? { records[node]?.spec.title }
    package func descriptionText(of node: InMemoryAXNode) -> String? { records[node]?.spec.descriptionText }
    package func valueText(of node: InMemoryAXNode) -> String? { records[node]?.spec.valueText }
    package func urlString(of node: InMemoryAXNode) -> String? { records[node]?.spec.urlString }
    package func domClasses(of node: InMemoryAXNode) -> [String] { records[node]?.spec.domClasses ?? [] }
    package func selectedText(of node: InMemoryAXNode) -> String? { records[node]?.spec.selectedText }
    package func hasEditableAncestor(of node: InMemoryAXNode) -> Bool { records[node]?.spec.hasEditableAncestor ?? false }
}

@MainActor
package enum AXTreeTraversal {
    package enum VisitAction {
        case `continue`
        case skipChildren
        case stop
    }

    package static let webAreaSearchPrunedRoles: Set<String> = [
        kAXMenuBarRole,
        kAXStaticTextRole,
        kAXImageRole,
        kAXScrollBarRole,
        kAXToolbarRole
    ]

    package static func nearestWebArea<Reader: AXNodeReading>(
        of element: Reader.Node?,
        using reader: Reader,
        maxDepth: Int = 48
    ) -> Reader.Node? {
        var current = element
        var depth = 0
        while let node = current, depth < maxDepth {
            depth += 1
            if reader.role(of: node) == "AXWebArea" {
                return node
            }
            current = reader.parent(of: node)
        }
        return nil
    }

    package static func walk<Reader: AXNodeReading>(
        from root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24,
        shouldPrune: (Reader.Node, String?) -> Bool = { _, _ in false },
        visit: (Reader.Node, String?) -> VisitAction
    ) {
        @discardableResult
        func step(_ node: Reader.Node, depth: Int) -> Bool {
            guard depth < maxDepth else { return false }
            let role = reader.role(of: node)
            if shouldPrune(node, role) {
                return false
            }
            switch visit(node, role) {
            case .stop:
                return true
            case .skipChildren:
                return false
            case .continue:
                for child in reader.children(of: node) {
                    if step(child, depth: depth + 1) {
                        return true
                    }
                }
                return false
            }
        }
        _ = step(root, depth: 0)
    }

    package static func walkWebAreaContainers<Reader: AXNodeReading>(
        from root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 24,
        visit: (Reader.Node, String?) -> VisitAction
    ) {
        walk(
            from: root,
            using: reader,
            maxDepth: maxDepth,
            shouldPrune: { _, role in role.map(webAreaSearchPrunedRoles.contains) ?? false },
            visit: visit
        )
    }

    package static func descendants<Reader: AXNodeReading>(
        from root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 96,
        shouldPrune: (Reader.Node, String?) -> Bool = { _, _ in false }
    ) -> [Reader.Node] {
        var result: [Reader.Node] = []
        walk(from: root, using: reader, maxDepth: maxDepth, shouldPrune: shouldPrune) { node, _ in
            result.append(node)
            return .continue
        }
        return result
    }

    package static func nonMenuBarDescendants<Reader: AXNodeReading>(
        from root: Reader.Node,
        using reader: Reader,
        maxDepth: Int = 96
    ) -> [Reader.Node] {
        descendants(from: root, using: reader, maxDepth: maxDepth) { _, role in
            role == kAXMenuBarRole
        }
    }
}
