// SPDX-License-Identifier: MIT

import Foundation

public enum SnippetRole: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case question
    case claim
    case evidence
    case decision

    public var tag: String {
        "role/\(rawValue)"
    }

    public static let allTags: [String] = allCases.map(\.tag)

    public init?(tag: String) {
        var cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        let lowered = cleaned.lowercased()
        guard lowered.hasPrefix("role/") else {
            return nil
        }
        self.init(rawValue: String(lowered.dropFirst("role/".count)))
    }

    public static func isRoleNamespaceTag(_ raw: String) -> Bool {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        let lowered = cleaned.lowercased()
        return lowered == "role" || lowered.hasPrefix("role/")
    }

    public static func first(inTags tags: [String]) -> SnippetRole? {
        for tag in tags {
            if let role = SnippetRole(tag: tag) {
                return role
            }
        }
        return nil
    }

    public static func replacementTags(setting role: SnippetRole?) -> (addTags: [String], removeTags: [String]) {
        guard let role else {
            return (addTags: [], removeTags: allTags)
        }
        return (
            addTags: [role.tag],
            removeTags: allCases.filter { $0 != role }.map(\.tag)
        )
    }
}

public enum SnippetLinkKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case supports = "supports"
    case contradicts = "contradicts"
    case answers = "answers"
    case supersedes = "supersedes"
    case derivesFrom = "derives-from"
}

public struct SnippetLink: Codable, Equatable, Hashable, Sendable {
    public static let maxRationaleCharacters = 140

    public let kind: SnippetLinkKind
    public let targetID: String
    public let rationale: String?

    public init(kind: SnippetLinkKind, targetID: String, rationale: String? = nil) {
        self.kind = kind
        self.targetID = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rationale = Self.sanitizeRationale(rationale)
    }

    public static func sanitizeRationale(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        if singleLine.count <= maxRationaleCharacters {
            return singleLine
        }
        return String(singleLine.prefix(maxRationaleCharacters)).trimmingCharacters(in: .whitespaces)
    }
}

public struct SnippetLinkRemoval: Codable, Equatable, Hashable, Sendable {
    public let kind: SnippetLinkKind
    public let targetID: String

    public init(kind: SnippetLinkKind, targetID: String) {
        self.kind = kind
        self.targetID = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum SnippetLinkDirection: String, Codable, Equatable, Hashable, Sendable {
    case outgoing
    case incoming
}

public struct ResolvedSnippetLink: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String {
        "\(direction.rawValue):\(kind.rawValue):\(peerID)"
    }

    public let direction: SnippetLinkDirection
    public let kind: SnippetLinkKind
    public let peerID: String
    public let peerTitle: String?
    public let peerRole: SnippetRole?
    public let peerStatus: SnippetStatus?
    public let rationale: String?

    public var isDangling: Bool {
        peerTitle == nil
    }

    public init(
        direction: SnippetLinkDirection,
        kind: SnippetLinkKind,
        peerID: String,
        peerTitle: String? = nil,
        peerRole: SnippetRole? = nil,
        peerStatus: SnippetStatus? = nil,
        rationale: String? = nil
    ) {
        self.direction = direction
        self.kind = kind
        self.peerID = peerID
        self.peerTitle = peerTitle
        self.peerRole = peerRole
        self.peerStatus = peerStatus
        self.rationale = rationale
    }
}

public enum KnowledgeTensionKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case contradiction = "contradiction"
    case answeredOpenQuestion = "answered_open_question"
    case openQuestion = "open_question"
    case unsupportedClaim = "unsupported_claim"
    case supersededActive = "superseded_active"
    case expiringHot = "expiring_hot"
}

public enum KnowledgeTensionSeverity: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case high
    case medium
    case low

    private var sortRank: Int {
        switch self {
        case .high: return 0
        case .medium: return 1
        case .low: return 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortRank < rhs.sortRank
    }
}

public struct KnowledgeTension: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: KnowledgeTensionKind
    public let severity: KnowledgeTensionSeverity
    public let primaryClipID: String
    public let primaryTitle: String
    public let relatedClipIDs: [String]
    public let relatedTitles: [String]
    public let rationale: String?

    public init(
        id: String,
        kind: KnowledgeTensionKind,
        severity: KnowledgeTensionSeverity,
        primaryClipID: String,
        primaryTitle: String,
        relatedClipIDs: [String] = [],
        relatedTitles: [String] = [],
        rationale: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.primaryClipID = primaryClipID
        self.primaryTitle = primaryTitle
        self.relatedClipIDs = relatedClipIDs
        self.relatedTitles = relatedTitles
        self.rationale = rationale
    }

    public var involvedClipIDs: [String] {
        var result = [primaryClipID]
        for id in relatedClipIDs where !result.contains(id) {
            result.append(id)
        }
        return result
    }
}

public struct KnowledgeRoleAssignment: Codable, Equatable, Hashable, Sendable {
    public let clipID: String
    public let role: SnippetRole?

    public init(clipID: String, role: SnippetRole?) {
        self.clipID = clipID
        self.role = role
    }
}

public struct KnowledgeLinkAddition: Codable, Equatable, Hashable, Sendable {
    public let sourceID: String
    public let targetID: String
    public let kind: SnippetLinkKind
    public let rationale: String?

    public init(sourceID: String, targetID: String, kind: SnippetLinkKind, rationale: String? = nil) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.kind = kind
        self.rationale = SnippetLink.sanitizeRationale(rationale)
    }
}

public struct KnowledgeLinkRemoval: Codable, Equatable, Hashable, Sendable {
    public let sourceID: String
    public let targetID: String
    public let kind: SnippetLinkKind

    public init(sourceID: String, targetID: String, kind: SnippetLinkKind) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.kind = kind
    }
}

public struct KnowledgeGraphApplyInput: Equatable, Sendable {
    public var setRoles: [KnowledgeRoleAssignment]
    public var addLinks: [KnowledgeLinkAddition]
    public var removeLinks: [KnowledgeLinkRemoval]

    public init(
        setRoles: [KnowledgeRoleAssignment] = [],
        addLinks: [KnowledgeLinkAddition] = [],
        removeLinks: [KnowledgeLinkRemoval] = []
    ) {
        self.setRoles = setRoles
        self.addLinks = addLinks
        self.removeLinks = removeLinks
    }

    public var isEmpty: Bool {
        setRoles.isEmpty && addLinks.isEmpty && removeLinks.isEmpty
    }
}

public struct KnowledgeGraphApplyResult: Codable, Equatable, Sendable {
    public let updatedClipIDs: [String]
    public let updatedCount: Int
    public let appliedRoles: Int
    public let addedLinks: Int
    public let removedLinks: Int

    public init(
        updatedClipIDs: [String],
        appliedRoles: Int,
        addedLinks: Int,
        removedLinks: Int
    ) {
        self.updatedClipIDs = updatedClipIDs
        self.updatedCount = updatedClipIDs.count
        self.appliedRoles = appliedRoles
        self.addedLinks = addedLinks
        self.removedLinks = removedLinks
    }
}

public struct KnowledgeTensionsResult: Codable, Equatable, Sendable {
    public let tensions: [KnowledgeTension]
    public let resolution: SnippetResolutionMode
    public let pendingOutboxCount: Int

    public init(
        tensions: [KnowledgeTension],
        resolution: SnippetResolutionMode,
        pendingOutboxCount: Int
    ) {
        self.tensions = tensions
        self.resolution = resolution
        self.pendingOutboxCount = pendingOutboxCount
    }
}

public struct KnowledgeNodeSnapshot: Equatable, Sendable {
    public let id: String
    public let title: String
    public let status: SnippetStatus
    public let role: SnippetRole?
    public let links: [SnippetLink]
    public let places: [PlaceRef]
    public let noteCount: Int
    public let createdAt: Date

    public init(
        id: String,
        title: String,
        status: SnippetStatus,
        role: SnippetRole?,
        links: [SnippetLink],
        places: [PlaceRef],
        noteCount: Int,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.role = role
        self.links = links
        self.places = places
        self.noteCount = noteCount
        self.createdAt = createdAt
    }

    public init(record: SnippetRecord) {
        let fallbackTitle = record.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (fallbackTitle?.isEmpty == false ? fallbackTitle! : nil)
            ?? record.sourceTitle
        self.init(
            id: record.id,
            title: resolvedTitle,
            status: record.status,
            role: record.role,
            links: record.links,
            places: record.places,
            noteCount: record.notes.count,
            createdAt: record.createdAt
        )
    }
}

public struct KnowledgeGraphAnalysis: Equatable, Sendable {
    public let outgoingByID: [String: [ResolvedSnippetLink]]
    public let incomingByID: [String: [ResolvedSnippetLink]]
    public let tensions: [KnowledgeTension]

    public static let empty = KnowledgeGraphAnalysis(outgoingByID: [:], incomingByID: [:], tensions: [])

    public init(
        outgoingByID: [String: [ResolvedSnippetLink]],
        incomingByID: [String: [ResolvedSnippetLink]],
        tensions: [KnowledgeTension]
    ) {
        self.outgoingByID = outgoingByID
        self.incomingByID = incomingByID
        self.tensions = tensions
    }

    public func resolvedLinks(for clipID: String) -> [ResolvedSnippetLink] {
        (outgoingByID[clipID] ?? []) + (incomingByID[clipID] ?? [])
    }

    public func supersedingLink(for clipID: String) -> ResolvedSnippetLink? {
        incomingByID[clipID]?.first { $0.kind == .supersedes && !$0.isDangling }
    }
}

public enum KnowledgeTensionDetector {
    public static let expiringHotMinAgeSeconds: TimeInterval = 48 * 3600
    public static let expiringHotMaxAgeSeconds: TimeInterval = RewindCard.hotWindowSeconds

    public static func analyze(
        nodes: [KnowledgeNodeSnapshot],
        now: Date = Date()
    ) -> KnowledgeGraphAnalysis {
        let nodesByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var outgoingByID: [String: [ResolvedSnippetLink]] = [:]
        var incomingByID: [String: [ResolvedSnippetLink]] = [:]

        for node in nodes {
            var resolvedOutgoing: [ResolvedSnippetLink] = []
            for link in node.links where link.targetID != node.id {
                let target = nodesByID[link.targetID]
                let outLink = ResolvedSnippetLink(
                    direction: .outgoing,
                    kind: link.kind,
                    peerID: link.targetID,
                    peerTitle: target?.title,
                    peerRole: target?.role,
                    peerStatus: target?.status,
                    rationale: link.rationale
                )
                resolvedOutgoing.append(outLink)
                if target != nil {
                    let inLink = ResolvedSnippetLink(
                        direction: .incoming,
                        kind: link.kind,
                        peerID: node.id,
                        peerTitle: node.title,
                        peerRole: node.role,
                        peerStatus: node.status,
                        rationale: link.rationale
                    )
                    incomingByID[link.targetID, default: []].append(inLink)
                }
            }
            if !resolvedOutgoing.isEmpty {
                outgoingByID[node.id] = resolvedOutgoing
            }
        }

        var tensions: [KnowledgeTension] = []
        var seenContradictionPairs: Set<String> = []
        var epistemicClipIDs: Set<String> = []

        for node in nodes where node.status != .synthesized {
            let outgoing = outgoingByID[node.id] ?? []
            let incoming = incomingByID[node.id] ?? []

            for link in outgoing where link.kind == .contradicts {
                guard let target = nodesByID[link.peerID], target.status != .synthesized else { continue }
                let pairKey = node.id < target.id ? "\(node.id)|\(target.id)" : "\(target.id)|\(node.id)"
                guard seenContradictionPairs.insert(pairKey).inserted else { continue }
                tensions.append(
                    KnowledgeTension(
                        id: "contradiction:\(pairKey)",
                        kind: .contradiction,
                        severity: .high,
                        primaryClipID: node.id,
                        primaryTitle: node.title,
                        relatedClipIDs: [target.id],
                        relatedTitles: [target.title],
                        rationale: link.rationale
                    )
                )
                epistemicClipIDs.insert(node.id)
                epistemicClipIDs.insert(target.id)
            }

            if node.role == .question {
                let answerLinks = incoming.filter { $0.kind == .answers && !$0.isDangling }
                if !answerLinks.isEmpty {
                    tensions.append(
                        KnowledgeTension(
                            id: "answered_open_question:\(node.id)",
                            kind: .answeredOpenQuestion,
                            severity: .medium,
                            primaryClipID: node.id,
                            primaryTitle: node.title,
                            relatedClipIDs: answerLinks.map(\.peerID),
                            relatedTitles: answerLinks.compactMap(\.peerTitle),
                            rationale: answerLinks.first?.rationale
                        )
                    )
                    epistemicClipIDs.insert(node.id)
                } else if node.noteCount == 0 {
                    tensions.append(
                        KnowledgeTension(
                            id: "open_question:\(node.id)",
                            kind: .openQuestion,
                            severity: .medium,
                            primaryClipID: node.id,
                            primaryTitle: node.title
                        )
                    )
                    epistemicClipIDs.insert(node.id)
                }
            }

            let supersedingLinks = incoming.filter { $0.kind == .supersedes && !$0.isDangling }
            if !supersedingLinks.isEmpty {
                tensions.append(
                    KnowledgeTension(
                        id: "superseded_active:\(node.id)",
                        kind: .supersededActive,
                        severity: .low,
                        primaryClipID: node.id,
                        primaryTitle: node.title,
                        relatedClipIDs: supersedingLinks.map(\.peerID),
                        relatedTitles: supersedingLinks.compactMap(\.peerTitle),
                        rationale: supersedingLinks.first?.rationale
                    )
                )
                epistemicClipIDs.insert(node.id)
            }

            if (node.role == .claim || node.role == .decision) && supersedingLinks.isEmpty {
                let hasSupport = incoming.contains { $0.kind == .supports && !$0.isDangling }
                let hasDerivation = outgoing.contains { $0.kind == .derivesFrom && !$0.isDangling }
                if !hasSupport && !hasDerivation {
                    tensions.append(
                        KnowledgeTension(
                            id: "unsupported_claim:\(node.id)",
                            kind: .unsupportedClaim,
                            severity: .medium,
                            primaryClipID: node.id,
                            primaryTitle: node.title
                        )
                    )
                    epistemicClipIDs.insert(node.id)
                }
            }
        }

        for node in nodes where node.status != .synthesized {
            guard !epistemicClipIDs.contains(node.id) else { continue }
            let hasAnyLink = !(outgoingByID[node.id]?.isEmpty ?? true) || !(incomingByID[node.id]?.isEmpty ?? true)
            guard !hasAnyLink, node.noteCount == 0 else { continue }
            let age = now.timeIntervalSince(node.createdAt)
            if age >= expiringHotMinAgeSeconds && age <= expiringHotMaxAgeSeconds {
                tensions.append(
                    KnowledgeTension(
                        id: "expiring_hot:\(node.id)",
                        kind: .expiringHot,
                        severity: .low,
                        primaryClipID: node.id,
                        primaryTitle: node.title
                    )
                )
            }
        }

        let kindOrder = Dictionary(uniqueKeysWithValues: KnowledgeTensionKind.allCases.enumerated().map { ($1, $0) })
        tensions.sort { lhs, rhs in
            if lhs.severity != rhs.severity {
                return lhs.severity < rhs.severity
            }
            let lhsOrder = kindOrder[lhs.kind] ?? Int.max
            let rhsOrder = kindOrder[rhs.kind] ?? Int.max
            if lhsOrder != rhsOrder {
                return lhsOrder < rhsOrder
            }
            return lhs.primaryClipID < rhs.primaryClipID
        }

        return KnowledgeGraphAnalysis(
            outgoingByID: outgoingByID,
            incomingByID: incomingByID,
            tensions: tensions
        )
    }
}
