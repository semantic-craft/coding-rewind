// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

public enum CLIErrorCode: String, Codable, Equatable, Sendable {
    case invalidArguments = "invalid_arguments"
    case notFound = "not_found"
    case readOnlyDenied = "read_only_denied"
    case authError = "auth_error"
    case upstreamError = "upstream_error"
    case conflict = "conflict"
    case confirmationRequired = "confirmation_required"
    case internalError = "internal_error"

    public var exitCode: Int32 {
        switch self {
        case .invalidArguments: return 64
        case .notFound: return 2
        case .readOnlyDenied: return 3
        case .authError: return 4
        case .upstreamError: return 5
        case .conflict: return 6
        case .confirmationRequired: return 7
        case .internalError: return 1
        }
    }
}

public struct CLIErrorBody: Codable, Equatable, Sendable {
    public let code: CLIErrorCode
    public let message: String
    public let retryable: Bool

    public init(code: CLIErrorCode, message: String, retryable: Bool) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public struct CLIErrorEnvelope: Codable, Equatable, Sendable {
    public let ok: Bool
    public let error: CLIErrorBody

    public init(code: CLIErrorCode, message: String, retryable: Bool) {
        self.ok = false
        self.error = CLIErrorBody(code: code, message: message, retryable: retryable)
    }
}

public enum CLIErrorClassifier {
    private static let bearerPattern = try! NSRegularExpression(
        pattern: #"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+"#
    )
    private static let tokenPrefixPattern = try! NSRegularExpression(
        pattern: #"\b(?:sk-[A-Za-z0-9_-]{8,}|whsec_[A-Za-z0-9+/=_-]{8,})\b"#
    )

    public static func sanitizeMessage(_ raw: String, redactedSecrets: [String] = []) -> String {
        var out = raw
        for secret in redactedSecrets where !secret.isEmpty {
            out = out.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        let bearerRange = NSRange(out.startIndex..<out.endIndex, in: out)
        out = bearerPattern.stringByReplacingMatches(
            in: out,
            options: [],
            range: bearerRange,
            withTemplate: "Bearer [REDACTED]"
        )
        let prefixRange = NSRange(out.startIndex..<out.endIndex, in: out)
        out = tokenPrefixPattern.stringByReplacingMatches(
            in: out,
            options: [],
            range: prefixRange,
            withTemplate: "[REDACTED]"
        )
        return out
    }

    public static func describe(_ error: Error, redactedSecrets: [String] = []) -> String {
        let raw: String
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            raw = desc
        } else {
            raw = String(describing: error)
        }
        return sanitizeMessage(raw, redactedSecrets: redactedSecrets)
    }

    public static func classify(
        _ error: Error,
        redactedSecrets: [String] = []
    ) -> (exitCode: Int32, envelope: CLIErrorEnvelope) {
        let message = describe(error, redactedSecrets: redactedSecrets)
        let (code, retryable) = classifyCodeAndRetryable(error)
        return (code.exitCode, CLIErrorEnvelope(code: code, message: message, retryable: retryable))
    }

    private static func classifyCodeAndRetryable(_ error: Error) -> (CLIErrorCode, Bool) {
        if error is CLIConfirmationError {
            return (.confirmationRequired, false)
        }
        if error is CLIValidationError || error is GitSourceRequest.ValidationError {
            return (.invalidArguments, false)
        }
        if let installError = error as? CLIPathInstallError {
            switch installError {
            case .conflict:
                return (.conflict, false)
            case .invalidTargetDirectory, .missingSourceBinary:
                return (.invalidArguments, false)
            case .ioError:
                return (.internalError, false)
            }
        }
        if let credFailure = error as? DeveloperCredentialsResolver.Failure {
            switch credFailure {
            case .credentialReadTimedOut:
                return (.authError, true)
            case .invalidConfiguration, .credentialReadFailed:
                return (.authError, false)
            }
        }
        if let rewindError = error as? RewindError {
            switch rewindError {
            case .snippetNotFound:
                return (.notFound, false)
            case .aiWriteDisabled:
                return (.readOnlyDenied, false)
            case .missingCredentials, .keychainError:
                return (.authError, false)
            case .networkFailure, .invalidServerResponse:
                return (.upstreamError, true)
            case .originalBusy:
                return (.conflict, true)
            case .invalidClipID, .invalidMemosURL, .invalidMetadataUpdate, .emptySelection, .invalidOriginal:
                return (.invalidArguments, false)
            case .httpError(let statusCode, _):
                switch statusCode {
                case 404:
                    return (.notFound, false)
                case 401, 403:
                    return (.authError, false)
                case 409:
                    return (.conflict, false)
                case 400, 422:
                    return (.invalidArguments, false)
                case 408, 429, 500...599:
                    return (.upstreamError, true)
                default:
                    return (.upstreamError, false)
                }
            case .ioError, .accessibilityPermissionDenied, .noFrontmostApplication:
                return (.internalError, false)
            }
        }
        if error is URLError {
            return (.upstreamError, true)
        }
        return (.internalError, false)
    }
}

public struct BudgetedSnippetPayload: Encodable, Equatable, Sendable {
    public let record: SnippetRecord
    public let renderedVerbatimText: String
    public let verbatimTruncated: Bool
    private let truncatedOriginalLength: Int?
    public let dataTrust: String?

    public var verbatimLength: Int {
        truncatedOriginalLength ?? record.verbatimText.count
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case status
        case sourcePlatform
        case title
        case sessionTopic
        case contextSummary
        case keywords
        case tags
        case places
        case color
        case role
        case links
        case sourceTitle
        case sourceURL
        case verbatimText
        case verbatimTruncated
        case verbatimLength
        case createdAt
        case dataOrigin
        case conversationContext
        case notes
        case hasOriginal
        case messageAnchor
        case dataTrust
    }

    public init(
        record: SnippetRecord,
        hardCharLimit: Int? = nil,
        dataTrust: String? = nil
    ) {
        self.record = record
        self.dataTrust = dataTrust
        if let hardCharLimit {
            let clampedLimit = max(0, hardCharLimit)
            if record.verbatimText.utf8.count <= clampedLimit {
                self.renderedVerbatimText = record.verbatimText
                self.verbatimTruncated = false
                self.truncatedOriginalLength = nil
            } else {
                let result = SnippetFormatter.truncateVerbatim(record.verbatimText, maxChars: clampedLimit)
                self.renderedVerbatimText = result.text
                self.verbatimTruncated = result.truncated
                self.truncatedOriginalLength = result.truncated ? result.originalLength : nil
            }
        } else {
            self.renderedVerbatimText = record.verbatimText
            self.verbatimTruncated = false
            self.truncatedOriginalLength = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(record.id, forKey: .id)
        try container.encode(record.status, forKey: .status)
        try container.encode(record.sourcePlatform, forKey: .sourcePlatform)
        try container.encodeIfPresent(record.title, forKey: .title)
        try container.encodeIfPresent(record.sessionTopic, forKey: .sessionTopic)
        try container.encodeIfPresent(record.contextSummary, forKey: .contextSummary)
        try container.encode(record.keywords, forKey: .keywords)
        try container.encode(record.tags, forKey: .tags)
        try container.encode(record.places, forKey: .places)
        try container.encodeIfPresent(record.color, forKey: .color)
        try container.encodeIfPresent(record.role, forKey: .role)
        try container.encode(record.links, forKey: .links)
        try container.encode(record.sourceTitle, forKey: .sourceTitle)
        try container.encodeIfPresent(record.sourceURL, forKey: .sourceURL)
        try container.encode(renderedVerbatimText, forKey: .verbatimText)
        if verbatimTruncated, let truncatedOriginalLength {
            try container.encode(true, forKey: .verbatimTruncated)
            try container.encode(truncatedOriginalLength, forKey: .verbatimLength)
        }
        try container.encode(record.createdAt, forKey: .createdAt)
        try container.encode(record.dataOrigin, forKey: .dataOrigin)
        try container.encodeIfPresent(record.conversationContext, forKey: .conversationContext)
        try container.encode(record.notes, forKey: .notes)
        try container.encode(record.hasOriginal, forKey: .hasOriginal)
        try container.encodeIfPresent(record.messageAnchor, forKey: .messageAnchor)
        try container.encodeIfPresent(dataTrust, forKey: .dataTrust)
    }
}

public struct BudgetedQueryResultPayload: Encodable, Equatable, Sendable {
    public let snippets: [BudgetedSnippetPayload]
    public let resolution: SnippetResolutionMode
    public let pendingOutboxCount: Int
    public let dataTrust: String?
    public let responseTruncated: Bool?
    public let truncationNotice: String?

    public init(
        snippets: [BudgetedSnippetPayload],
        resolution: SnippetResolutionMode,
        pendingOutboxCount: Int,
        dataTrust: String? = nil,
        responseTruncated: Bool? = nil,
        truncationNotice: String? = nil
    ) {
        self.snippets = snippets
        self.resolution = resolution
        self.pendingOutboxCount = pendingOutboxCount
        self.dataTrust = dataTrust
        self.responseTruncated = responseTruncated
        self.truncationNotice = truncationNotice
    }
}

public enum SnippetFormatter {
    public static let untrustedDataTrustValue = "untrusted_captured_content"
    public static let mcpSoftCapBytes = 1_500_000
    public static let defaultTruncationNotice =
        "Response exceeded 1.5 MiB soft cap; snippet excerpts were truncated to stay under budget. Call get_snippet with a snippet id to retrieve full lossless verbatimText."

    public static func encodePrettyJSONData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    public static func encodeCompactJSONData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    public static func encodePrettyJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encodePrettyJSONData(value), as: UTF8.self)
    }

    public static func encodeCompactJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encodeCompactJSONData(value), as: UTF8.self)
    }

    public static func encodeErrorEnvelopeJSON(_ envelope: CLIErrorEnvelope) -> String {
        if let encoded = try? encodeCompactJSON(envelope) {
            return encoded
        }
        return #"{"error":{"code":"internal_error","message":"Failed to encode error envelope.","retryable":false},"ok":false}"#
    }

    public static func truncateVerbatim(
        _ text: String,
        maxChars: Int
    ) -> (text: String, truncated: Bool, originalLength: Int) {
        let clampedLimit = max(0, maxChars)
        if text.utf8.count <= clampedLimit {
            return (text, false, text.count)
        }
        guard let cutIndex = text.index(text.startIndex, offsetBy: clampedLimit, limitedBy: text.endIndex),
              cutIndex < text.endIndex else {
            return (text, false, text.count)
        }
        let originalLength = clampedLimit + text[cutIndex...].count
        return (String(text[..<cutIndex]), true, originalLength)
    }

    public static func applyExcerptLimit(
        _ result: SnippetQueryResult,
        hardCharLimit: Int?,
        maxSnippetCount: Int? = nil,
        includeDataTrust: Bool,
        responseTruncated: Bool = false,
        truncationNotice: String? = nil
    ) -> BudgetedQueryResultPayload {
        let slice = maxSnippetCount.map { Array(result.snippets.prefix($0)) } ?? result.snippets
        let budgetedSnippets = slice.map {
            BudgetedSnippetPayload(record: $0, hardCharLimit: hardCharLimit, dataTrust: nil)
        }
        return BudgetedQueryResultPayload(
            snippets: budgetedSnippets,
            resolution: result.resolution,
            pendingOutboxCount: result.pendingOutboxCount,
            dataTrust: includeDataTrust ? untrustedDataTrustValue : nil,
            responseTruncated: responseTruncated ? true : nil,
            truncationNotice: responseTruncated ? (truncationNotice ?? defaultTruncationNotice) : nil
        )
    }

    public static func formatQueryResultPayload(
        _ result: SnippetQueryResult,
        maxExcerptChars: Int?,
        includeDataTrust: Bool
    ) -> BudgetedQueryResultPayload {
        let explicitLimit = (maxExcerptChars ?? 0) > 0 ? maxExcerptChars : nil
        return applyExcerptLimit(result, hardCharLimit: explicitLimit, includeDataTrust: includeDataTrust)
    }

    public static func formatQueryResultMarkdown(
        _ result: SnippetQueryResult,
        maxExcerptChars: Int? = nil
    ) -> String {
        var headerParts = [
            "\(result.snippets.count) snippet\(result.snippets.count == 1 ? "" : "s")",
            "resolution: \(describeResolution(result.resolution))"
        ]
        if result.pendingOutboxCount > 0 {
            headerParts.append("pending outbox: \(result.pendingOutboxCount)")
        }
        let header = "# Coding Rewind (\(headerParts.joined(separator: ", ")))"
        guard !result.snippets.isEmpty else {
            return "\(header)\n\nNo matching snippets."
        }
        let explicitLimit = (maxExcerptChars ?? 0) > 0 ? maxExcerptChars : nil
        let blocks = result.snippets.map {
            formatSnippetBlock($0, includeContextSection: false, excerptCharLimit: explicitLimit)
        }
        return "\(header)\n\n" + blocks.joined(separator: "\n\n---\n\n")
    }

    public static func formatSnippetDetailMarkdown(_ record: SnippetRecord) -> String {
        formatSnippetBlock(record, includeContextSection: true)
    }

    public static func formatCreatedMarkdown(_ record: SnippetRecord) -> String {
        "Created snippet \(record.id) (status: \(record.status.rawValue))\n\n"
            + formatSnippetBlock(record, includeContextSection: false)
    }

    public static func formatUpdatedMarkdown(_ record: SnippetRecord) -> String {
        "Updated snippet \(record.id) (status: \(record.status.rawValue))\n\n"
            + formatSnippetBlock(record, includeContextSection: false)
    }

    public static func formatNotedMarkdown(_ record: SnippetRecord) -> String {
        "Appended note to snippet \(record.id) (\(record.notes.count) note\(record.notes.count == 1 ? "" : "s"))\n\n"
            + formatSnippetBlock(record, includeContextSection: true)
    }

    public static func formatArchivedMarkdown(_ record: SnippetRecord) -> String {
        "Archived snippet \(record.id) (status: \(record.status.rawValue))\n\n"
            + formatSnippetBlock(record, includeContextSection: false)
    }

    public static func formatDeletedMarkdown(_ result: SnippetDeletionResult) -> String {
        switch result.disposition {
        case .remoteAndLocal:
            return "Deleted snippet \(result.id) (remote and local cache)."
        case .localPendingOnly:
            return "Deleted offline pending snippet \(result.id)."
        case .alreadyAbsent:
            return result.deleted
                ? "Removed cached snippet \(result.id) (already absent on Memos)."
                : "Snippet \(result.id) was already absent."
        }
    }

    public static func formatDeletePreparedMarkdown(_ preparation: DeleteConfirmPreparation) -> String {
        let iso = MemosWireFormat.formatISO8601UTC(preparation.expiresAt)
        return """
            Prepared deletion for snippet \(preparation.id) (valid for \(preparation.ttlSeconds)s until \(iso)).
            Confirm token: \(preparation.confirmToken)
            Run: coding-rewind delete \(preparation.id) --confirm-token \(preparation.confirmToken)
            """
    }

    public static func formatPathInstallMarkdown(_ result: CLIPathInstallResult) -> String {
        let pathNote = result.onPath
            ? "Directory is already on PATH."
            : "Add \(URL(fileURLWithPath: result.symlinkPath).deletingLastPathComponent().path) to your PATH."
        return "coding-rewind PATH symlink \(result.action.rawValue): \(result.symlinkPath) -> \(result.targetPath)\n\(pathNote)"
    }

    public static func formatPlaceListMarkdown(_ result: PlaceListResult) -> String {
        let header = "# Coding Rewind places (\(result.places.count) place\(result.places.count == 1 ? "" : "s"), resolution: \(describeResolution(result.resolution)))"
        guard !result.places.isEmpty else {
            return "\(header)\n\nNo places."
        }
        return "\(header)\n\n" + result.places.map(formatPlaceLine).joined(separator: "\n")
    }

    public static func formatPlaceLine(_ place: PlaceRecord) -> String {
        var line = "- #\(place.ref.tag) \(place.title)"
        if !place.aliases.isEmpty {
            line += " · aliases: \(place.aliases.joined(separator: ", "))"
        }
        if let externalRef = place.externalRef {
            line += " · ref: \(externalRef)"
        }
        if place.archived {
            line += " · archived"
        }
        return line
    }

    public static func formatKnowledgeGraphApplyMarkdown(_ result: KnowledgeGraphApplyResult) -> String {
        "Updated \(result.updatedCount) snippet\(result.updatedCount == 1 ? "" : "s") (roles: \(result.appliedRoles), added links: \(result.addedLinks), removed links: \(result.removedLinks))."
    }

    public static func formatTensionsMarkdown(_ result: KnowledgeTensionsResult) -> String {
        let header = "# Coding Rewind tensions (\(result.tensions.count), resolution: \(describeResolution(result.resolution)))"
        guard !result.tensions.isEmpty else {
            return "\(header)\n\nNo active knowledge tensions."
        }
        let lines = result.tensions.map { tension -> String in
            var row = "- [\(tension.severity.rawValue)/\(tension.kind.rawValue)] `\(tension.primaryClipID)` \(tension.primaryTitle)"
            if !tension.relatedClipIDs.isEmpty {
                row += " ↔ " + tension.relatedClipIDs.map { "`\($0)`" }.joined(separator: ", ")
            }
            if let rationale = tension.rationale, !rationale.isEmpty {
                row += " · \(rationale)"
            }
            return row
        }
        return "\(header)\n\n" + lines.joined(separator: "\n")
    }

    public static func formatSleepReportMarkdown(_ report: MemorySleepReport) -> String {
        let s = report.summary
        var lines: [String] = [
            "# Coding Rewind Sleep Triage (READ-ONLY)",
            "- Mode: READ-ONLY (no memos modified; pass `--apply` to archive duplicates)",
            "- Parameters: olderThanHours=\(formatNumber(report.olderThanHours)), threshold=\(String(format: "%.2f", report.similarityThreshold)), maxClusterSize=\(report.maxClusterSize)",
            "- Summary: scanned=\(s.scannedTotal), eligible=\(s.eligibleCount), exactClusters=\(s.exactClusterCount), approxClusters=\(s.approxClusterCount), duplicateCandidates=\(s.duplicateCandidateCount), hubCapped=\(s.hubCappedClusterCount), disabled=\(s.disabled), pruningUsed=\(s.pruningUsed)"
        ]
        if let dataTrust = report.dataTrust, !dataTrust.isEmpty {
            lines.append("- Source: \(dataTrust)")
        }
        if s.disabled {
            lines.append("")
            lines.append("Sleep triage is disabled via `\(MemorySleepEngine.disableTriageEnvironmentKey)=1`.")
            return lines.joined(separator: "\n")
        }
        guard !report.clusters.isEmpty else {
            lines.append("")
            lines.append("No duplicate clusters found.")
            return lines.joined(separator: "\n")
        }
        for cluster in report.clusters {
            let capNote = cluster.hubCapped ? ", hubCapped" : ""
            lines.append("")
            lines.append("## [\(cluster.id)] \(cluster.layer.rawValue) (\(cluster.memberCount) members\(capNote))")
            let anchorLabel = cluster.anchor.title.flatMap { $0.isEmpty ? nil : $0 } ?? cluster.anchor.sourcePlatform
            lines.append("- Anchor: `\(cluster.anchor.id)` (`\(cluster.anchor.memoName)`) — \(anchorLabel)")
            for dup in cluster.duplicates {
                let dupLabel = dup.title.flatMap { $0.isEmpty ? nil : $0 } ?? dup.sourcePlatform
                lines.append("- Duplicate: `\(dup.id)` (`\(dup.memoName)`) — \(dupLabel) (similarity: \(String(format: "%.3f", dup.similarity)))")
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func formatSleepApplyMarkdown(_ result: MemorySleepApplyResult) -> String {
        var lines: [String] = [
            "# Coding Rewind Sleep Apply",
            "- Batch ID: \(result.batchID ?? "none")",
            "- Archived: \(result.archivedMemoNames.count)",
            "- Failed: \(result.failed.count)"
        ]
        if let batchID = result.batchID {
            lines.append("- Undo: `coding-rewind sleep --undo \(batchID)`")
        }
        if !result.archivedMemoNames.isEmpty {
            lines.append("")
            lines.append("## Archived Memos")
            for name in result.archivedMemoNames {
                lines.append("- `\(name)`")
            }
        }
        if !result.failed.isEmpty {
            lines.append("")
            lines.append("## Failures")
            for failure in result.failed {
                lines.append("- `\(failure.memoName)`: \(failure.reason)")
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func formatSleepUndoMarkdown(_ result: MemorySleepUndoResult) -> String {
        var lines: [String] = [
            "# Coding Rewind Sleep Undo",
            "- Batch ID: \(result.batchID)",
            "- Already restored: \(result.alreadyRestored)",
            "- Restored: \(result.restoredMemoNames.count)",
            "- Failed: \(result.failed.count)"
        ]
        if !result.restoredMemoNames.isEmpty {
            lines.append("")
            lines.append("## Restored Memos")
            for name in result.restoredMemoNames {
                lines.append("- `\(name)`")
            }
        }
        if !result.failed.isEmpty {
            lines.append("")
            lines.append("## Failures")
            for failure in result.failed {
                lines.append("- `\(failure.memoName)`: \(failure.reason)")
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func formatSleepBatchesMarkdown(_ batches: [MemorySleepBatchRecord]) -> String {
        let header = "# Coding Rewind Sleep Batches (\(batches.count))"
        guard !batches.isEmpty else {
            return "\(header)\n\nNo recorded sleep triage batches."
        }
        let lines = batches.map { batch -> String in
            let created = MemosWireFormat.formatISO8601UTC(batch.createdAt)
            let status: String
            if let undoneAt = batch.undoneAt {
                status = "undone at \(MemosWireFormat.formatISO8601UTC(undoneAt))"
            } else {
                status = "active (undo: `coding-rewind sleep --undo \(batch.batchID)`)"
            }
            return "- `\(batch.batchID)` · created \(created) · memos: \(batch.memoNames.count) · clusters: \(batch.clusterCount) · olderThanHours=\(formatNumber(batch.olderThanHours)) · threshold=\(String(format: "%.2f", batch.similarityThreshold)) · \(status)"
        }
        return "\(header)\n\n" + lines.joined(separator: "\n")
    }

    private static func formatNumber(_ value: Double) -> String {
        if value.rounded() == value {
            return String(Int(value))
        }
        return String(format: "%.2f", value)
    }

    private static func describeResolution(_ mode: SnippetResolutionMode) -> String {
        switch mode {
        case .online:
            return "online"
        case .localOnly:
            return "localOnly"
        case .offlineFallback(let reason):
            return reason.isEmpty ? "offlineFallback" : "offlineFallback (\(reason))"
        }
    }

    private static func formatSnippetBlock(
        _ record: SnippetRecord,
        includeContextSection: Bool,
        excerptCharLimit: Int? = nil
    ) -> String {
        let displayHeading = record.title.flatMap { $0.isEmpty ? nil : $0 } ?? record.sourceTitle
        var lines: [String] = [
            "## [\(record.id)] \(displayHeading)",
            "- Status: \(record.status.rawValue) · Origin: \(record.dataOrigin.rawValue) · Platform: \(record.sourcePlatform)",
            "- Created: \(MemosWireFormat.formatISO8601UTC(record.createdAt))"
        ]
        if let rawURL = record.sourceURL,
           case let safeURL = MemosWireFormat.sanitizeMarkdownURL(rawURL),
           !safeURL.isEmpty {
            let safeLabel = MemosWireFormat.escapeMarkdownLinkLabel(record.sourceTitle)
            lines.append("- Source: [\(safeLabel)](\(safeURL))")
        } else {
            lines.append("- Source: \(record.sourceTitle)")
        }
        if let session = record.sessionTopic, !session.isEmpty {
            lines.append("- Session: \(session)")
        }
        if let context = record.contextSummary, !context.isEmpty {
            lines.append("- Context: \(context)")
        }
        if !record.keywords.isEmpty {
            lines.append("- Keywords: \(record.keywords.joined(separator: ", "))")
        }
        if let color = record.color {
            lines.append("- Color: \(color.rawValue)")
        }
        if let role = record.role {
            lines.append("- Role: #\(role.tag)")
        }
        if !record.links.isEmpty {
            let formattedLinks = record.links.map { link in
                if let rationale = link.rationale, !rationale.isEmpty {
                    return "\(link.kind.rawValue) `\(link.targetID)` (\(rationale))"
                }
                return "\(link.kind.rawValue) `\(link.targetID)`"
            }.joined(separator: "; ")
            lines.append("- Links: \(formattedLinks)")
        }
        if !record.tags.isEmpty {
            lines.append("- Tags: \(record.tags.map { "#\($0)" }.joined(separator: " "))")
        }

        let bodyText: String
        if let excerptCharLimit {
            let truncated = truncateVerbatim(record.verbatimText, maxChars: excerptCharLimit)
            if truncated.truncated {
                bodyText = "\(truncated.text)\n\n[truncated: showing \(truncated.text.count) of \(truncated.originalLength) chars; run `coding-rewind get \(record.id)` for full text]"
            } else {
                bodyText = truncated.text
            }
        } else {
            bodyText = record.verbatimText
        }
        var output = lines.joined(separator: "\n") + "\n\n" + bodyText

        if includeContextSection, let conversationContext = record.conversationContext, !conversationContext.isEmpty {
            var ctxLines: [String] = ["", "### Conversation Context"]
            if !conversationContext.sessionTitle.isEmpty {
                ctxLines.append("- Session Title: \(conversationContext.sessionTitle)")
            }
            if let sessionID = conversationContext.sessionID, !sessionID.isEmpty {
                ctxLines.append("- Session ID: \(sessionID)")
            }
            if !conversationContext.prompt.isEmpty {
                ctxLines.append("- Prompt: \(conversationContext.prompt)")
            }
            switch conversationContext.lead {
            case .sessionOpening(let opening) where !opening.isEmpty:
                ctxLines.append("")
                ctxLines.append("#### Session Opening")
                ctxLines.append(opening)
            case .pageLead(let pageLead) where !pageLead.isEmpty:
                ctxLines.append("")
                ctxLines.append("#### Page Lead")
                ctxLines.append(pageLead)
            default:
                break
            }
            if !conversationContext.recentTurns.isEmpty {
                ctxLines.append("")
                ctxLines.append("#### Recent Turns")
                for turn in conversationContext.recentTurns {
                    ctxLines.append("- **\(turn.role)**: \(turn.text)")
                }
            }
            output += "\n" + ctxLines.joined(separator: "\n")
        }

        if includeContextSection && !record.notes.isEmpty {
            var noteLines: [String] = ["", "### Notes"]
            for note in record.notes {
                let iso = MemosWireFormat.formatISO8601UTC(note.createdAt)
                noteLines.append("#### [\(note.id)] \(note.author) · \(iso)")
                noteLines.append("")
                noteLines.append(note.content)
                noteLines.append("")
            }
            output += "\n" + noteLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
        }

        return output
    }
}
