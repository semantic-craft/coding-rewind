// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation

public struct CLIValidationError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

public struct CLIConfirmationError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

public enum SnippetFilterParser {
    public static let minLimit = 1
    public static let maxLimit = 500
    public static let minSleepThreshold = 0.80
    public static let maxSleepThreshold = 0.99
    public static let minSleepClusterSize = 2
    public static let maxSleepClusterSize = 50

    public static func defaultWindowHours(
        place: PlaceRef?,
        searchText: String?,
        conversationID: String?
    ) -> Double? {
        if place != nil || searchText != nil || conversationID != nil {
            return nil
        }
        return 72
    }

    static func resolveWindowHours(
        windowString: String?,
        windowHoursNumber: Double?,
        defaultHours: Double?
    ) throws -> Double? {
        if windowString != nil && windowHoursNumber != nil {
            throw CLIValidationError("Specify either 'window' or 'window_hours', not both.")
        }
        if let windowHoursNumber {
            return try SnippetFilterParser.validateWindowHours(windowHoursNumber)
        }
        if let windowString {
            return try SnippetFilterParser.parseWindow(windowString)
        }
        return defaultHours
    }

    public static func parseWindow(_ raw: String) throws -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else {
            throw CLIValidationError("Invalid window '\(raw)'. Expected '<N>h' (e.g. '72h', '168h') or 'all'.")
        }
        if trimmed == "all" {
            return nil
        }
        if trimmed.hasSuffix("h") {
            let numberText = String(trimmed.dropLast())
            if let hours = Double(numberText), hours.isFinite, hours > 0 {
                return hours
            }
        } else if trimmed.hasSuffix("d") {
            let numberText = String(trimmed.dropLast())
            if let days = Double(numberText), days.isFinite, days > 0 {
                return days * 24.0
            }
        }
        throw CLIValidationError("Invalid window '\(raw)'. Expected '<N>h' (e.g. '72h', '168h') or 'all'.")
    }

    public static func validateWindowHours(_ hours: Double) throws -> Double {
        guard hours.isFinite, hours > 0 else {
            throw CLIValidationError("Invalid window_hours '\(hours)'. Expected a finite number greater than 0.")
        }
        return hours
    }

    public static func parseOlderThanHours(_ raw: String) throws -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "all" {
            return 0
        }
        do {
            if let hours = try parseWindow(trimmed) {
                return hours
            }
            return 0
        } catch {
            throw CLIValidationError("Invalid older_than '\(raw)'. Expected '<N>h' (e.g. '72h'), '<N>d' (e.g. '7d'), or 'all'.")
        }
    }

    public static func validateOlderThanHours(_ hours: Double) throws -> Double {
        guard hours.isFinite, hours >= 0 else {
            throw CLIValidationError("Invalid older_than_hours '\(hours)'. Expected a finite number >= 0.")
        }
        return hours
    }

    static func resolveOlderThanHours(
        olderThanString: String?,
        olderThanHoursNumber: Double?,
        defaultHours: Double = 72
    ) throws -> Double {
        if olderThanString != nil && olderThanHoursNumber != nil {
            throw CLIValidationError("Specify either 'older_than' or 'older_than_hours', not both.")
        }
        if let olderThanHoursNumber {
            return try validateOlderThanHours(olderThanHoursNumber)
        }
        if let olderThanString {
            return try parseOlderThanHours(olderThanString)
        }
        return defaultHours
    }

    public static func validateSleepThreshold(_ value: Double) throws -> Double {
        guard value.isFinite, value >= minSleepThreshold, value <= maxSleepThreshold else {
            throw CLIValidationError(
                "Invalid threshold '\(value)'. Expected a finite number between \(minSleepThreshold) and \(maxSleepThreshold)."
            )
        }
        return value
    }

    public static func parseSleepThreshold(_ raw: String) throws -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Double(trimmed) else {
            throw CLIValidationError(
                "Invalid threshold '\(raw)'. Expected a number between \(minSleepThreshold) and \(maxSleepThreshold)."
            )
        }
        return try validateSleepThreshold(parsed)
    }

    public static func validateSleepClusterSize(_ value: Int) throws -> Int {
        guard (minSleepClusterSize...maxSleepClusterSize).contains(value) else {
            throw CLIValidationError(
                "Invalid max_cluster_size '\(value)'. Expected an integer between \(minSleepClusterSize) and \(maxSleepClusterSize)."
            )
        }
        return value
    }

    public static func parseSleepClusterSize(_ raw: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed) else {
            throw CLIValidationError(
                "Invalid max_cluster_size '\(raw)'. Expected an integer between \(minSleepClusterSize) and \(maxSleepClusterSize)."
            )
        }
        return try validateSleepClusterSize(parsed)
    }

    public static func parseStatus(_ raw: String) throws -> SnippetStatusFilter {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let filter = SnippetStatusFilter(rawValue: normalized) else {
            throw CLIValidationError(
                "Invalid status '\(raw)'. Expected one of: active, ready, pending, synthesized, all."
            )
        }
        return filter
    }

    public static func validateLimit(_ value: Int) throws -> Int {
        guard (minLimit...maxLimit).contains(value) else {
            throw CLIValidationError("Invalid limit '\(value)'. Expected an integer between \(minLimit) and \(maxLimit).")
        }
        return value
    }

    public static func parseLimit(_ raw: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed) else {
            throw CLIValidationError("Invalid limit '\(raw)'. Expected an integer between \(minLimit) and \(maxLimit).")
        }
        return try validateLimit(parsed)
    }

    public static func normalizeNonEmpty(_ raw: String, fieldName: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIValidationError("Missing required \(fieldName).")
        }
        return trimmed
    }

    public static func normalizeSnippetID(_ raw: String) throws -> String {
        let trimmed = try normalizeNonEmpty(raw, fieldName: "snippet id")
        do {
            return try MemosWireFormat.normalizeSnippetID(trimmed)
        } catch {
            throw CLIValidationError("Invalid snippet id '\(raw)'.")
        }
    }

    public static func parseCustomTag(_ raw: String) throws -> String {
        guard let cleaned = MemosWireFormat.sanitizeCustomTag(raw) else {
            throw CLIValidationError(
                "Invalid tag '\(raw)'. Custom tags must be non-empty single tokens and must not use reserved 'rewind/' or 'source/' prefixes."
            )
        }
        return cleaned
    }

    public static func parsePlaceRef(_ raw: String) throws -> PlaceRef {
        guard let ref = PlaceRef(tag: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CLIValidationError(
                "Invalid place '\(raw)'. Expected '<project|topic|person>/<slug>' with a lowercase kebab-case slug of at most \(PlaceSlug.maxLength) characters."
            )
        }
        return ref
    }

    public static func parseColor(_ raw: String) throws -> SnippetColor {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let color = SnippetColor(rawValue: normalized) ?? SnippetColor(tag: normalized) {
            return color
        }
        throw CLIValidationError(
            "Invalid color '\(raw)'. Expected one of: \(SnippetColor.allCases.map(\.rawValue).joined(separator: ", "))."
        )
    }

    static func replaceColorTags(setting color: SnippetColor?, addTags: inout [String], removeTags: inout [String]) {
        addTags.removeAll(where: SnippetColor.isColorNamespaceTag)
        let delta = SnippetColor.replacementTags(setting: color)
        addTags.append(contentsOf: delta.addTags)
        removeTags.append(contentsOf: delta.removeTags)
    }

    public static func parseSnippetRole(_ raw: String) throws -> SnippetRole {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let role = SnippetRole(rawValue: normalized) ?? SnippetRole(tag: normalized) {
            return role
        }
        throw CLIValidationError(
            "Invalid snippet role '\(raw)'. Expected one of: \(SnippetRole.allCases.map(\.rawValue).joined(separator: ", "))."
        )
    }

    static func replaceRoleTags(setting role: SnippetRole?, addTags: inout [String], removeTags: inout [String]) {
        addTags.removeAll(where: SnippetRole.isRoleNamespaceTag)
        let delta = SnippetRole.replacementTags(setting: role)
        addTags.append(contentsOf: delta.addTags)
        removeTags.append(contentsOf: delta.removeTags)
    }

    public static func parseLinkKind(_ raw: String) throws -> SnippetLinkKind {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let kind = SnippetLinkKind(rawValue: normalized) else {
            throw CLIValidationError(
                "Invalid link kind '\(raw)'. Expected one of: \(SnippetLinkKind.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        return kind
    }

    public static func parseLinkSpec(_ raw: String) throws -> SnippetLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIdx = trimmed.firstIndex(of: ":") else {
            throw CLIValidationError("Invalid link '\(raw)'. Expected '<kind>:<targetId>' or '<kind>:<targetId>::<rationale>'.")
        }
        let kind = try parseLinkKind(String(trimmed[..<colonIdx]))
        let rest = String(trimmed[trimmed.index(after: colonIdx)...])
        let targetPart: String
        let rationalePart: String?
        if let sepRange = rest.range(of: "::") {
            targetPart = String(rest[..<sepRange.lowerBound])
            rationalePart = String(rest[sepRange.upperBound...])
        } else {
            targetPart = rest
            rationalePart = nil
        }
        let targetID = try normalizeSnippetID(targetPart)
        guard MemosWireFormat.isValidMemoID(targetID) else {
            throw CLIValidationError("Invalid target snippet id '\(targetPart)'.")
        }
        return SnippetLink(kind: kind, targetID: targetID, rationale: rationalePart)
    }

    public static func parseTensionKind(_ raw: String) throws -> KnowledgeTensionKind {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = KnowledgeTensionKind(rawValue: normalized) {
            return exact
        }
        switch normalized {
        case "contradicted", "conflict": return .contradiction
        case "answered": return .answeredOpenQuestion
        case "open": return .openQuestion
        case "unsupported": return .unsupportedClaim
        case "superseded": return .supersededActive
        case "expiring": return .expiringHot
        default:
            throw CLIValidationError(
                "Invalid tension kind '\(raw)'. Expected one of: \(KnowledgeTensionKind.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
    }

    public static func parseNonNegativeInt(_ raw: String, fieldName: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed), parsed >= 0 else {
            throw CLIValidationError("Invalid \(fieldName) '\(raw)'. Expected a non-negative integer.")
        }
        return parsed
    }

    public static func parseMessageRole(_ raw: String) throws -> MessageRole {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let role = MessageRole(rawValue: normalized) else {
            throw CLIValidationError("Invalid role '\(raw)'. Expected one of: user, assistant.")
        }
        return role
    }

    public static func parsePlatform(_ raw: String) throws -> String {
        let trimmed = try normalizeNonEmpty(raw, fieldName: "source platform")
        var cleaned = trimmed
        if cleaned.lowercased().hasPrefix("#source/") {
            cleaned = String(cleaned.dropFirst("#source/".count))
        } else {
            while cleaned.hasPrefix("#") {
                cleaned.removeFirst()
            }
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !cleaned.isEmpty,
              !cleaned.contains("/"),
              cleaned.rangeOfCharacter(from: forbidden) == nil else {
            throw CLIValidationError("Invalid source platform '\(raw)'.")
        }
        return cleaned
    }

    public static func parseCommaSeparatedKeywords(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

public enum CLITextSource: Equatable, Sendable {
    case inline(String)
    case stdin
}

public enum CLIDeleteConfirmation: Equatable, Sendable {
    case none
    case prepare
    case confirmToken(String)
    case yes
}

public enum CLISleepAction: Equatable, Sendable {
    case triage(config: MemorySleepConfig, apply: Bool)
    case undo(batchID: String)
    case batches
}

public enum CLICommand: Equatable, Sendable {
    case help(subcommand: String? = nil)
    case version(json: Bool)
    case list(query: SnippetQuery, maxExcerptChars: Int? = nil, dataDir: String?, json: Bool)
    case search(query: SnippetQuery, maxExcerptChars: Int? = nil, dataDir: String?, json: Bool)
    case get(id: String, includeContext: Bool, dataDir: String?, json: Bool)
    case create(textSource: CLITextSource, input: SnippetCreateInput, gitSource: GitSourceRequest? = nil, dataDir: String?, json: Bool)
    case update(id: String, patch: SnippetMetadataPatch, dataDir: String?, json: Bool)
    case note(id: String, textSource: CLITextSource, author: String?, dataDir: String?, json: Bool)
    case archive(id: String, dataDir: String?, json: Bool)
    case delete(id: String, confirmation: CLIDeleteConfirmation = .none, dataDir: String?, json: Bool)
    case placeList(includeArchived: Bool, fresh: Bool = false, dataDir: String?, json: Bool)
    case placeAdd(place: PlaceRecord, dataDir: String?, json: Bool)
    case linkAdd(sourceID: String, kind: SnippetLinkKind, targetID: String, rationale: String?, dataDir: String?, json: Bool)
    case linkRemove(sourceID: String, kind: SnippetLinkKind, targetID: String, dataDir: String?, json: Bool)
    case tensions(place: PlaceRef?, windowHours: Double?, kinds: Set<KnowledgeTensionKind>?, fresh: Bool = false, dataDir: String?, json: Bool)
    case sleep(action: CLISleepAction, dataDir: String?, json: Bool)
    case installPath(targetDir: String?, dataDir: String?, json: Bool)
    case mcp(dataDir: String?)
}

public enum CLIParser {
    public static let versionString = "0.14.0"

    public static let allSubcommands: [String] = [
        "list",
        "search",
        "get",
        "create",
        "update",
        "note",
        "archive",
        "delete",
        "place",
        "link",
        "tensions",
        "sleep",
        "install-path",
        "mcp"
    ]

    public static var expectedSubcommandsList: String {
        allSubcommands.joined(separator: ", ")
    }

    public static let usageText = """
        coding-rewind \(versionString) — Coding Rewind CLI & Embedded MCP Server

        USAGE:
          coding-rewind list [--since <ISO8601> --before <ISO8601> [--cursor <value>]] [--window <72h|24h|168h|all>] [--window-hours <N>] [--status <active|ready|pending|synthesized|all>] [--source <platform>] [--place <kind>/<slug> | --unplaced] [--color <amber|blue|green|purple|rose>] [--snippet-role <question|claim|evidence|decision>] [--has-links] [--conversation-id <id>] [--limit <1..500>] [--max-excerpt-chars <N>] [--fresh] [--json]
          coding-rewind search <query> [--window <72h|all|Nh>] [--window-hours <N>] [--status <active|ready|pending|synthesized|all>] [--source <platform>] [--place <kind>/<slug> | --unplaced] [--color <amber|blue|green|purple|rose>] [--snippet-role <question|claim|evidence|decision>] [--has-links] [--conversation-id <id>] [--limit <1..500>] [--max-excerpt-chars <N>] [--fresh] [--json]
          coding-rewind get <id> [--no-context | --with-context] [--json]
          coding-rewind create (--text <markdown> | --stdin) [--title <t>] [--session <s>] [--context <c>] [--keywords <k1,k2>] [--tag <tag>...] [--color <amber|blue|green|purple|rose>] [--snippet-role <question|claim|evidence|decision>] [--link <kind>:<targetId>[::<rationale>]...] [--step-index <N>] [--turn-index <N>] [--role <user|assistant>] [--source <platform>] [--source-title <st>] [--source-url <u>] [--json]
          coding-rewind create (--text <markdown> | --stdin) --git-file <repo-relative-path> [--git-lines <N|N-M>] [--git-root <directory>] [--git-commit <full-id>] [--json]
          coding-rewind update <id> [--title <t>] [--session <s>] [--context <c>] [--keywords <k1,k2>] [--add-tag <tag>...] [--remove-tag <tag>...] [--color <amber|blue|green|purple|rose> | --clear-color] [--snippet-role <question|claim|evidence|decision> | --clear-snippet-role] [--archive | --unarchive] [--json]
          coding-rewind note <id> (--text <markdown> | --stdin) [--author <name>] [--json]
          coding-rewind archive <id> [--json]
          coding-rewind delete <id> (--prepare | --confirm-token <token> | --yes) [--json]
          coding-rewind place list [--all] [--fresh] [--json]
          coding-rewind place add --kind <project|topic|person> --slug <slug> --title <t> [--alias <a>...] [--ref <r>] [--archived] [--json]
          coding-rewind link add <sourceId> <supports|contradicts|answers|supersedes|derives-from> <targetId> [--rationale <text>] [--json]
          coding-rewind link remove <sourceId> <supports|contradicts|answers|supersedes|derives-from> <targetId> [--json]
          coding-rewind tensions [--place <kind>/<slug>] [--window <72h|all|Nh>] [--window-hours <N>] [--kind <tension-kind>...] [--fresh] [--json]
          coding-rewind sleep [--older-than <72h|7d|all|Nh>] [--threshold <0.80..0.99>] [--max-cluster-size <2..50>] [--source <platform>] [--include-archived] [--apply] [--json]
          coding-rewind sleep (--undo <batchId> | --batches) [--json]
          coding-rewind install-path [--target-dir <dir>] [--json]
          coding-rewind mcp

        PLACES:
          --place <kind>/<slug>   Only snippets tagged #<kind>/<slug> (defaults to full history unless --window is set)
          --unplaced              Only ready or synthesized snippets without any place tag
          place list --all        Include archived places
          place add               Create or update the place memo #rewind/place #<kind>/<slug> (idempotent; requires Memos)

        GLOBAL OPTIONS:
          --data-dir <path>   Override Coding Rewind data directory
          --json              Output deterministic UTF-8 JSON (errors emit JSON on stderr)
          -h, --help          Show help text (or `<subcommand> --help`)
          -v, --version       Show version
        """

    public static func helpText(for subcommand: String?) -> String {
        guard let subcommand, let text = subcommandHelpText(for: subcommand) else {
            return usageText
        }
        return text
    }

    public static func subcommandHelpText(for subcommand: String) -> String? {
        switch subcommand {
        case "list":
            return """
                USAGE:
                  coding-rewind list [options]

                OPTIONS:
                  --window <72h|24h|168h|all>                  Time window (default: 72h; all when --place or --conversation-id is set)
                  --since <ISO8601> --before <ISO8601>         Remote interval [since, before), requires --fresh --json
                  --cursor <value>                             Continue an unchanged interval
                  --window-hours <N>                           Positive number of hours
                  --status <active|ready|pending|synthesized|all>  Status filter (default: active)
                  --source <platform>                          Filter by source platform
                  --place <kind>/<slug>                        Filter by place tag
                  --unplaced                                   Only ready/synthesized snippets without a place
                  --color <amber|blue|green|purple|rose>       Filter by highlight color
                  --snippet-role <question|claim|evidence|decision>  Filter by epistemic role
                  --has-links                                  Only snippets with outgoing links
                  --conversation-id <id>                       Filter by conversation ID
                  --limit <1..500>                             Maximum results (default: 50)
                  --max-excerpt-chars <N>                      Truncate verbatimText excerpts to N chars (0 disables)
                  --fresh                                      Force remote Memos sync instead of reading local snapshot cache
                  --data-dir <path>                            Override Coding Rewind data directory
                  --json                                       Output deterministic UTF-8 JSON
                """
        case "search":
            return """
                USAGE:
                  coding-rewind search <query> [options]

                OPTIONS:
                  --window <72h|all|Nh>                        Time window (default: all; pass e.g. 72h to narrow)
                  --window-hours <N>                           Positive number of hours
                  --status <active|ready|pending|synthesized|all>  Status filter (default: active)
                  --source <platform>                          Filter by source platform
                  --place <kind>/<slug> | --unplaced           Filter by place or unplaced snippets
                  --color <amber|blue|green|purple|rose>       Filter by highlight color
                  --snippet-role <question|claim|evidence|decision>  Filter by epistemic role
                  --has-links                                  Only snippets with outgoing links
                  --conversation-id <id>                       Filter by conversation ID
                  --limit <1..500>                             Maximum results (default: 50)
                  --max-excerpt-chars <N>                      Truncate verbatimText excerpts to N chars (0 disables)
                  --fresh                                      Force remote Memos sync instead of reading local snapshot cache
                  --data-dir <path>                            Override Coding Rewind data directory
                  --json                                       Output deterministic UTF-8 JSON
                """
        case "get":
            return """
                USAGE:
                  coding-rewind get <id> [--no-context | --with-context] [--data-dir <path>] [--json]

                OPTIONS:
                  --with-context       Include captured conversation context (default)
                  --no-context         Omit conversation context lookup
                  --data-dir <path>    Override Coding Rewind data directory
                  --json               Output full lossless SnippetRecord JSON
                """
        case "create":
            return """
                USAGE:
                  coding-rewind create (--text <markdown> | --stdin) [options]

                OPTIONS:
                  --text <markdown> | --stdin                  Verbatim Markdown body (required)
                  --title <t>                                  Optional title header
                  --session <s>                                Optional session topic header
                  --context <c>                                Optional context summary header
                  --keywords <k1,k2>                           Comma-separated keywords
                  --tag <tag>                                  Custom #tag (repeatable)
                  --color <amber|blue|green|purple|rose>       Optional color tag
                  --snippet-role <question|claim|evidence|decision>  Optional epistemic role
                  --link <kind>:<targetId>[::<rationale>]      Directed link (repeatable)
                  --step-index <N> --turn-index <N> --role <user|assistant>  Message anchor
                  --source <platform>                          Source platform (default: agent)
                  --source-title <st> --source-url <u>         Provenance title and URL
                  --git-file <path> [--git-lines <N|N-M>] [--git-root <dir>] [--git-commit <sha>]
                  --data-dir <path>                            Override Coding Rewind data directory
                  --json                                       Output created SnippetRecord JSON
                """
        case "update":
            return """
                USAGE:
                  coding-rewind update <id> [options]

                OPTIONS:
                  --title <t>                                  Update title (empty string clears)
                  --session <s>                                Update session topic (empty string clears)
                  --context <c>                                Update context summary (empty string clears)
                  --keywords <k1,k2>                           Replace keywords
                  --add-tag <tag> / --remove-tag <tag>         Add or remove line-1 custom tags
                  --color <color> | --clear-color              Set or clear highlight color
                  --snippet-role <role> | --clear-snippet-role Set or clear epistemic role
                  --archive | --unarchive                      Toggle #rewind/synthesized status
                  --data-dir <path>                            Override Coding Rewind data directory
                  --json                                       Output updated SnippetRecord JSON
                """
        case "note":
            return """
                USAGE:
                  coding-rewind note <id> (--text <markdown> | --stdin) [--author <name>] [--data-dir <path>] [--json]

                OPTIONS:
                  --text <markdown> | --stdin    Note body (required)
                  --author <name>                Optional single-line author label
                  --data-dir <path>              Override Coding Rewind data directory
                  --json                         Output updated SnippetRecord JSON
                """
        case "archive":
            return """
                USAGE:
                  coding-rewind archive <id> [--data-dir <path>] [--json]

                Marks a snippet as #rewind/synthesized while preserving verbatimText intact.
                """
        case "delete":
            return """
                USAGE:
                  coding-rewind delete <id> --prepare [--data-dir <path>] [--json]
                  coding-rewind delete <id> --confirm-token <token> [--data-dir <path>] [--json]
                  coding-rewind delete <id> --yes [--data-dir <path>] [--json]

                OPTIONS:
                  --prepare                Issue a single-use 60s confirm token without deleting
                  --confirm-token <token>  Verify and consume the 60s confirm token, then delete
                  --yes                    Skip two-step confirmation for explicit scripts
                  --data-dir <path>        Override Coding Rewind data directory
                  --json                   Output deterministic JSON (errors exit 7 on missing/invalid confirmation)
                """
        case "place":
            return """
                USAGE:
                  coding-rewind place list [--all] [--fresh] [--data-dir <path>] [--json]
                  coding-rewind place add --kind <project|topic|person> --slug <slug> --title <t> [--alias <a>...] [--ref <r>] [--archived] [--data-dir <path>] [--json]
                """
        case "link":
            return """
                USAGE:
                  coding-rewind link add <sourceId> <supports|contradicts|answers|supersedes|derives-from> <targetId> [--rationale <text>] [--data-dir <path>] [--json]
                  coding-rewind link remove <sourceId> <supports|contradicts|answers|supersedes|derives-from> <targetId> [--data-dir <path>] [--json]
                """
        case "tensions":
            return """
                USAGE:
                  coding-rewind tensions [--place <kind>/<slug>] [--window <72h|all|Nh>] [--window-hours <N>] [--kind <tension-kind>...] [--fresh] [--data-dir <path>] [--json]

                OPTIONS:
                  --place <kind>/<slug>    Restrict tension checks to a place
                  --window <72h|all|Nh>    Time window filter
                  --window-hours <N>       Positive number of hours
                  --kind <tension-kind>    Filter by kind (contradiction, answered_open_question, open_question, unsupported_claim, superseded_active, expiring_hot)
                  --fresh                  Force remote Memos sync instead of reading local snapshot cache
                  --data-dir <path>        Override Coding Rewind data directory
                  --json                   Output KnowledgeTensionsResult JSON
                """
        case "sleep", "triage-duplicates":
            let aliasNote = subcommand == "sleep"
                ? "Alias: triage-duplicates"
                : "Alias for: coding-rewind sleep"
            return """
                USAGE:
                  coding-rewind \(subcommand) [--older-than <72h|7d|all|Nh>] [--threshold <0.80..0.99>] [--max-cluster-size <2..50>] [--source <platform>] [--include-archived] [--apply] [--data-dir <path>] [--json]
                  coding-rewind \(subcommand) --undo <batchId> [--data-dir <path>] [--json]
                  coding-rewind \(subcommand) --batches [--data-dir <path>] [--json]

                \(aliasNote)

                OPTIONS:
                  --older-than <72h|7d|all|Nh>    Minimum clip age (default: 72h; 'all' maps to 0 hours)
                  --threshold <0.80..0.99>        Approximate cosine similarity threshold (default: 0.85)
                  --max-cluster-size <2..50>      Maximum members per cluster (default: 50)
                  --source <platform>             Filter by source platform
                  --include-archived              Include already archived memos in triage
                  --apply                         Archive duplicate candidates into a reversible batch (blocked in read_only)
                  --undo <batchId>                Restore memos archived by a prior batch (mutually exclusive with triage flags)
                  --batches                       List recorded reversible sleep batches (mutually exclusive with triage flags)
                  --data-dir <path>               Override Coding Rewind data directory
                  --json                          Output deterministic UTF-8 JSON (omits dataTrust on CLI)

                Defaults to read-only duplicate triage; no memos are modified unless --apply is passed.
                """
        case "install-path":
            return """
                USAGE:
                  coding-rewind install-path [--target-dir <dir>] [--data-dir <path>] [--json]

                OPTIONS:
                  --target-dir <dir>   Directory for the coding-rewind symlink (default: ~/.local/bin)
                  --data-dir <path>    Override Coding Rewind data directory
                  --json               Output installation status JSON

                Creates or atomically updates a symlink without touching shell profiles.
                Refuses to overwrite regular files or non-CodingRewind symlinks (exit 6).
                """
        case "mcp":
            return """
                USAGE:
                  coding-rewind mcp [--data-dir <path>]

                Runs the embedded JSON-RPC 2.0 MCP server over stdin/stdout (12 domain tools; physical delete excluded).
                """
        default:
            return nil
        }
    }

    public static func requestedJSONOutput(arguments: [String]) -> Bool {
        let rawTokens = Array(arguments.dropFirst())
        var index = 0
        while index < rawTokens.count {
            let token = rawTokens[index]
            if token == "--" {
                return false
            }
            if token == "--json" {
                return true
            }
            if token.hasPrefix("--"), !token.contains("="), valueOptions.contains(token) {
                index += 2
                continue
            }
            index += 1
        }
        return false
    }

    private struct TokenizedArgs {
        var subcommand: String?
        var positionals: [String] = []
        var options: [(name: String, value: String?)] = []
        var sawHelp = false
        var sawVersion = false
        var json = false
        var dataDir: String?
    }

    private static let valueOptions: Set<String> = [
        "--data-dir",
        "--window",
        "--window-hours",
        "--since", "--before", "--cursor",
        "--status",
        "--source",
        "--conversation-id",
        "--limit",
        "--max-excerpt-chars",
        "--confirm-token",
        "--target-dir",
        "--text",
        "--title",
        "--session",
        "--context",
        "--keywords",
        "--tag",
        "--color",
        "--snippet-role",
        "--link",
        "--rationale",
        "--step-index",
        "--turn-index",
        "--role",
        "--source-title",
        "--source-url",
        "--git-file",
        "--git-lines",
        "--git-root",
        "--git-commit",
        "--add-tag",
        "--remove-tag",
        "--author",
        "--place",
        "--kind",
        "--slug",
        "--alias",
        "--ref",
        "--older-than",
        "--threshold",
        "--max-cluster-size",
        "--undo"
    ]

    public static func parse(arguments: [String]) throws -> CLICommand {
        let rawTokens = Array(arguments.dropFirst())
        var parsed = TokenizedArgs()
        var index = 0
        var endOfFlags = false

        while index < rawTokens.count {
            let token = rawTokens[index]
            if endOfFlags {
                if parsed.subcommand == nil {
                    parsed.subcommand = token
                } else {
                    parsed.positionals.append(token)
                }
                index += 1
                continue
            }

            if token == "--" {
                endOfFlags = true
                index += 1
                continue
            }

            if token == "-h" || token == "--help" {
                parsed.sawHelp = true
                index += 1
                continue
            }

            if token == "-v" || token == "--version" {
                parsed.sawVersion = true
                index += 1
                continue
            }

            if token == "--json" {
                parsed.json = true
                index += 1
                continue
            }

            if token.hasPrefix("--") {
                let flagName: String
                let inlineValue: String?
                if let eqIdx = token.firstIndex(of: "=") {
                    flagName = String(token[..<eqIdx])
                    inlineValue = String(token[token.index(after: eqIdx)...])
                } else {
                    flagName = token
                    inlineValue = nil
                }

                if valueOptions.contains(flagName) {
                    let resolvedValue: String
                    if let inlineValue {
                        resolvedValue = inlineValue
                    } else {
                        guard index + 1 < rawTokens.count else {
                            throw CLIValidationError("Option '\(flagName)' requires a value.")
                        }
                        index += 1
                        resolvedValue = rawTokens[index]
                    }

                    if flagName == "--data-dir" {
                        parsed.dataDir = try SnippetFilterParser.normalizeNonEmpty(resolvedValue, fieldName: "--data-dir path")
                    } else {
                        parsed.options.append((name: flagName, value: resolvedValue))
                    }
                    index += 1
                    continue
                } else {
                    parsed.options.append((name: flagName, value: inlineValue))
                    index += 1
                    continue
                }
            }

            if token.hasPrefix("-") && token.count > 1 {
                throw CLIValidationError("Unknown option '\(token)'. Run 'coding-rewind --help' for usage.")
            }

            if parsed.subcommand == nil {
                parsed.subcommand = token
            } else {
                parsed.positionals.append(token)
            }
            index += 1
        }

        if parsed.sawHelp {
            let targetName = parsed.subcommand == "help" ? parsed.positionals.first : parsed.subcommand
            let target = targetName.flatMap { subcommandHelpText(for: $0) != nil ? $0 : nil }
            return .help(subcommand: target)
        }
        if parsed.sawVersion {
            return .version(json: parsed.json)
        }

        guard let subcommand = parsed.subcommand else {
            throw CLIValidationError(
                "Missing subcommand. Expected one of: \(expectedSubcommandsList)."
            )
        }

        switch subcommand {
        case "help":
            guard parsed.positionals.count <= 1 else {
                throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'help'.")
            }
            if let target = parsed.positionals.first {
                guard subcommandHelpText(for: target) != nil else {
                    throw CLIValidationError(
                        "Unknown subcommand '\(target)'. Expected one of: \(expectedSubcommandsList)."
                    )
                }
                return .help(subcommand: target)
            }
            return .help(subcommand: nil)
        case "version":
            return .version(json: parsed.json)
        case "list":
            guard parsed.positionals.isEmpty else {
                throw CLIValidationError("Unexpected argument '\(parsed.positionals[0])' for 'list'.")
            }
            let bounds = parsed.options.filter { ["--since", "--before", "--cursor"].contains($0.name) }
            let rest = parsed.options.filter { !["--since", "--before", "--cursor"].contains($0.name) }
            let (initial, maxExcerptChars) = try parseListOrSearchOptions(rest, searchText: nil, defaultLimit: 50)
            var query = initial
            if !bounds.isEmpty {
                let iso = ISO8601DateFormatter()
                let precise = ISO8601DateFormatter()
                precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                func date(_ name: String) -> Date? {
                    guard let raw = bounds.first(where: { $0.name == name })?.value else { return nil }
                    return precise.date(from: raw) ?? iso.date(from: raw)
                }
                guard parsed.json, query.fresh, maxExcerptChars == nil,
                      !rest.contains(where: { $0.name == "--window" || $0.name == "--window-hours" }),
                      Set(bounds.map { $0.name }).count == bounds.count,
                      let start = date("--since"), let end = date("--before"), start < end else {
                    throw CLIValidationError("Use --since and --before (increasing ISO8601 dates) with --fresh --json and no relative window or excerpt limit.")
                }
                query.windowHours = nil
                query.interval = SnippetInterval(start: start, end: end, cursor: bounds.first { $0.name == "--cursor" }?.value)
            }
            return .list(query: query, maxExcerptChars: maxExcerptChars, dataDir: parsed.dataDir, json: parsed.json)
        case "search":
            guard let rawQuery = parsed.positionals.first else {
                throw CLIValidationError("Missing required <query> argument for 'search'.")
            }
            guard parsed.positionals.count == 1 else {
                throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'search'.")
            }
            let normalizedQuery = try SnippetFilterParser.normalizeNonEmpty(rawQuery, fieldName: "search query")
            let (query, maxExcerptChars) = try parseListOrSearchOptions(parsed.options, searchText: normalizedQuery, defaultLimit: 50)
            return .search(query: query, maxExcerptChars: maxExcerptChars, dataDir: parsed.dataDir, json: parsed.json)
        case "get":
            guard let rawID = parsed.positionals.first else {
                throw CLIValidationError("Missing required <id> argument for 'get'.")
            }
            guard parsed.positionals.count == 1 else {
                throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'get'.")
            }
            let id = try SnippetFilterParser.normalizeSnippetID(rawID)
            var includeContext = true
            for option in parsed.options {
                switch option.name {
                case "--no-context":
                    guard option.value == nil else {
                        throw CLIValidationError("Option '--no-context' does not take a value.")
                    }
                    includeContext = false
                case "--with-context":
                    guard option.value == nil else {
                        throw CLIValidationError("Option '--with-context' does not take a value.")
                    }
                    includeContext = true
                default:
                    throw CLIValidationError("Unknown option '\(option.name)' for 'get'.")
                }
            }
            return .get(id: id, includeContext: includeContext, dataDir: parsed.dataDir, json: parsed.json)
        case "create":
            guard parsed.positionals.isEmpty else {
                throw CLIValidationError("Unexpected argument '\(parsed.positionals[0])' for 'create'.")
            }
            let (textSource, createInput, gitSource) = try parseCreateOptions(parsed.options)
            return .create(textSource: textSource, input: createInput, gitSource: gitSource, dataDir: parsed.dataDir, json: parsed.json)
        case "update":
            guard let rawID = parsed.positionals.first else {
                throw CLIValidationError("Missing required <id> argument for 'update'.")
            }
            guard parsed.positionals.count == 1 else {
                throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'update'.")
            }
            let id = try SnippetFilterParser.normalizeSnippetID(rawID)
            let patch = try parseUpdateOptions(parsed.options)
            return .update(id: id, patch: patch, dataDir: parsed.dataDir, json: parsed.json)
        case "note":
            guard let rawID = parsed.positionals.first else {
                throw CLIValidationError("Missing required <id> argument for 'note'.")
            }
            guard parsed.positionals.count == 1 else {
                throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'note'.")
            }
            let id = try SnippetFilterParser.normalizeSnippetID(rawID)
            let (textSource, author) = try parseNoteOptions(parsed.options)
            return .note(id: id, textSource: textSource, author: author, dataDir: parsed.dataDir, json: parsed.json)
        case "archive":
            let id = try parseSingleIDArguments(parsed, subcommand: "archive")
            return .archive(id: id, dataDir: parsed.dataDir, json: parsed.json)
        case "delete":
            return try parseDeleteCommand(parsed)
        case "place":
            return try parsePlaceCommand(parsed)
        case "link":
            return try parseLinkCommand(parsed)
        case "tensions":
            return try parseTensionsCommand(parsed)
        case "sleep", "triage-duplicates":
            return try parseSleepCommand(parsed, subcommand: subcommand)
        case "install-path":
            return try parseInstallPathCommand(parsed)
        case "mcp":
            guard parsed.positionals.isEmpty else {
                throw CLIValidationError("Unexpected argument '\(parsed.positionals[0])' for 'mcp'.")
            }
            guard parsed.options.isEmpty else {
                throw CLIValidationError("Unknown option '\(parsed.options[0].name)' for 'mcp'.")
            }
            return .mcp(dataDir: parsed.dataDir)
        default:
            throw CLIValidationError(
                "Unknown subcommand '\(subcommand)'. Expected one of: \(expectedSubcommandsList)."
            )
        }
    }

    private static func parseCreateOptions(
        _ options: [(name: String, value: String?)]
    ) throws -> (CLITextSource, SnippetCreateInput, GitSourceRequest?) {
        var inlineText: String?
        var sawStdin = false
        var title: String?
        var sessionTopic: String?
        var contextSummary: String?
        var keywords: [String] = []
        var tags: [String] = []
        var color: SnippetColor?
        var snippetRole: SnippetRole?
        var links: [SnippetLink] = []
        var stepIndex: Int?
        var turnIndex: Int?
        var role: MessageRole?
        var sourcePlatform = "agent"
        var sourceTitle: String?
        var sourceURL: String?
        var gitOptions: [String: String] = [:]

        for option in options {
            switch option.name {
            case "--text":
                guard inlineText == nil else {
                    throw CLIValidationError("Option '--text' may only be specified once.")
                }
                let raw = option.value ?? ""
                guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CLIValidationError("Missing required snippet text for '--text'.")
                }
                inlineText = raw
            case "--stdin":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--stdin' does not take a value.")
                }
                sawStdin = true
            case "--title":
                title = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--title")
            case "--session":
                sessionTopic = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--session")
            case "--context":
                contextSummary = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--context")
            case "--keywords":
                keywords.append(contentsOf: SnippetFilterParser.parseCommaSeparatedKeywords(option.value ?? ""))
            case "--tag":
                tags.append(try SnippetFilterParser.parseCustomTag(option.value ?? ""))
            case "--color":
                color = try SnippetFilterParser.parseColor(option.value ?? "")
            case "--snippet-role":
                snippetRole = try SnippetFilterParser.parseSnippetRole(option.value ?? "")
            case "--link":
                links.append(try SnippetFilterParser.parseLinkSpec(option.value ?? ""))
            case "--step-index":
                stepIndex = try SnippetFilterParser.parseNonNegativeInt(option.value ?? "", fieldName: "--step-index")
            case "--turn-index":
                turnIndex = try SnippetFilterParser.parseNonNegativeInt(option.value ?? "", fieldName: "--turn-index")
            case "--role":
                role = try SnippetFilterParser.parseMessageRole(option.value ?? "")
            case "--source":
                sourcePlatform = try SnippetFilterParser.parsePlatform(option.value ?? "")
            case "--source-title":
                sourceTitle = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--source-title")
            case "--source-url":
                sourceURL = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--source-url")
            case "--git-file", "--git-lines", "--git-root", "--git-commit":
                guard gitOptions[option.name] == nil else {
                    throw CLIValidationError("Option '\(option.name)' may only be specified once.")
                }
                gitOptions[option.name] = option.value ?? ""
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'create'.")
            }
        }

        if inlineText != nil && sawStdin {
            throw CLIValidationError("Specify either '--text' or '--stdin', not both.")
        }
        let textSource: CLITextSource
        let initialText: String
        if let inlineText {
            textSource = .inline(inlineText)
            initialText = inlineText
        } else if sawStdin {
            textSource = .stdin
            initialText = ""
        } else {
            throw CLIValidationError("Missing snippet text for 'create'. Pass '--text <markdown>' or '--stdin'.")
        }

        let gitSource: GitSourceRequest?
        if gitOptions.isEmpty {
            gitSource = nil
        } else {
            guard let file = gitOptions["--git-file"] else {
                throw CLIValidationError("Git source options require '--git-file'.")
            }
            guard sourceTitle == nil, sourceURL == nil else {
                throw CLIValidationError("Use '--git-file' separately from '--source-title' and '--source-url'.")
            }
            gitSource = try GitSourceRequest(
                file: file, root: gitOptions["--git-root"], commit: gitOptions["--git-commit"], lines: gitOptions["--git-lines"]
            )
        }

        let anchorCandidate = MessageAnchor(stepIndex: stepIndex, turnIndex: turnIndex, role: role)
        let messageAnchor: MessageAnchor? = anchorCandidate.isEmpty ? nil : anchorCandidate

        let input = SnippetCreateInput(
            text: initialText,
            title: title,
            sessionTopic: sessionTopic,
            contextSummary: contextSummary,
            keywords: keywords,
            tags: tags,
            color: color,
            role: snippetRole,
            links: links,
            sourcePlatform: sourcePlatform,
            sourceTitle: sourceTitle,
            sourceURL: sourceURL,
            messageAnchor: messageAnchor
        )
        return (textSource, input, gitSource)
    }

    private static func parseUpdateOptions(
        _ options: [(name: String, value: String?)]
    ) throws -> SnippetMetadataPatch {
        var title: String?
        var sessionTopic: String?
        var contextSummary: String?
        var keywords: [String]?
        var addTags: [String] = []
        var removeTags: [String] = []
        var color: SnippetColor?
        var sawClearColor = false
        var snippetRole: SnippetRole?
        var sawClearSnippetRole = false
        var sawArchive = false
        var sawUnarchive = false

        for option in options {
            switch option.name {
            case "--title":
                title = option.value ?? ""
            case "--session":
                sessionTopic = option.value ?? ""
            case "--context":
                contextSummary = option.value ?? ""
            case "--keywords":
                let parsed = SnippetFilterParser.parseCommaSeparatedKeywords(option.value ?? "")
                if var existing = keywords {
                    existing.append(contentsOf: parsed)
                    keywords = existing
                } else {
                    keywords = parsed
                }
            case "--add-tag":
                addTags.append(try SnippetFilterParser.parseCustomTag(option.value ?? ""))
            case "--remove-tag":
                removeTags.append(try SnippetFilterParser.parseCustomTag(option.value ?? ""))
            case "--color":
                color = try SnippetFilterParser.parseColor(option.value ?? "")
            case "--clear-color":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--clear-color' does not take a value.")
                }
                sawClearColor = true
            case "--snippet-role":
                snippetRole = try SnippetFilterParser.parseSnippetRole(option.value ?? "")
            case "--clear-snippet-role":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--clear-snippet-role' does not take a value.")
                }
                sawClearSnippetRole = true
            case "--archive":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--archive' does not take a value.")
                }
                sawArchive = true
            case "--unarchive":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--unarchive' does not take a value.")
                }
                sawUnarchive = true
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'update'.")
            }
        }

        if color != nil && sawClearColor {
            throw CLIValidationError("Specify either '--color' or '--clear-color', not both.")
        }
        if snippetRole != nil && sawClearSnippetRole {
            throw CLIValidationError("Specify either '--snippet-role' or '--clear-snippet-role', not both.")
        }
        if sawArchive && sawUnarchive {
            throw CLIValidationError("Specify either '--archive' or '--unarchive', not both.")
        }
        if color != nil || sawClearColor {
            SnippetFilterParser.replaceColorTags(setting: color, addTags: &addTags, removeTags: &removeTags)
        }
        if snippetRole != nil || sawClearSnippetRole {
            SnippetFilterParser.replaceRoleTags(setting: snippetRole, addTags: &addTags, removeTags: &removeTags)
        }
        let archived: Bool? = sawArchive ? true : (sawUnarchive ? false : nil)
        let patch = SnippetMetadataPatch(
            title: title,
            sessionTopic: sessionTopic,
            contextSummary: contextSummary,
            keywords: keywords,
            addTags: addTags,
            removeTags: removeTags,
            archived: archived
        )
        guard !patch.isEmpty else {
            throw CLIValidationError("Specify at least one update flag for 'update'.")
        }
        return patch
    }

    private static func parseNoteOptions(
        _ options: [(name: String, value: String?)]
    ) throws -> (CLITextSource, String?) {
        var inlineText: String?
        var sawStdin = false
        var author: String?

        for option in options {
            switch option.name {
            case "--text":
                guard inlineText == nil else {
                    throw CLIValidationError("Option '--text' may only be specified once.")
                }
                let raw = option.value ?? ""
                guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CLIValidationError("Missing required note text for '--text'.")
                }
                inlineText = raw
            case "--stdin":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--stdin' does not take a value.")
                }
                sawStdin = true
            case "--author":
                author = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--author")
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'note'.")
            }
        }

        if inlineText != nil && sawStdin {
            throw CLIValidationError("Specify either '--text' or '--stdin', not both.")
        }
        if let inlineText {
            return (.inline(inlineText), author)
        }
        if sawStdin {
            return (.stdin, author)
        }
        throw CLIValidationError("Missing note text for 'note'. Pass '--text <markdown>' or '--stdin'.")
    }

    private static func parsePlaceCommand(_ parsed: TokenizedArgs) throws -> CLICommand {
        guard let action = parsed.positionals.first else {
            throw CLIValidationError("Missing place action. Expected one of: list, add.")
        }
        guard parsed.positionals.count == 1 else {
            throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'place \(action)'.")
        }
        switch action {
        case "list":
            var includeArchived = false
            var fresh = false
            for option in parsed.options {
                switch option.name {
                case "--all":
                    guard option.value == nil else {
                        throw CLIValidationError("Option '--all' does not take a value.")
                    }
                    includeArchived = true
                case "--fresh":
                    guard option.value == nil else {
                        throw CLIValidationError("Option '--fresh' does not take a value.")
                    }
                    fresh = true
                default:
                    throw CLIValidationError("Unknown option '\(option.name)' for 'place list'.")
                }
            }
            return .placeList(includeArchived: includeArchived, fresh: fresh, dataDir: parsed.dataDir, json: parsed.json)
        case "add":
            return .placeAdd(place: try parsePlaceAddOptions(parsed.options), dataDir: parsed.dataDir, json: parsed.json)
        default:
            throw CLIValidationError("Unknown place action '\(action)'. Expected one of: list, add.")
        }
    }

    private static func parsePlaceAddOptions(_ options: [(name: String, value: String?)]) throws -> PlaceRecord {
        var kind: PlaceKind?
        var slug: PlaceSlug?
        var title: String?
        var aliases: [String] = []
        var externalRef: String?
        var archived = false

        for option in options {
            let value = option.value ?? ""
            switch option.name {
            case "--kind":
                guard let parsed = PlaceKind(rawValue: value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                    throw CLIValidationError("Invalid place kind '\(value)'. Expected one of: project, topic, person.")
                }
                kind = parsed
            case "--slug":
                guard let parsed = PlaceSlug(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw CLIValidationError(
                        "Invalid place slug '\(value)'. Expected lowercase letters, digits and single hyphens (e.g. 'paper-02'), at most \(PlaceSlug.maxLength) characters."
                    )
                }
                slug = parsed
            case "--title":
                title = try SnippetFilterParser.normalizeNonEmpty(value, fieldName: "--title")
            case "--alias":
                aliases.append(try SnippetFilterParser.normalizeNonEmpty(value, fieldName: "--alias"))
            case "--ref":
                externalRef = try SnippetFilterParser.normalizeNonEmpty(value, fieldName: "--ref")
            case "--archived":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--archived' does not take a value.")
                }
                archived = true
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'place add'.")
            }
        }

        guard let kind else { throw CLIValidationError("Missing required --kind for 'place add'.") }
        guard let slug else { throw CLIValidationError("Missing required --slug for 'place add'.") }
        guard let title else { throw CLIValidationError("Missing required --title for 'place add'.") }
        return PlaceRecord(
            ref: PlaceRef(kind: kind, slug: slug),
            title: title,
            aliases: aliases,
            externalRef: externalRef,
            archived: archived
        )
    }

    private static func parseLinkCommand(_ parsed: TokenizedArgs) throws -> CLICommand {
        guard let action = parsed.positionals.first else {
            throw CLIValidationError("Missing link action. Expected one of: add, remove.")
        }
        guard parsed.positionals.count == 4 else {
            throw CLIValidationError("Expected: link \(action) <sourceId> <kind> <targetId>.")
        }
        let sourceID = try SnippetFilterParser.normalizeSnippetID(parsed.positionals[1])
        let kind = try SnippetFilterParser.parseLinkKind(parsed.positionals[2])
        let targetID = try SnippetFilterParser.normalizeSnippetID(parsed.positionals[3])
        switch action {
        case "add":
            var rationale: String?
            for option in parsed.options {
                guard option.name == "--rationale" else {
                    throw CLIValidationError("Unknown option '\(option.name)' for 'link add'.")
                }
                rationale = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--rationale")
            }
            return .linkAdd(
                sourceID: sourceID,
                kind: kind,
                targetID: targetID,
                rationale: rationale,
                dataDir: parsed.dataDir,
                json: parsed.json
            )
        case "remove":
            guard parsed.options.isEmpty else {
                throw CLIValidationError("Unknown option '\(parsed.options[0].name)' for 'link remove'.")
            }
            return .linkRemove(
                sourceID: sourceID,
                kind: kind,
                targetID: targetID,
                dataDir: parsed.dataDir,
                json: parsed.json
            )
        default:
            throw CLIValidationError("Unknown link action '\(action)'. Expected one of: add, remove.")
        }
    }

    private struct WindowOptions {
        private var window: String?
        private var hours: Double?

        mutating func parse(_ option: (name: String, value: String?)) throws -> Double? {
            if option.name == "--window" {
                window = option.value ?? ""
            } else {
                let raw = (option.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard let value = Double(raw) else {
                    throw CLIValidationError("Invalid --window-hours '\(raw)'. Expected a positive number.")
                }
                hours = value
            }
            return try SnippetFilterParser.resolveWindowHours(
                windowString: window, windowHoursNumber: hours, defaultHours: nil
            )
        }
    }

    private static func parseTensionsCommand(_ parsed: TokenizedArgs) throws -> CLICommand {
        guard parsed.positionals.isEmpty else {
            throw CLIValidationError("Unexpected argument '\(parsed.positionals[0])' for 'tensions'.")
        }
        var place: PlaceRef?
        var window = WindowOptions()
        var windowHours: Double?
        var kinds: Set<KnowledgeTensionKind> = []
        var fresh = false
        for option in parsed.options {
            switch option.name {
            case "--place":
                place = try SnippetFilterParser.parsePlaceRef(option.value ?? "")
            case "--window", "--window-hours":
                windowHours = try window.parse(option)
            case "--kind":
                kinds.insert(try SnippetFilterParser.parseTensionKind(option.value ?? ""))
            case "--fresh":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--fresh' does not take a value.")
                }
                fresh = true
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'tensions'.")
            }
        }
        return .tensions(
            place: place,
            windowHours: windowHours,
            kinds: kinds.isEmpty ? nil : kinds,
            fresh: fresh,
            dataDir: parsed.dataDir,
            json: parsed.json
        )
    }

    private static func parseSleepCommand(_ parsed: TokenizedArgs, subcommand: String) throws -> CLICommand {
        guard parsed.positionals.isEmpty else {
            throw CLIValidationError("Unexpected argument '\(parsed.positionals[0])' for '\(subcommand)'.")
        }

        var olderThanHours: Double?
        var similarityThreshold: Double?
        var maxClusterSize: Int?
        var sourceFilter: String?
        var includeArchived = false
        var sawApply = false
        var undoBatchID: String?
        var sawBatches = false

        for option in parsed.options {
            switch option.name {
            case "--older-than":
                guard olderThanHours == nil else {
                    throw CLIValidationError("Option '--older-than' may only be specified once.")
                }
                olderThanHours = try SnippetFilterParser.parseOlderThanHours(option.value ?? "")
            case "--threshold":
                guard similarityThreshold == nil else {
                    throw CLIValidationError("Option '--threshold' may only be specified once.")
                }
                similarityThreshold = try SnippetFilterParser.parseSleepThreshold(option.value ?? "")
            case "--max-cluster-size":
                guard maxClusterSize == nil else {
                    throw CLIValidationError("Option '--max-cluster-size' may only be specified once.")
                }
                maxClusterSize = try SnippetFilterParser.parseSleepClusterSize(option.value ?? "")
            case "--source":
                guard sourceFilter == nil else {
                    throw CLIValidationError("Option '--source' may only be specified once.")
                }
                sourceFilter = try SnippetFilterParser.parsePlatform(option.value ?? "")
            case "--include-archived":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--include-archived' does not take a value.")
                }
                guard !includeArchived else {
                    throw CLIValidationError("Option '--include-archived' may only be specified once.")
                }
                includeArchived = true
            case "--apply":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--apply' does not take a value.")
                }
                guard !sawApply else {
                    throw CLIValidationError("Option '--apply' may only be specified once.")
                }
                sawApply = true
            case "--undo":
                guard undoBatchID == nil else {
                    throw CLIValidationError("Option '--undo' may only be specified once.")
                }
                undoBatchID = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--undo batch id")
            case "--batches":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--batches' does not take a value.")
                }
                guard !sawBatches else {
                    throw CLIValidationError("Option '--batches' may only be specified once.")
                }
                sawBatches = true
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for '\(subcommand)'.")
            }
        }

        let modeCount = (sawApply ? 1 : 0) + (undoBatchID != nil ? 1 : 0) + (sawBatches ? 1 : 0)
        guard modeCount <= 1 else {
            throw CLIValidationError("Specify at most one of '--apply', '--undo', or '--batches' for '\(subcommand)'.")
        }

        let hasTriageFilters = olderThanHours != nil
            || similarityThreshold != nil
            || maxClusterSize != nil
            || sourceFilter != nil
            || includeArchived

        if let undoBatchID {
            guard !hasTriageFilters else {
                throw CLIValidationError("Option '--undo' cannot be combined with triage filter flags.")
            }
            return .sleep(action: .undo(batchID: undoBatchID), dataDir: parsed.dataDir, json: parsed.json)
        }
        if sawBatches {
            guard !hasTriageFilters else {
                throw CLIValidationError("Option '--batches' cannot be combined with triage filter flags.")
            }
            return .sleep(action: .batches, dataDir: parsed.dataDir, json: parsed.json)
        }
        if sawApply && includeArchived {
            throw CLIValidationError("Option '--include-archived' cannot be combined with '--apply'.")
        }

        let config = MemorySleepConfig(
            olderThanHours: olderThanHours ?? 72,
            similarityThreshold: similarityThreshold ?? 0.85,
            maxClusterSize: maxClusterSize ?? MemorySleepEngine.defaultMaxClusterSize,
            sourceFilter: sourceFilter,
            includeArchived: includeArchived
        )
        return .sleep(action: .triage(config: config, apply: sawApply), dataDir: parsed.dataDir, json: parsed.json)
    }

    private static func parseDeleteCommand(_ parsed: TokenizedArgs) throws -> CLICommand {
        guard let rawID = parsed.positionals.first else {
            throw CLIValidationError("Missing required <id> argument for 'delete'.")
        }
        guard parsed.positionals.count == 1 else {
            throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for 'delete'.")
        }
        let id = try SnippetFilterParser.normalizeSnippetID(rawID)
        var sawPrepare = false
        var sawYes = false
        var confirmToken: String?

        for option in parsed.options {
            switch option.name {
            case "--prepare":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--prepare' does not take a value.")
                }
                sawPrepare = true
            case "--yes":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--yes' does not take a value.")
                }
                sawYes = true
            case "--confirm-token":
                guard confirmToken == nil else {
                    throw CLIValidationError("Option '--confirm-token' may only be specified once.")
                }
                confirmToken = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--confirm-token")
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'delete'.")
            }
        }

        let modeCount = (sawPrepare ? 1 : 0) + (sawYes ? 1 : 0) + (confirmToken != nil ? 1 : 0)
        guard modeCount <= 1 else {
            throw CLIValidationError("Specify at most one of '--prepare', '--confirm-token', or '--yes' for 'delete'.")
        }

        let confirmation: CLIDeleteConfirmation
        if sawPrepare {
            confirmation = .prepare
        } else if sawYes {
            confirmation = .yes
        } else if let confirmToken {
            confirmation = .confirmToken(confirmToken)
        } else {
            confirmation = .none
        }
        return .delete(id: id, confirmation: confirmation, dataDir: parsed.dataDir, json: parsed.json)
    }

    private static func parseInstallPathCommand(_ parsed: TokenizedArgs) throws -> CLICommand {
        guard parsed.positionals.isEmpty else {
            throw CLIValidationError("Unexpected argument '\(parsed.positionals[0])' for 'install-path'.")
        }
        var targetDir: String?
        for option in parsed.options {
            switch option.name {
            case "--target-dir":
                guard targetDir == nil else {
                    throw CLIValidationError("Option '--target-dir' may only be specified once.")
                }
                targetDir = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--target-dir")
            default:
                throw CLIValidationError("Unknown option '\(option.name)' for 'install-path'.")
            }
        }
        return .installPath(targetDir: targetDir, dataDir: parsed.dataDir, json: parsed.json)
    }

    private static func parseSingleIDArguments(_ parsed: TokenizedArgs, subcommand: String) throws -> String {
        guard let rawID = parsed.positionals.first else {
            throw CLIValidationError("Missing required <id> argument for '\(subcommand)'.")
        }
        guard parsed.positionals.count == 1 else {
            throw CLIValidationError("Unexpected extra argument '\(parsed.positionals[1])' for '\(subcommand)'.")
        }
        guard parsed.options.isEmpty else {
            throw CLIValidationError("Unknown option '\(parsed.options[0].name)' for '\(subcommand)'.")
        }
        return try SnippetFilterParser.normalizeSnippetID(rawID)
    }

    private static func parseListOrSearchOptions(
        _ options: [(name: String, value: String?)],
        searchText: String?,
        defaultLimit: Int
    ) throws -> (query: SnippetQuery, maxExcerptChars: Int?) {
        var window = WindowOptions()
        var explicitWindowHours: Double?
        var hasExplicitWindow = false
        var conversationID: String?
        var status: SnippetStatusFilter = .active
        var sourcePlatform: String?
        var place: PlaceRef?
        var unplaced = false
        var color: SnippetColor?
        var snippetRole: SnippetRole?
        var hasLinks: Bool?
        var limit = defaultLimit
        var maxExcerptChars: Int?
        var fresh = false

        for option in options {
            switch option.name {
            case "--window", "--window-hours":
                explicitWindowHours = try window.parse(option)
                hasExplicitWindow = true
            case "--status":
                status = try SnippetFilterParser.parseStatus(option.value ?? "")
            case "--source":
                sourcePlatform = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--source platform")
            case "--conversation-id":
                conversationID = try SnippetFilterParser.normalizeNonEmpty(option.value ?? "", fieldName: "--conversation-id")
            case "--limit":
                limit = try SnippetFilterParser.parseLimit(option.value ?? "")
            case "--max-excerpt-chars":
                maxExcerptChars = try SnippetFilterParser.parseNonNegativeInt(option.value ?? "", fieldName: "--max-excerpt-chars")
            case "--place":
                place = try SnippetFilterParser.parsePlaceRef(option.value ?? "")
            case "--unplaced":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--unplaced' does not take a value.")
                }
                unplaced = true
            case "--color":
                color = try SnippetFilterParser.parseColor(option.value ?? "")
            case "--snippet-role":
                snippetRole = try SnippetFilterParser.parseSnippetRole(option.value ?? "")
            case "--has-links":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--has-links' does not take a value.")
                }
                hasLinks = true
            case "--fresh":
                guard option.value == nil else {
                    throw CLIValidationError("Option '--fresh' does not take a value.")
                }
                fresh = true
            default:
                throw CLIValidationError("Unknown option '\(option.name)'.")
            }
        }
        if place != nil && unplaced {
            throw CLIValidationError("Specify either '--place' or '--unplaced', not both.")
        }
        let windowHours = hasExplicitWindow
            ? explicitWindowHours
            : SnippetFilterParser.defaultWindowHours(
                place: place,
                searchText: searchText,
                conversationID: conversationID
            )

        let query = SnippetQuery(
            windowHours: windowHours,
            status: status,
            sourcePlatform: sourcePlatform,
            searchText: searchText,
            place: place,
            unplaced: unplaced,
            color: color,
            role: snippetRole,
            hasLinks: hasLinks,
            conversationID: conversationID,
            limit: limit,
            fresh: fresh
        )
        return (query, maxExcerptChars)
    }
}
