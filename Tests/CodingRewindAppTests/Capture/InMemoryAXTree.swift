// SPDX-License-Identifier: MIT

import Foundation
@testable import CodingRewindApp

/// Stable identifier for a node inside an immutable `InMemoryAXTree`.
struct InMemoryAXNode: Equatable, Hashable, Sendable {
    let id: String
    init(_ id: String) { self.id = id }
}

/// Immutable in-memory AX tree adapter for deterministic host classification and traversal tests.
@MainActor
struct InMemoryAXTree: AXNodeReading {
    struct Spec: Sendable {
        let id: String
        let role: String?
        let subrole: String?
        let identifier: String?
        let domIdentifier: String?
        let title: String?
        let descriptionText: String?
        let valueText: String?
        let urlString: String?
        let domClasses: [String]
        let selectedText: String?
        let hasEditableAncestor: Bool
        let children: [Spec]

        init(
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

    let root: InMemoryAXNode
    private let records: [InMemoryAXNode: Record]

    init(root spec: Spec) {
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

    func node(_ id: String) -> InMemoryAXNode {
        let candidate = InMemoryAXNode(id)
        precondition(records[candidate] != nil, "Unknown InMemoryAXTree node id: \(id)")
        return candidate
    }

    func nodesEqual(_ lhs: InMemoryAXNode, _ rhs: InMemoryAXNode) -> Bool { lhs == rhs }
    func parent(of node: InMemoryAXNode) -> InMemoryAXNode? { records[node]?.parent }
    func children(of node: InMemoryAXNode) -> [InMemoryAXNode] { records[node]?.children ?? [] }
    func role(of node: InMemoryAXNode) -> String? { records[node]?.spec.role }
    func subrole(of node: InMemoryAXNode) -> String? { records[node]?.spec.subrole }
    func identifier(of node: InMemoryAXNode) -> String? { records[node]?.spec.identifier }
    func domIdentifier(of node: InMemoryAXNode) -> String? { records[node]?.spec.domIdentifier }
    func title(of node: InMemoryAXNode) -> String? { records[node]?.spec.title }
    func descriptionText(of node: InMemoryAXNode) -> String? { records[node]?.spec.descriptionText }
    func valueText(of node: InMemoryAXNode) -> String? { records[node]?.spec.valueText }
    func urlString(of node: InMemoryAXNode) -> String? { records[node]?.spec.urlString }
    func domClasses(of node: InMemoryAXNode) -> [String] { records[node]?.spec.domClasses ?? [] }
    func selectedText(of node: InMemoryAXNode) -> String? { records[node]?.spec.selectedText }
    func hasEditableAncestor(of node: InMemoryAXNode) -> Bool { records[node]?.spec.hasEditableAncestor ?? false }
}
