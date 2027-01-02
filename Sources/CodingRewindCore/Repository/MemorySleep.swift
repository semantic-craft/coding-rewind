// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

public struct MemorySleepConfig: Codable, Equatable, Sendable {
    public var olderThanHours: Double
    public var similarityThreshold: Double
    public var maxClusterSize: Int
    public var sourceFilter: String?
    public var includeArchived: Bool

    public init(
        olderThanHours: Double = 72,
        similarityThreshold: Double = 0.85,
        maxClusterSize: Int = MemorySleepEngine.defaultMaxClusterSize,
        sourceFilter: String? = nil,
        includeArchived: Bool = false
    ) {
        self.olderThanHours = olderThanHours
        self.similarityThreshold = similarityThreshold
        self.maxClusterSize = maxClusterSize
        self.sourceFilter = sourceFilter
        self.includeArchived = includeArchived
    }

    public func validate() throws {
        guard olderThanHours.isFinite, olderThanHours >= 0 else {
            throw RewindError.invalidMetadataUpdate("olderThanHours must be a finite number >= 0.")
        }
        guard similarityThreshold.isFinite, similarityThreshold >= 0.50, similarityThreshold <= 1.0 else {
            throw RewindError.invalidMetadataUpdate("similarityThreshold must be between 0.50 and 1.0.")
        }
        guard maxClusterSize >= 2, maxClusterSize <= MemorySleepEngine.defaultMaxClusterSize else {
            throw RewindError.invalidMetadataUpdate(
                "maxClusterSize must be between 2 and \(MemorySleepEngine.defaultMaxClusterSize)."
            )
        }
    }
}

public struct MemorySleepInput: Codable, Equatable, Sendable {
    public let id: String
    public let memoName: String
    public let title: String?
    public let sourcePlatform: String
    public let sourceURL: String?
    public let verbatimText: String
    public let createdAt: Date
    public let noteCount: Int
    public let hasMetadata: Bool
    public let state: String?
    public let isPlace: Bool

    public init(
        id: String,
        memoName: String,
        title: String? = nil,
        sourcePlatform: String,
        sourceURL: String? = nil,
        verbatimText: String,
        createdAt: Date,
        noteCount: Int = 0,
        hasMetadata: Bool = false,
        state: String? = nil,
        isPlace: Bool = false
    ) {
        self.id = id
        self.memoName = memoName
        self.title = title
        self.sourcePlatform = sourcePlatform
        self.sourceURL = sourceURL
        self.verbatimText = verbatimText
        self.createdAt = createdAt
        self.noteCount = noteCount
        self.hasMetadata = hasMetadata
        self.state = state
        self.isPlace = isPlace
    }
}

public enum MemorySleepMatchLayer: String, Codable, Equatable, Sendable {
    case exactNormalized
    case cosineApproximate
}

public struct MemorySleepCandidate: Codable, Equatable, Sendable {
    public let id: String
    public let memoName: String
    public let title: String?
    public let sourcePlatform: String
    public let sourceURL: String?
    public let createdAt: Date
    public let noteCount: Int
    public let hasMetadata: Bool
    public let state: String?
    public let similarity: Double

    public init(
        id: String,
        memoName: String,
        title: String? = nil,
        sourcePlatform: String,
        sourceURL: String? = nil,
        createdAt: Date,
        noteCount: Int = 0,
        hasMetadata: Bool = false,
        state: String? = nil,
        similarity: Double = 1.0
    ) {
        self.id = id
        self.memoName = memoName
        self.title = title
        self.sourcePlatform = sourcePlatform
        self.sourceURL = sourceURL
        self.createdAt = createdAt
        self.noteCount = noteCount
        self.hasMetadata = hasMetadata
        self.state = state
        self.similarity = similarity
    }

    init(input: MemorySleepInput, similarity: Double = 1.0, noteCountOverride: Int? = nil) {
        self.init(
            id: input.id,
            memoName: input.memoName,
            title: input.title,
            sourcePlatform: input.sourcePlatform,
            sourceURL: input.sourceURL,
            createdAt: input.createdAt,
            noteCount: noteCountOverride ?? input.noteCount,
            hasMetadata: input.hasMetadata,
            state: input.state,
            similarity: similarity
        )
    }

    func with(noteCount: Int, similarity: Double) -> MemorySleepCandidate {
        MemorySleepCandidate(
            id: id,
            memoName: memoName,
            title: title,
            sourcePlatform: sourcePlatform,
            sourceURL: sourceURL,
            createdAt: createdAt,
            noteCount: noteCount,
            hasMetadata: hasMetadata,
            state: state,
            similarity: similarity
        )
    }
}

public struct MemorySleepCluster: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let layer: MemorySleepMatchLayer
    public let fingerprint: String?
    public let anchor: MemorySleepCandidate
    public let duplicates: [MemorySleepCandidate]
    public let memberCount: Int
    public let hubCapped: Bool
    public let maxSimilarity: Double
    public let minSimilarity: Double

    public init(
        id: String,
        layer: MemorySleepMatchLayer,
        fingerprint: String? = nil,
        anchor: MemorySleepCandidate,
        duplicates: [MemorySleepCandidate],
        memberCount: Int,
        hubCapped: Bool,
        maxSimilarity: Double,
        minSimilarity: Double
    ) {
        self.id = id
        self.layer = layer
        self.fingerprint = fingerprint
        self.anchor = anchor
        self.duplicates = duplicates
        self.memberCount = memberCount
        self.hubCapped = hubCapped
        self.maxSimilarity = maxSimilarity
        self.minSimilarity = minSimilarity
    }
}

public struct MemorySleepSummary: Codable, Equatable, Sendable {
    public let scannedTotal: Int
    public let eligibleCount: Int
    public let exactClusterCount: Int
    public let approxClusterCount: Int
    public let duplicateCandidateCount: Int
    public let hubCappedClusterCount: Int
    public let disabled: Bool
    public let pruningUsed: Bool
    public let elapsedMs: Double

    public init(
        scannedTotal: Int,
        eligibleCount: Int,
        exactClusterCount: Int,
        approxClusterCount: Int,
        duplicateCandidateCount: Int,
        hubCappedClusterCount: Int,
        disabled: Bool,
        pruningUsed: Bool,
        elapsedMs: Double
    ) {
        self.scannedTotal = scannedTotal
        self.eligibleCount = eligibleCount
        self.exactClusterCount = exactClusterCount
        self.approxClusterCount = approxClusterCount
        self.duplicateCandidateCount = duplicateCandidateCount
        self.hubCappedClusterCount = hubCappedClusterCount
        self.disabled = disabled
        self.pruningUsed = pruningUsed
        self.elapsedMs = elapsedMs
    }
}

public struct MemorySleepReport: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let olderThanHours: Double
    public let similarityThreshold: Double
    public let maxClusterSize: Int
    public let summary: MemorySleepSummary
    public let clusters: [MemorySleepCluster]
    public let dataTrust: String?
    public let readOnly: Bool

    public init(
        generatedAt: Date,
        olderThanHours: Double,
        similarityThreshold: Double,
        maxClusterSize: Int,
        summary: MemorySleepSummary,
        clusters: [MemorySleepCluster],
        dataTrust: String? = nil,
        readOnly: Bool = true
    ) {
        self.generatedAt = generatedAt
        self.olderThanHours = olderThanHours
        self.similarityThreshold = similarityThreshold
        self.maxClusterSize = maxClusterSize
        self.summary = summary
        self.clusters = clusters
        self.dataTrust = dataTrust
        self.readOnly = readOnly
    }
}

public struct MemorySleepItemFailure: Codable, Equatable, Sendable {
    public let memoName: String
    public let reason: String

    public init(memoName: String, reason: String) {
        self.memoName = memoName
        self.reason = reason
    }
}

public struct MemorySleepApplyResult: Codable, Equatable, Sendable {
    public let batchID: String?
    public let archivedMemoNames: [String]
    public let failed: [MemorySleepItemFailure]
    public let report: MemorySleepReport

    public init(
        batchID: String?,
        archivedMemoNames: [String],
        failed: [MemorySleepItemFailure],
        report: MemorySleepReport
    ) {
        self.batchID = batchID
        self.archivedMemoNames = archivedMemoNames
        self.failed = failed
        self.report = report
    }
}

public struct MemorySleepUndoResult: Codable, Equatable, Sendable {
    public let batchID: String
    public let restoredMemoNames: [String]
    public let alreadyRestored: Bool
    public let failed: [MemorySleepItemFailure]

    public init(
        batchID: String,
        restoredMemoNames: [String],
        alreadyRestored: Bool,
        failed: [MemorySleepItemFailure]
    ) {
        self.batchID = batchID
        self.restoredMemoNames = restoredMemoNames
        self.alreadyRestored = alreadyRestored
        self.failed = failed
    }
}

public enum MemorySleepEngine {
    public static let disableTriageEnvironmentKey = "CODING_REWIND_NO_SLEEP_TRIAGE"
    public static let disablePruneEnvironmentKey = "CODING_REWIND_NO_SLEEP_PRUNE"
    public static let disableFastpathEnvironmentKey = "CODING_REWIND_NO_SLEEP_FASTPATH"
    public static let defaultMaxClusterSize = 50

    private static let dotEpsilon: Double = 1e-12

    private static let trackingQueryParams: Set<String> = [
        "s", "t", "fbclid", "gclid", "ref", "ref_src", "ref_url",
        "si", "igsh", "feature", "spm", "mc_cid", "mc_eid",
        "yclid", "mkt_tok", "_hsenc", "_hsmi"
    ]

    private static let embeddedURLRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"https?://[^\s<>"'`\]\)\uff09\u3002\uff0c\uff1b\uff1a\u3001]+"#,
            options: [.caseInsensitive]
        )
    }()

    public static func isTriageEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let value = environment[disableTriageEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value != "1"
    }

    public static func isPruningEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let value = environment[disablePruneEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value != "1"
    }

    public static func isFastpathEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[disableFastpathEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) != "1"
    }

    public static func normalizeURLStrippingTracking(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), !scheme.isEmpty,
              let host = components.host?.lowercased(), !host.isEmpty else {
            return trimmed.lowercased()
        }
        components.scheme = scheme
        components.host = host
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }

        var path = components.percentEncodedPath
        if path.count > 1 {
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
            components.percentEncodedPath = path
        }

        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { !isTrackingQueryParam($0.name) }
            if filtered.isEmpty {
                components.queryItems = nil
            } else {
                components.queryItems = filtered.sorted { lhs, rhs in
                    let leftLower = lhs.name.lowercased()
                    let rightLower = rhs.name.lowercased()
                    if leftLower != rightLower { return leftLower < rightLower }
                    if lhs.name != rhs.name { return lhs.name < rhs.name }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            }
        }

        if let fragment = components.fragment, fragment.isEmpty {
            components.fragment = nil
        }
        return components.string ?? trimmed.lowercased()
    }

    public static func normalizeTextForFingerprint(_ raw: String) -> String {
        let nfc = raw.precomposedStringWithCanonicalMapping
        return fingerprintBody(replaceEmbeddedURLs(in: nfc))
    }

    private static func cleanText(_ text: String) -> String {
        let nfc = text.utf8.allSatisfy { $0 < 0x80 } ? text : text.precomposedStringWithCanonicalMapping
        return replaceEmbeddedURLs(in: nfc, preflight: true)
    }

    private static func fingerprintBody(_ stripped: String) -> String {
        stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    public static func analyze(
        inputs: [MemorySleepInput],
        config: MemorySleepConfig = MemorySleepConfig(),
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> MemorySleepReport {
        try config.validate()
        let start = ContinuousClock.now

        guard isTriageEnabled(environment: environment) else {
            return disabledReport(
                config: config,
                scannedTotal: inputs.count,
                now: now,
                elapsedMs: elapsedMilliseconds(since: start)
            )
        }

        let usePruning = isPruningEnabled(environment: environment)
        let eligible = filterEligible(inputs: inputs, config: config, now: now)

        // Layer 1: O(N) exact normalized body / bare URL fingerprint grouping.
        let fast = isFastpathEnabled(environment: environment)
        let prepared = fast ? mapDocuments(count: eligible.count) { idx in
            let item = eligible[idx]
            let cleaned = cleanText(item.verbatimText)
            return (cleaned: cleaned, key: exactFingerprint(for: item, normalizedBody: fingerprintBody(cleaned), fast: true))
        } : nil
        var bucketsByFingerprint: [String: [Int]] = [:]
        for idx in eligible.indices {
            let key: String?
            if let prepared {
                key = prepared[idx].key
            } else {
                let item = eligible[idx]
                key = exactFingerprint(for: item, normalizedBody: normalizeTextForFingerprint(item.verbatimText), fast: false)
            }
            if let key {
                bucketsByFingerprint[key, default: []].append(idx)
            }
        }

        var exactClusters: [MemorySleepCluster] = []
        var exactMatched = [Bool](repeating: false, count: eligible.count)

        for key in bucketsByFingerprint.keys.sorted() {
            guard let memberIndices = bucketsByFingerprint[key], memberIndices.count >= 2 else { continue }
            for idx in memberIndices {
                exactMatched[idx] = true
            }
            let sortedMembers = memberIndices.sorted { lhs, rhs in
                isBetterAnchor(eligible[lhs], than: eligible[rhs])
            }
            let hubCapped = sortedMembers.count > config.maxClusterSize
            if !hubCapped {
                let anchor = MemorySleepCandidate(input: eligible[sortedMembers[0]], similarity: 1.0)
                let duplicates = sortedMembers.dropFirst().map {
                    MemorySleepCandidate(input: eligible[$0], similarity: 1.0)
                }
                exactClusters.append(
                    MemorySleepCluster(
                        id: "exact-\(anchor.id)",
                        layer: .exactNormalized,
                        fingerprint: key,
                        anchor: anchor,
                        duplicates: duplicates,
                        memberCount: sortedMembers.count,
                        hubCapped: false,
                        maxSimilarity: 1.0,
                        minSimilarity: 1.0
                    )
                )
            } else {
                var offset = 0
                while offset < sortedMembers.count {
                    let end = min(offset + config.maxClusterSize, sortedMembers.count)
                    let chunk = Array(sortedMembers[offset..<end])
                    offset = end
                    guard chunk.count >= 2 else { continue }
                    let anchor = MemorySleepCandidate(input: eligible[chunk[0]], similarity: 1.0)
                    let duplicates = chunk.dropFirst().map {
                        MemorySleepCandidate(input: eligible[$0], similarity: 1.0)
                    }
                    exactClusters.append(
                        MemorySleepCluster(
                            id: "exact-\(anchor.id)",
                            layer: .exactNormalized,
                            fingerprint: key,
                            anchor: anchor,
                            duplicates: duplicates,
                            memberCount: chunk.count,
                            hubCapped: true,
                            maxSimilarity: 1.0,
                            minSimilarity: 1.0
                        )
                    )
                }
            }
        }

        // Layer 2: Unmatched singletons only -> bilingual TF cosine + bounded union-find.
        let singletonIndices = eligible.indices.filter { !exactMatched[$0] }
        let approxClusters = clusterApproximately(
            items: singletonIndices.map { eligible[$0] },
            cleaned: prepared.map { docs in singletonIndices.map { docs[$0].cleaned } },
            threshold: config.similarityThreshold,
            maxClusterSize: config.maxClusterSize,
            usePruning: usePruning
        )

        let clusters = (exactClusters + approxClusters).sorted { lhs, rhs in
            if lhs.layer != rhs.layer {
                return lhs.layer == .exactNormalized
            }
            if lhs.memberCount != rhs.memberCount {
                return lhs.memberCount > rhs.memberCount
            }
            if lhs.anchor.createdAt != rhs.anchor.createdAt {
                return lhs.anchor.createdAt < rhs.anchor.createdAt
            }
            return lhs.anchor.id < rhs.anchor.id
        }

        let summary = MemorySleepSummary(
            scannedTotal: inputs.count,
            eligibleCount: eligible.count,
            exactClusterCount: exactClusters.count,
            approxClusterCount: approxClusters.count,
            duplicateCandidateCount: clusters.reduce(0) { $0 + $1.duplicates.count },
            hubCappedClusterCount: clusters.filter(\.hubCapped).count,
            disabled: false,
            pruningUsed: usePruning,
            elapsedMs: elapsedMilliseconds(since: start)
        )

        return MemorySleepReport(
            generatedAt: now,
            olderThanHours: config.olderThanHours,
            similarityThreshold: config.similarityThreshold,
            maxClusterSize: config.maxClusterSize,
            summary: summary,
            clusters: clusters,
            dataTrust: nil,
            readOnly: true
        )
    }

    static func disabledReport(
        config: MemorySleepConfig,
        scannedTotal: Int,
        now: Date,
        elapsedMs: Double = 0
    ) -> MemorySleepReport {
        MemorySleepReport(
            generatedAt: now,
            olderThanHours: config.olderThanHours,
            similarityThreshold: config.similarityThreshold,
            maxClusterSize: config.maxClusterSize,
            summary: MemorySleepSummary(
                scannedTotal: scannedTotal,
                eligibleCount: 0,
                exactClusterCount: 0,
                approxClusterCount: 0,
                duplicateCandidateCount: 0,
                hubCappedClusterCount: 0,
                disabled: true,
                pruningUsed: false,
                elapsedMs: elapsedMs
            ),
            clusters: [],
            dataTrust: nil,
            readOnly: true
        )
    }

    package static func matchedEdgesForTesting(
        inputs: [MemorySleepInput],
        threshold: Double,
        usePruning: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [(Int, Int, Double)] {
        let prune = usePruning && isPruningEnabled(environment: environment)
        let fast = isFastpathEnabled(environment: environment)
        let rawEdges = matchedEdges(
            items: inputs, cleaned: nil, threshold: threshold, usePruning: prune, fast: fast
        )
        return rawEdges
            .map { edge in
                if edge.0 <= edge.1 {
                    return edge
                }
                return (edge.1, edge.0, edge.2)
            }
            .sorted { lhs, rhs in
                if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
                return lhs.1 < rhs.1
            }
    }

    package static func reElectAnchors(
        in report: MemorySleepReport,
        noteCountsByID: [String: Int]
    ) -> MemorySleepReport {
        guard !noteCountsByID.isEmpty else { return report }
        let updatedClusters = report.clusters.map { cluster -> MemorySleepCluster in
            let allCandidates = ([cluster.anchor] + cluster.duplicates).map { candidate in
                if let updatedCount = noteCountsByID[candidate.id] {
                    return candidate.with(noteCount: updatedCount, similarity: candidate.similarity)
                }
                return candidate
            }
            let sorted = allCandidates.sorted { lhs, rhs in
                isBetterAnchor(lhs, than: rhs)
            }
            let newAnchor = sorted[0]
            guard newAnchor.id != cluster.anchor.id else {
                return MemorySleepCluster(
                    id: cluster.id,
                    layer: cluster.layer,
                    fingerprint: cluster.fingerprint,
                    anchor: newAnchor,
                    duplicates: Array(sorted.dropFirst()),
                    memberCount: cluster.memberCount,
                    hubCapped: cluster.hubCapped,
                    maxSimilarity: cluster.maxSimilarity,
                    minSimilarity: cluster.minSimilarity
                )
            }
            let oldAnchorID = cluster.anchor.id
            let demotedSimilarity = cluster.layer == .exactNormalized ? 1.0 : cluster.minSimilarity
            let newDuplicates = sorted.dropFirst().map { candidate in
                candidate.id == oldAnchorID
                    ? candidate.with(noteCount: candidate.noteCount, similarity: demotedSimilarity)
                    : candidate
            }
            let prefix = cluster.layer == .exactNormalized ? "exact" : "approx"
            return MemorySleepCluster(
                id: "\(prefix)-\(newAnchor.id)",
                layer: cluster.layer,
                fingerprint: cluster.fingerprint,
                anchor: newAnchor.with(noteCount: newAnchor.noteCount, similarity: 1.0),
                duplicates: newDuplicates,
                memberCount: cluster.memberCount,
                hubCapped: cluster.hubCapped,
                maxSimilarity: cluster.maxSimilarity,
                minSimilarity: cluster.minSimilarity
            )
        }
        return MemorySleepReport(
            generatedAt: report.generatedAt,
            olderThanHours: report.olderThanHours,
            similarityThreshold: report.similarityThreshold,
            maxClusterSize: report.maxClusterSize,
            summary: report.summary,
            clusters: updatedClusters,
            dataTrust: report.dataTrust,
            readOnly: report.readOnly
        )
    }

    private static func isTrackingQueryParam(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("utm_") || trackingQueryParams.contains(lower)
    }

    private static func containsHTTP(_ text: String) -> Bool {
        var matched = 0
        for byte in text.utf8 {
            switch (matched, byte) {
            case (_, 72), (_, 104): matched = 1 // H
            case (1...2, 84), (1...2, 116): matched += 1 // T
            case (3, 80), (3, 112): matched = 4 // P
            case (4, 83), (4, 115): matched = 5 // S
            // ICU case-insensitive matching also folds U+017F (long s) to s.
            case (4, 0xC5): matched = 8
            case (8, 0xBF): matched = 5
            case (4...5, 58): matched = 6
            case (6, 47): matched = 7
            case (7, 47): return true
            default: matched = 0
            }
        }
        return false
    }

    private static func replaceEmbeddedURLs(in text: String, preflight: Bool = false) -> String {
        if preflight && !containsHTTP(text) { return text }
        let nsString = text as NSString
        let matches = embeddedURLRegex.matches(in: text, range: NSRange(location: 0, length: nsString.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        result.reserveCapacity(text.count)
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location > cursor {
                result += nsString.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            let rawMatch = nsString.substring(with: range)
            var core = rawMatch
            var trailing = ""
            while let last = core.last, ".,;:!?".contains(last) {
                trailing.insert(core.removeLast(), at: trailing.startIndex)
            }
            result += normalizeURLStrippingTracking(core)
            result += trailing
            cursor = range.location + range.length
        }
        if cursor < nsString.length {
            result += nsString.substring(from: cursor)
        }
        return result
    }

    private static func filterEligible(
        inputs: [MemorySleepInput],
        config: MemorySleepConfig,
        now: Date
    ) -> [MemorySleepInput] {
        let minAgeSeconds = config.olderThanHours * 3600.0
        let normalizedFilter = config.sourceFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return inputs.filter { item in
            guard !item.isPlace else { return false }
            if !config.includeArchived && item.state?.uppercased() == "ARCHIVED" {
                return false
            }
            if config.olderThanHours > 0 {
                let age = now.timeIntervalSince(item.createdAt)
                guard age >= minAgeSeconds else { return false }
            }
            if !normalizedFilter.isEmpty && item.sourcePlatform.lowercased() != normalizedFilter {
                return false
            }
            return true
        }
    }

    private static func exactFingerprint(for input: MemorySleepInput, normalizedBody: String, fast: Bool) -> String? {
        let normalizedURL = input.sourceURL
            .map(normalizeURLStrippingTracking)
            .flatMap { $0.isEmpty ? nil : $0 }

        if let normalizedURL, normalizedBody.isEmpty || normalizedBody == normalizedURL.lowercased() {
            return "url:\(sha256Hex(normalizedURL, fast: fast))"
        }
        if !normalizedBody.isEmpty {
            return "body:\(sha256Hex(normalizedBody, fast: fast))"
        }
        return nil
    }

    private static func sha256Hex(_ text: String, fast: Bool) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        if !fast { return digest.map { String(format: "%02x", $0) }.joined() }
        let hex: StaticString = "0123456789abcdef"
        return String(unsafeUninitializedCapacity: 64) { bytes in
            for (i, byte) in digest.enumerated() {
                bytes[2 * i] = hex.utf8Start[Int(byte >> 4)]
                bytes[2 * i + 1] = hex.utf8Start[Int(byte & 15)]
            }
            return 64
        }
    }

    private static func isBetterAnchor(_ lhs: MemorySleepInput, than rhs: MemorySleepInput) -> Bool {
        if lhs.noteCount != rhs.noteCount { return lhs.noteCount > rhs.noteCount }
        if lhs.hasMetadata != rhs.hasMetadata { return lhs.hasMetadata && !rhs.hasMetadata }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id < rhs.id
    }

    private static func isBetterAnchor(_ lhs: MemorySleepCandidate, than rhs: MemorySleepCandidate) -> Bool {
        if lhs.noteCount != rhs.noteCount { return lhs.noteCount > rhs.noteCount }
        if lhs.hasMetadata != rhs.hasMetadata { return lhs.hasMetadata && !rhs.hasMetadata }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id < rhs.id
    }

    // concurrentPerform joins before the buffer escapes. Each iteration initializes
    // exactly one distinct slot and no worker reads another worker's result.
    private struct OutputSlots<Element: Sendable>: @unchecked Sendable {
        let base: UnsafeMutablePointer<Element>
    }

    private static func parallelMap<T: Sendable>(
        count: Int, _ transform: @Sendable (Int) -> T
    ) -> [T] {
        Array(unsafeUninitializedCapacity: count) { buffer, initialized in
            guard let base = buffer.baseAddress else { return }
            let slots = OutputSlots(base: base)
            DispatchQueue.concurrentPerform(iterations: count) { i in
                slots.base.advanced(by: i).initialize(to: transform(i))
            }
            initialized = count
        }
    }

    private static func mapDocuments<T: Sendable>(
        count: Int, _ transform: @Sendable (Int) -> T
    ) -> [T] {
        count < 128 ? (0..<count).map(transform) : parallelMap(count: count, transform)
    }

    private enum TermKey: Hashable, Sendable {
        case cjk(UInt64)
        case asciiInline(UInt64, UInt8)
        case asciiLong(String)
    }

    private typealias TermCount = (key: TermKey, count: Int)

    private static func orderedTerms(_ text: String) -> [TermCount] {
        var positions: [TermKey: Int] = [:]
        var terms: [TermCount] = []
        var ascii: [UInt8] = []
        var cjk: [UInt64] = []

        func record(_ key: TermKey) {
            let index = positions[key, default: terms.count]
            if index == terms.count {
                positions[key] = index
                terms.append((key, 1))
            } else {
                terms[index].count += 1
            }
        }

        func flushASCII() {
            if ascii.count > 8 {
                record(.asciiLong(String(decoding: ascii, as: UTF8.self)))
            } else if ascii.count >= 2 {
                var packed: UInt64 = 0
                for byte in ascii { packed = (packed << 8) | UInt64(byte) }
                record(.asciiInline(packed, UInt8(ascii.count)))
            }
            ascii.removeAll(keepingCapacity: true)
        }

        func flushCJK() {
            if cjk.count == 1 {
                record(.cjk(cjk[0]))
            } else {
                // Emit all bigrams before trigrams, as in tokenizeTermCounts.
                for i in 1..<cjk.count {
                    record(.cjk(cjk[i - 1] | (cjk[i] << 21)))
                }
                for i in 2..<cjk.count {
                    record(.cjk(cjk[i - 2] | (cjk[i - 1] << 21) | (cjk[i] << 42)))
                }
            }
            cjk.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            let v = scalar.value
            switch v {
            case 48...57, 65...90, 97...122:
                if !cjk.isEmpty { flushCJK() }
                ascii.append(UInt8(v >= 65 && v <= 90 ? v + 32 : v))
            default:
                if !ascii.isEmpty { flushASCII() }
                if isCJKScalar(v) {
                    cjk.append(UInt64(v))
                } else if !cjk.isEmpty {
                    flushCJK()
                }
            }
        }
        if !ascii.isEmpty { flushASCII() }
        if !cjk.isEmpty { flushCJK() }
        return terms
    }

    private struct CSR {
        let docOffsets: [Int32]
        let dims: [Int32]
        let weights: [Double]
        let suffixNorm: [Double]
        let dimensionCount: Int
    }

    private static func buildCSR(_ documents: [[TermCount]]) -> CSR? {
        let total = documents.reduce(0) { $0 + $1.count }
        // Fall back to the Int-based sparse path if offsets cannot fit.
        guard total <= Int32.max, documents.count <= Int32.max else { return nil }
        var vocabulary: [TermKey: Int] = [:]
        var rawDocFreq: [Int] = []
        var rawIDs: [Int] = []
        rawIDs.reserveCapacity(total)
        // First occurrence order breaks DF ties and therefore fixes dot-product order.
        for terms in documents {
            for term in terms {
                let id: Int
                if let existing = vocabulary[term.key] {
                    id = existing
                } else {
                    id = rawDocFreq.count
                    vocabulary[term.key] = id
                    rawDocFreq.append(0)
                }
                rawDocFreq[id] += 1
                rawIDs.append(id)
            }
        }
        let ordered = rawDocFreq.indices.sorted { lhs, rhs in
            if rawDocFreq[lhs] != rawDocFreq[rhs] { return rawDocFreq[lhs] < rawDocFreq[rhs] }
            return lhs < rhs
        }
        var remap = [Int32](repeating: 0, count: ordered.count)
        for (dim, id) in ordered.enumerated() { remap[id] = Int32(dim) }

        var docOffsets: [Int32] = [0]
        var dims: [Int32] = []
        var weights: [Double] = []
        var suffixNorm: [Double] = []
        dims.reserveCapacity(total)
        weights.reserveCapacity(total)
        suffixNorm.reserveCapacity(total)
        var entries: [(dim: Int32, weight: Double)] = []
        var cursor = 0
        for terms in documents {
            entries.removeAll(keepingCapacity: true)
            var normSq = 0.0
            for term in terms {
                let id = rawIDs[cursor]
                cursor += 1
                let w = Double(term.count)
                normSq += w * w
                // A private term affects the denominator but can never match.
                if rawDocFreq[id] >= 2 { entries.append((remap[id], w)) }
            }
            if !entries.isEmpty {
                let invNorm = 1.0 / normSq.squareRoot()
                entries.sort { $0.dim < $1.dim }
                let start = dims.count
                for entry in entries {
                    dims.append(entry.dim)
                    weights.append(entry.weight * invNorm)
                    suffixNorm.append(0)
                }
                var sq = 0.0
                for t in (start..<dims.count).reversed() {
                    sq += weights[t] * weights[t]
                    suffixNorm[t] = sq.squareRoot()
                }
            }
            docOffsets.append(Int32(dims.count))
        }
        return CSR(docOffsets: docOffsets, dims: dims, weights: weights, suffixNorm: suffixNorm,
                   dimensionCount: ordered.count)
    }

    private struct InvertedIndex {
        let offsets: [Int32]
        let docs: [Int32]

        init(matrix: CSR, bound: Double) {
            let n = matrix.docOffsets.count - 1
            var offsets = [Int32](repeating: 0, count: matrix.dimensionCount + 1)
            var prefixEnds = [Int32](repeating: 0, count: n)
            for i in 0..<n {
                var t = Int(matrix.docOffsets[i])
                let end = Int(matrix.docOffsets[i + 1])
                while t < end {
                    offsets[Int(matrix.dims[t]) + 1] += 1
                    t += 1
                    if t == end || matrix.suffixNorm[t] < bound { break }
                }
                prefixEnds[i] = Int32(t)
            }
            for d in 0..<matrix.dimensionCount { offsets[d + 1] += offsets[d] }
            var next = offsets
            var docs = [Int32](repeating: 0, count: Int(offsets[matrix.dimensionCount]))
            for i in 0..<n {
                for t in Int(matrix.docOffsets[i])..<Int(prefixEnds[i]) {
                    let dim = Int(matrix.dims[t])
                    docs[Int(next[dim])] = Int32(i)
                    next[dim] += 1
                }
            }
            self.offsets = offsets
            self.docs = docs
        }
    }

    private static func findPairsPruned(matrix: CSR, threshold: Double) -> [(Int, Int, Double)] {
        let n = matrix.docOffsets.count - 1
        guard n >= 2, !matrix.dims.isEmpty else { return [] }
        let bound = max(0.0, threshold - dotEpsilon)
        let index = InvertedIndex(matrix: matrix, bound: bound)
        let workers = n < 128 ? 1 : min(n, ProcessInfo.processInfo.activeProcessorCount)

        @Sendable func probe(_ worker: Int) -> [(Int, Int, Double)] {
            var seenEpoch = [Int](repeating: -1, count: n)
            var edges: [(Int, Int, Double)] = []
            for j in stride(from: worker, to: n, by: workers) {
                let start = Int(matrix.docOffsets[j])
                let end = Int(matrix.docOffsets[j + 1])
                // Only the indexed document is prefix-limited. Query every shared dimension.
                for t in start..<end {
                    let dim = Int(matrix.dims[t])
                    for p in Int(index.offsets[dim])..<Int(index.offsets[dim + 1]) {
                        let i = Int(index.docs[p])
                        if i >= j { break }
                        if seenEpoch[i] == j { continue }
                        seenEpoch[i] = j
                        let dot = cosineDotPruned(matrix, i, start, end, bound)
                        if dot >= threshold { edges.append((i, j, dot)) }
                    }
                }
            }
            return edges
        }

        // Both callers sort the merged edges before consuming them.
        if workers == 1 { return probe(0) }
        return parallelMap(count: workers, probe).flatMap { $0 }
    }

    private static func cosineDotPruned(
        _ matrix: CSR, _ i: Int, _ start: Int, _ end: Int, _ bound: Double
    ) -> Double {
        var a = Int(matrix.docOffsets[i])
        let aEnd = Int(matrix.docOffsets[i + 1])
        var b = start
        var dot = 0.0
        while a < aEnd && b < end {
            if dot + matrix.suffixNorm[a] * matrix.suffixNorm[b] < bound { break }
            let da = matrix.dims[a]
            let db = matrix.dims[b]
            if da == db {
                dot += matrix.weights[a] * matrix.weights[b]
                a += 1
                b += 1
            } else if da < db {
                a += 1
            } else {
                b += 1
            }
        }
        return dot
    }

    private struct SparseVector {
        var entries: [(dim: Int, weight: Double)]
        var suffixNormSq: [Double]
        var suffixNorm: [Double]

        static let empty = SparseVector(entries: [], suffixNormSq: [0.0], suffixNorm: [0.0])
    }

    private struct SparseTFMatrix {
        let vectors: [SparseVector]
        let docFreq: [Int]
    }

    private static func buildSparseTFMatrix(for inputs: [MemorySleepInput]) -> SparseTFMatrix {
        let docCount = inputs.count
        guard docCount > 0 else {
            return SparseTFMatrix(vectors: [], docFreq: [])
        }

        var termToRawID: [String: Int] = [:]
        var rawDocFreq: [Int] = []
        var docTermCounts: [[(rawID: Int, count: Int)]] = []
        docTermCounts.reserveCapacity(docCount)

        for item in inputs {
            let counts = tokenizeTermCounts(item.verbatimText, termToRawID: &termToRawID, rawDocFreq: &rawDocFreq)
            docTermCounts.append(counts)
        }

        let vocabSize = rawDocFreq.count
        guard vocabSize > 0 else {
            return SparseTFMatrix(
                vectors: Array(repeating: .empty, count: docCount),
                docFreq: []
            )
        }

        // Order dimensions by ascending document frequency (rarest first).
        let orderedRawIDs = (0..<vocabSize).sorted { lhs, rhs in
            if rawDocFreq[lhs] != rawDocFreq[rhs] { return rawDocFreq[lhs] < rawDocFreq[rhs] }
            return lhs < rhs
        }
        var remap = [Int](repeating: 0, count: vocabSize)
        var sortedDocFreq = [Int](repeating: 0, count: vocabSize)
        for (newDim, oldID) in orderedRawIDs.enumerated() {
            remap[oldID] = newDim
            sortedDocFreq[newDim] = rawDocFreq[oldID]
        }

        var vectors: [SparseVector] = []
        vectors.reserveCapacity(docCount)
        for counts in docTermCounts {
            guard !counts.isEmpty else {
                vectors.append(.empty)
                continue
            }
            var entries: [(dim: Int, weight: Double)] = []
            entries.reserveCapacity(counts.count)
            var normSq = 0.0
            for (rawID, count) in counts {
                let w = Double(count)
                entries.append((dim: remap[rawID], weight: w))
                normSq += w * w
            }
            guard normSq > 0 else {
                vectors.append(.empty)
                continue
            }
            let invNorm = 1.0 / normSq.squareRoot()
            for idx in entries.indices {
                entries[idx].weight *= invNorm
            }
            entries.sort { $0.dim < $1.dim }

            var suffixNormSq = [Double](repeating: 0.0, count: entries.count + 1)
            var suffixNorm = [Double](repeating: 0.0, count: entries.count + 1)
            for idx in stride(from: entries.count - 1, through: 0, by: -1) {
                let w = entries[idx].weight
                let sq = suffixNormSq[idx + 1] + w * w
                suffixNormSq[idx] = sq
                suffixNorm[idx] = sq.squareRoot()
            }
            vectors.append(SparseVector(entries: entries, suffixNormSq: suffixNormSq, suffixNorm: suffixNorm))
        }

        return SparseTFMatrix(vectors: vectors, docFreq: sortedDocFreq)
    }

    private static func tokenizeTermCounts(
        _ rawText: String,
        termToRawID: inout [String: Int],
        rawDocFreq: inout [Int]
    ) -> [(rawID: Int, count: Int)] {
        let nfc = rawText.precomposedStringWithCanonicalMapping
        let cleaned = replaceEmbeddedURLs(in: nfc)
        guard !cleaned.isEmpty else { return [] }

        // Keep the reference norm independent of Dictionary's randomized iteration order.
        var firstSeen: [Int] = []
        var counts: [Int: Int] = [:]
        var asciiBuffer: [UInt8] = []
        var cjkBuffer: [Unicode.Scalar] = []

        func record(_ token: String) {
            let rawID: Int
            if let existing = termToRawID[token] {
                rawID = existing
            } else {
                rawID = rawDocFreq.count
                termToRawID[token] = rawID
                rawDocFreq.append(0)
            }
            if let prev = counts[rawID] {
                counts[rawID] = prev + 1
            } else {
                firstSeen.append(rawID)
                counts[rawID] = 1
                rawDocFreq[rawID] += 1
            }
        }

        func flushASCII() {
            guard !asciiBuffer.isEmpty else { return }
            if asciiBuffer.count >= 2 {
                record(String(decoding: asciiBuffer, as: UTF8.self))
            }
            asciiBuffer.removeAll(keepingCapacity: true)
        }

        func flushCJK() {
            let len = cjkBuffer.count
            guard len > 0 else { return }
            if len == 1 {
                var sv = String.UnicodeScalarView()
                sv.append(cjkBuffer[0])
                record(String(sv))
            } else {
                for i in 0...(len - 2) {
                    var sv = String.UnicodeScalarView()
                    sv.append(cjkBuffer[i])
                    sv.append(cjkBuffer[i + 1])
                    record(String(sv))
                }
                if len >= 3 {
                    for i in 0...(len - 3) {
                        var sv = String.UnicodeScalarView()
                        sv.append(cjkBuffer[i])
                        sv.append(cjkBuffer[i + 1])
                        sv.append(cjkBuffer[i + 2])
                        record(String(sv))
                    }
                }
            }
            cjkBuffer.removeAll(keepingCapacity: true)
        }

        for scalar in cleaned.unicodeScalars {
            let v = scalar.value
            if v >= 0x30 && v <= 0x39 {
                flushCJK()
                asciiBuffer.append(UInt8(v))
            } else if v >= 0x61 && v <= 0x7A {
                flushCJK()
                asciiBuffer.append(UInt8(v))
            } else if v >= 0x41 && v <= 0x5A {
                flushCJK()
                asciiBuffer.append(UInt8(v + 32))
            } else if isCJKScalar(v) {
                flushASCII()
                cjkBuffer.append(scalar)
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return firstSeen.map { ($0, counts[$0]!) }
    }

    private static func isCJKScalar(_ v: UInt32) -> Bool {
        (v >= 0x3040 && v <= 0x30FF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0xAC00 && v <= 0xD7AF)
            || (v >= 0xF900 && v <= 0xFAFF)
    }

    private static func findPairsPruned(matrix: SparseTFMatrix, threshold: Double) -> [(Int, Int, Double)] {
        let n = matrix.vectors.count
        guard n >= 2, !matrix.docFreq.isEmpty else { return [] }

        let bound = max(0.0, threshold - dotEpsilon)
        let boundSq = bound * bound
        var invertedList = [[Int]](repeating: [], count: matrix.docFreq.count)
        var seenEpoch = [Int](repeating: 0, count: n)
        var epoch = 0
        var edges: [(Int, Int, Double)] = []

        for j in 0..<n {
            let vj = matrix.vectors[j]
            guard !vj.entries.isEmpty else { continue }

            epoch &+= 1
            if epoch == 0 {
                for idx in 0..<n { seenEpoch[idx] = 0 }
                epoch = 1
            }

            for entry in vj.entries {
                let posting = invertedList[entry.dim]
                guard !posting.isEmpty else { continue }
                for i in posting where seenEpoch[i] != epoch {
                    seenEpoch[i] = epoch
                    let dot = cosineDotPruned(matrix.vectors[i], vj, threshold: threshold)
                    if dot >= threshold {
                        edges.append((i, j, dot))
                    }
                }
            }

            for t in 0..<vj.entries.count {
                let dim = vj.entries[t].dim
                if matrix.docFreq[dim] >= 2 {
                    invertedList[dim].append(j)
                }
                if vj.suffixNormSq[t + 1] < boundSq {
                    break
                }
            }
        }
        return edges
    }

    private static func findPairsNaive(matrix: SparseTFMatrix, threshold: Double) -> [(Int, Int, Double)] {
        let n = matrix.vectors.count
        guard n >= 2 else { return [] }
        var edges: [(Int, Int, Double)] = []
        for i in 0..<(n - 1) {
            let vi = matrix.vectors[i]
            guard !vi.entries.isEmpty else { continue }
            for j in (i + 1)..<n {
                let vj = matrix.vectors[j]
                guard !vj.entries.isEmpty else { continue }
                let dot = cosineDotFull(vi, vj)
                if dot >= threshold {
                    edges.append((i, j, dot))
                }
            }
        }
        return edges
    }

    private static func cosineDotPruned(_ a: SparseVector, _ b: SparseVector, threshold: Double) -> Double {
        let aEntries = a.entries
        let bEntries = b.entries
        let aCount = aEntries.count
        let bCount = bEntries.count
        let stopThreshold = threshold - dotEpsilon
        var ka = 0
        var kb = 0
        var dot = 0.0

        while ka < aCount && kb < bCount {
            if dot + a.suffixNorm[ka] * b.suffixNorm[kb] < stopThreshold {
                break
            }
            let da = aEntries[ka].dim
            let db = bEntries[kb].dim
            if da == db {
                dot += aEntries[ka].weight * bEntries[kb].weight
                ka += 1
                kb += 1
            } else if da < db {
                ka += 1
            } else {
                kb += 1
            }
        }
        return dot
    }

    private static func cosineDotFull(_ a: SparseVector, _ b: SparseVector) -> Double {
        let aEntries = a.entries
        let bEntries = b.entries
        let aCount = aEntries.count
        let bCount = bEntries.count
        var ka = 0
        var kb = 0
        var dot = 0.0

        while ka < aCount && kb < bCount {
            let da = aEntries[ka].dim
            let db = bEntries[kb].dim
            if da == db {
                dot += aEntries[ka].weight * bEntries[kb].weight
                ka += 1
                kb += 1
            } else if da < db {
                ka += 1
            } else {
                kb += 1
            }
        }
        return dot
    }

    private static func matchedEdges(
        items: [MemorySleepInput], cleaned: [String]?, threshold: Double, usePruning: Bool, fast: Bool
    ) -> [(Int, Int, Double)] {
        if fast && usePruning {
            let terms = mapDocuments(count: items.count) { i in
                orderedTerms(cleaned?[i] ?? cleanText(items[i].verbatimText))
            }
            if let matrix = buildCSR(terms) {
                return findPairsPruned(matrix: matrix, threshold: threshold)
            }
        }
        let matrix = buildSparseTFMatrix(for: items)
        return usePruning
            ? findPairsPruned(matrix: matrix, threshold: threshold)
            : findPairsNaive(matrix: matrix, threshold: threshold)
    }

    private static func clusterApproximately(
        items: [MemorySleepInput],
        cleaned: [String]?,
        threshold: Double,
        maxClusterSize: Int,
        usePruning: Bool
    ) -> [MemorySleepCluster] {
        let n = items.count
        guard n >= 2 else { return [] }

        let edges = matchedEdges(
            items: items, cleaned: cleaned, threshold: threshold, usePruning: usePruning, fast: cleaned != nil
        )
        guard !edges.isEmpty else { return [] }

        // Many edges can tie. Rank IDs once so that the same (minID, maxID)
        // comparison doesn't re-read strings for every comparison in the sort.
        var ranks: [Int] = []
        if cleaned != nil && usePruning && edges.count > n {
            ranks = Array(repeating: 0, count: n)
            let order = items.indices.sorted { items[$0].id < items[$1].id }
            for k in 1..<n {
                let prev = order[k - 1], next = order[k]
                ranks[next] = items[prev].id == items[next].id ? ranks[prev] : k
            }
        }
        let sortedEdges = edges.sorted { lhs, rhs in
            if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
            if !ranks.isEmpty {
                let a = ranks[lhs.0], b = ranks[lhs.1], c = ranks[rhs.0], d = ranks[rhs.1]
                if min(a, b) != min(c, d) { return min(a, b) < min(c, d) }
                return max(a, b) < max(c, d)
            }
            let lhsMin = min(items[lhs.0].id, items[lhs.1].id)
            let rhsMin = min(items[rhs.0].id, items[rhs.1].id)
            if lhsMin != rhsMin { return lhsMin < rhsMin }
            let lhsMax = max(items[lhs.0].id, items[lhs.1].id)
            let rhsMax = max(items[rhs.0].id, items[rhs.1].id)
            return lhsMax < rhsMax
        }

        var parent = Array(0..<n)
        var size = [Int](repeating: 1, count: n)
        var capped = [Bool](repeating: false, count: n)

        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root {
                root = parent[root]
            }
            var cur = x
            while parent[cur] != root {
                let next = parent[cur]
                parent[cur] = root
                cur = next
            }
            return root
        }

        for edge in sortedEdges {
            let ri = find(edge.0)
            let rj = find(edge.1)
            if ri == rj { continue }
            if size[ri] + size[rj] <= maxClusterSize {
                if size[ri] >= size[rj] {
                    parent[rj] = ri
                    size[ri] += size[rj]
                    capped[ri] = capped[ri] || capped[rj]
                } else {
                    parent[ri] = rj
                    size[rj] += size[ri]
                    capped[rj] = capped[ri] || capped[rj]
                }
            } else {
                capped[ri] = true
                capped[rj] = true
            }
        }

        var membersByRoot: [Int: [Int]] = [:]
        for idx in 0..<n {
            let root = find(idx)
            membersByRoot[root, default: []].append(idx)
        }

        var bestEdgeByMember = [Double](repeating: 0.0, count: n)
        var maxSimByRoot: [Int: Double] = [:]
        var minSimByRoot: [Int: Double] = [:]

        for edge in sortedEdges {
            let ri = find(edge.0)
            let rj = find(edge.1)
            guard ri == rj else { continue }
            let clampedSim = min(1.0, max(0.0, edge.2))
            if clampedSim > bestEdgeByMember[edge.0] { bestEdgeByMember[edge.0] = clampedSim }
            if clampedSim > bestEdgeByMember[edge.1] { bestEdgeByMember[edge.1] = clampedSim }
            if let currentMax = maxSimByRoot[ri] {
                if clampedSim > currentMax { maxSimByRoot[ri] = clampedSim }
            } else {
                maxSimByRoot[ri] = clampedSim
            }
            if let currentMin = minSimByRoot[ri] {
                if clampedSim < currentMin { minSimByRoot[ri] = clampedSim }
            } else {
                minSimByRoot[ri] = clampedSim
            }
        }

        var clusters: [MemorySleepCluster] = []
        for (root, members) in membersByRoot where members.count >= 2 {
            let sortedMembers = members.sorted { lhs, rhs in
                isBetterAnchor(items[lhs], than: items[rhs])
            }
            let anchor = MemorySleepCandidate(input: items[sortedMembers[0]], similarity: 1.0)
            let duplicates = sortedMembers.dropFirst().map { idx in
                MemorySleepCandidate(input: items[idx], similarity: bestEdgeByMember[idx])
            }
            let maxSim = maxSimByRoot[root] ?? threshold
            let minSim = minSimByRoot[root] ?? threshold
            clusters.append(
                MemorySleepCluster(
                    id: "approx-\(anchor.id)",
                    layer: .cosineApproximate,
                    fingerprint: nil,
                    anchor: anchor,
                    duplicates: duplicates,
                    memberCount: sortedMembers.count,
                    hubCapped: capped[root],
                    maxSimilarity: maxSim,
                    minSimilarity: minSim
                )
            )
        }
        return clusters
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: ContinuousClock.now)
        return Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
    }
}
