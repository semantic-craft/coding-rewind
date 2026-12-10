// SPDX-License-Identifier: MIT

import CodingRewindCore
import Darwin
import Foundation

public struct MCPServer: Sendable {
    public static let serverName = "coding-rewind"
    public static let serverVersion = CLIParser.versionString
    public static let maxLineBytes = 4 * 1024 * 1024
    public static let defaultProtocolVersion = "2024-11-05"
    public static let supportedProtocolVersions: Set<String> = [
        "2024-11-05",
        "2025-03-26",
        "2025-06-18"
    ]

    public static let mutatingToolNames: Set<String> = [
        "create_snippet",
        "update_snippet_metadata",
        "append_snippet_note",
        "archive_snippet",
        "upsert_place",
        "apply_knowledge_graph"
    ]

    private let repositoryProvider: @Sendable () throws -> any SnippetQuerying
    private let accessModeProvider: @Sendable () -> AIAccessMode
    private let now: @Sendable () -> Date
    private let onMutation: @Sendable () -> Void

    public init(
        repositoryProvider: @escaping @Sendable () throws -> any SnippetQuerying,
        accessModeProvider: @escaping @Sendable () -> AIAccessMode = { .readWrite },
        now: @escaping @Sendable () -> Date = Date.init,
        onMutation: @escaping @Sendable () -> Void = {}
    ) {
        self.repositoryProvider = repositoryProvider
        self.accessModeProvider = accessModeProvider
        self.now = now
        self.onMutation = onMutation
    }

    public func run(inputFD: Int32 = STDIN_FILENO, outputFD: Int32 = STDOUT_FILENO) async -> Int32 {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var discardingOversizedLine = false

        while true {
            let bytesRead = Darwin.read(inputFD, &chunk, chunk.count)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                return 1
            }
            if bytesRead == 0 {
                if discardingOversizedLine {
                    guard writeOversizedLineError(to: outputFD) else { return 1 }
                } else if !buffer.isEmpty {
                    guard await processLineData(buffer, outputFD: outputFD) else { return 1 }
                    buffer.removeAll()
                }
                return 0
            }

            var sliceStart = 0
            while sliceStart < bytesRead {
                if discardingOversizedLine {
                    if let relNewline = chunk[sliceStart..<bytesRead].firstIndex(of: 0x0A) {
                        discardingOversizedLine = false
                        sliceStart = relNewline + 1
                        guard writeOversizedLineError(to: outputFD) else { return 1 }
                    } else {
                        sliceStart = bytesRead
                    }
                    continue
                }

                if let relNewline = chunk[sliceStart..<bytesRead].firstIndex(of: 0x0A) {
                    let pieceCount = relNewline - sliceStart
                    if buffer.count + pieceCount > Self.maxLineBytes {
                        buffer.removeAll(keepingCapacity: false)
                        sliceStart = relNewline + 1
                        guard writeOversizedLineError(to: outputFD) else { return 1 }
                    } else {
                        buffer.append(contentsOf: chunk[sliceStart..<relNewline])
                        let lineData = buffer
                        buffer.removeAll(keepingCapacity: true)
                        sliceStart = relNewline + 1
                        guard await processLineData(lineData, outputFD: outputFD) else { return 1 }
                    }
                } else {
                    let pieceCount = bytesRead - sliceStart
                    if buffer.count + pieceCount > Self.maxLineBytes {
                        buffer.removeAll(keepingCapacity: false)
                        discardingOversizedLine = true
                    } else {
                        buffer.append(contentsOf: chunk[sliceStart..<bytesRead])
                    }
                    sliceStart = bytesRead
                }
            }
        }
    }

    public func handleLine(_ lineData: Data) async -> Data? {
        var trimmed = lineData
        while let last = trimmed.last, last == 0x0D || last == 0x0A {
            trimmed.removeLast()
        }
        if trimmed.count > Self.maxLineBytes {
            let errResponse = makeErrorResponse(id: .null, code: -32600, message: "Invalid Request")
            return try? JSONValue.encodeSingleLine(errResponse)
        }
        let lineString = String(decoding: trimmed, as: UTF8.self)
        if lineString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }

        let decoded: JSONValue
        do {
            decoded = try JSONValue.decode(from: trimmed)
        } catch {
            let errResponse = makeErrorResponse(id: .null, code: -32700, message: "Parse error")
            return try? JSONValue.encodeSingleLine(errResponse)
        }

        switch decoded {
        case .object(let object):
            guard let response = await handleMessageObject(object) else {
                return nil
            }
            return try? JSONValue.encodeSingleLine(response)
        case .array(let items):
            guard !items.isEmpty else {
                let errResponse = makeErrorResponse(id: .null, code: -32600, message: "Invalid Request")
                return try? JSONValue.encodeSingleLine(errResponse)
            }
            var responses: [JSONValue] = []
            for item in items {
                if case .object(let obj) = item {
                    if let resp = await handleMessageObject(obj) {
                        responses.append(resp)
                    }
                } else {
                    responses.append(makeErrorResponse(id: .null, code: -32600, message: "Invalid Request"))
                }
            }
            guard !responses.isEmpty else { return nil }
            return try? JSONValue.encodeSingleLine(.array(responses))
        default:
            let errResponse = makeErrorResponse(id: .null, code: -32600, message: "Invalid Request")
            return try? JSONValue.encodeSingleLine(errResponse)
        }
    }

    private func processLineData(_ lineData: Data, outputFD: Int32) async -> Bool {
        guard let responseData = await handleLine(lineData) else { return true }
        return CLIRunner.writeAll(responseData, to: outputFD)
    }

    private func writeOversizedLineError(to outputFD: Int32) -> Bool {
        let errResponse = makeErrorResponse(id: .null, code: -32600, message: "Invalid Request")
        guard let responseData = try? JSONValue.encodeSingleLine(errResponse) else { return true }
        return CLIRunner.writeAll(responseData, to: outputFD)
    }

    private func handleMessageObject(_ object: [String: JSONValue]) async -> JSONValue? {
        let hasID = object.keys.contains("id")
        let requestID = object["id"] ?? .null

        if hasID {
            switch requestID {
            case .string, .int, .double, .null:
                break
            case .bool, .array, .object:
                return makeErrorResponse(id: .null, code: -32600, message: "Invalid Request: invalid id type")
            }
        }

        guard case .string(let jsonrpc) = object["jsonrpc"], jsonrpc == "2.0",
              case .string(let method) = object["method"], !method.isEmpty else {
            return makeErrorResponse(id: hasID ? requestID : .null, code: -32600, message: "Invalid Request")
        }

        if !hasID {
            return nil
        }

        let params: [String: JSONValue]
        if let rawParams = object["params"] {
            switch rawParams {
            case .object(let dict):
                params = dict
            case .null:
                params = [:]
            default:
                return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: expected object")
            }
        } else {
            params = [:]
        }

        switch method {
        case "initialize":
            let requestedVersion: String?
            if case .string(let v) = params["protocolVersion"] {
                requestedVersion = v
            } else {
                requestedVersion = nil
            }
            let negotiatedVersion: String
            if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
                negotiatedVersion = requestedVersion
            } else {
                negotiatedVersion = Self.defaultProtocolVersion
            }
            return makeSuccessResponse(
                id: requestID,
                result: .object([
                    "protocolVersion": .string(negotiatedVersion),
                    "capabilities": .object([
                        "tools": .object([:])
                    ]),
                    "serverInfo": .object([
                        "name": .string(Self.serverName),
                        "version": .string(Self.serverVersion)
                    ])
                ])
            )

        case "ping":
            return makeSuccessResponse(id: requestID, result: .object([:]))

        case "tools/list":
            return makeSuccessResponse(
                id: requestID,
                result: .object([
                    "tools": .array(Self.toolDefinitions)
                ])
            )

        case "resources/list":
            return makeSuccessResponse(
                id: requestID,
                result: .object([
                    "resources": .array([])
                ])
            )

        case "resources/templates/list":
            return makeSuccessResponse(
                id: requestID,
                result: .object([
                    "resourceTemplates": .array([])
                ])
            )

        case "prompts/list":
            return makeSuccessResponse(
                id: requestID,
                result: .object([
                    "prompts": .array([])
                ])
            )

        case "tools/call":
            guard case .string(let toolName) = params["name"], !toolName.isEmpty else {
                return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: missing tool 'name'")
            }
            if Self.mutatingToolNames.contains(toolName) { onMutation() }
            let arguments: [String: JSONValue]
            if let rawArgs = params["arguments"] {
                switch rawArgs {
                case .object(let dict):
                    arguments = dict
                case .null:
                    arguments = [:]
                default:
                    return makeToolResultResponse(
                        id: requestID,
                        text: "Invalid tool arguments: expected a JSON object.",
                        isError: true
                    )
                }
            } else {
                arguments = [:]
            }
            let result = await executeTool(name: toolName, arguments: arguments)
            return makeToolResultResponse(id: requestID, text: result.text, isError: result.isError)

        default:
            return makeErrorResponse(id: requestID, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func executeTool(
        name: String,
        arguments: [String: JSONValue]
    ) async -> (text: String, isError: Bool) {
        do {
            if Self.mutatingToolNames.contains(name), accessModeProvider() == .readOnly {
                throw RewindError.aiWriteDisabled
            }

            let payload: any Encodable
            switch name {
            case "list_snippets", "search_snippets":
                let query = try Self.parseQuery(arguments, toolName: name)
                payload = try await repositoryProvider().listSnippets(query, now: now())
            case "get_snippet":
                let (id, includeContext) = try Self.parseGetArguments(arguments)
                payload = try await repositoryProvider().getSnippet(id: id, includeContext: includeContext, now: now())
            case "archive_snippet":
                let id = try Self.parseArchiveArguments(arguments)
                payload = try await repositoryProvider().archiveSnippet(id: id)
            case "create_snippet":
                let input = try Self.parseCreateArguments(arguments)
                payload = try await repositoryProvider().createSnippet(input, now: now())
            case "update_snippet_metadata":
                let (id, patch) = try Self.parseUpdateMetadataArguments(arguments)
                payload = try await repositoryProvider().updateSnippetMetadata(id: id, patch: patch, now: now())
            case "append_snippet_note":
                let (id, input) = try Self.parseAppendNoteArguments(arguments)
                payload = try await repositoryProvider().appendSnippetNote(id: id, input: input, now: now())
            case "list_places":
                try Self.rejectUnknownKeys(arguments, allowed: ["include_archived"], toolName: name)
                let includeArchived = try Self.parseOptionalBool(arguments, key: "include_archived") ?? false
                payload = try await repositoryProvider().listPlaces(includeArchived: includeArchived)
            case "upsert_place":
                let place = try Self.parsePlaceArguments(arguments)
                payload = try await repositoryProvider().upsertPlace(place)
            case "apply_knowledge_graph":
                let input = try Self.parseApplyKnowledgeGraphArguments(arguments)
                payload = try await repositoryProvider().applyKnowledgeGraph(input, now: now())
            case "list_knowledge_tensions":
                let (place, windowHours, kinds) = try Self.parseListKnowledgeTensionsArguments(arguments)
                payload = try await repositoryProvider().listKnowledgeTensions(
                    place: place,
                    windowHours: windowHours,
                    kinds: kinds,
                    now: now()
                )
            default:
                return ("Unknown tool '\(name)'. Supported tools: \(Self.toolNames.joined(separator: ", ")).", true)
            }
            return (try SnippetFormatter.encodePrettyJSON(payload), false)
        } catch {
            return (Self.describeError(error), true)
        }
    }

    private static func describeError(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            return desc
        }
        return String(describing: error)
    }

    private static func rejectUnknownKeys(_ arguments: [String: JSONValue], allowed: Set<String>, toolName: String) throws {
        for key in arguments.keys.sorted() where !allowed.contains(key) {
            throw CLIValidationError("Unknown argument '\(key)' for \(toolName).")
        }
    }

    private static func parseOptionalString(_ arguments: [String: JSONValue], key: String) throws -> String? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard case .string(let text) = raw else {
            throw CLIValidationError("Argument '\(key)' must be a string.")
        }
        return text
    }

    private static func parseRequiredString(_ arguments: [String: JSONValue], key: String) throws -> String {
        guard let raw = arguments[key], raw != .null else {
            throw CLIValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let text) = raw else {
            throw CLIValidationError("Argument '\(key)' must be a string.")
        }
        return try SnippetFilterParser.normalizeNonEmpty(text, fieldName: "'\(key)'")
    }

    private static func parseOptionalNumber(_ arguments: [String: JSONValue], key: String) throws -> Double? {
        guard let raw = arguments[key], raw != .null else { return nil }
        switch raw {
        case .int(let i):
            return Double(i)
        case .double(let d):
            return d
        default:
            throw CLIValidationError("Argument '\(key)' must be a number.")
        }
    }

    private static func parseOptionalInt(_ arguments: [String: JSONValue], key: String) throws -> Int? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard case .int(let i) = raw, let exact = Int(exactly: i) else {
            throw CLIValidationError("Argument '\(key)' must be an integer.")
        }
        return exact
    }

    private static func parseOptionalBool(_ arguments: [String: JSONValue], key: String) throws -> Bool? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard case .bool(let b) = raw else {
            throw CLIValidationError("Argument '\(key)' must be a boolean.")
        }
        return b
    }

    private static func resolveWindowHours(
        windowString: String?,
        windowHoursNumber: Double?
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
        return 72.0
    }

    private static func parseQuery(_ arguments: [String: JSONValue], toolName: String) throws -> SnippetQuery {
        let isSearch = toolName == "search_snippets"
        let allowed = Set(queryProperties.keys)
        try rejectUnknownKeys(arguments, allowed: isSearch ? allowed.union(["query"]) : allowed, toolName: toolName)
        let queryText = isSearch ? try parseRequiredString(arguments, key: "query") : nil
        let windowHours = try resolveWindowHours(
            windowString: parseOptionalString(arguments, key: "window"),
            windowHoursNumber: parseOptionalNumber(arguments, key: "window_hours")
        )
        let place = try parseOptionalString(arguments, key: "place").map(SnippetFilterParser.parsePlaceRef)
        let unplaced = try parseOptionalBool(arguments, key: "unplaced") ?? false
        if place != nil && unplaced {
            throw CLIValidationError("Specify either 'place' or 'unplaced', not both.")
        }
        let source = try parseOptionalString(arguments, key: "source")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return try SnippetQuery(
            windowHours: windowHours,
            status: parseOptionalString(arguments, key: "status").map(SnippetFilterParser.parseStatus) ?? .active,
            sourcePlatform: source?.isEmpty == false ? source : nil,
            searchText: queryText,
            place: place,
            unplaced: unplaced,
            color: parseOptionalString(arguments, key: "color").map(SnippetFilterParser.parseColor),
            role: parseOptionalString(arguments, key: "snippet_role").map(SnippetFilterParser.parseSnippetRole),
            hasLinks: parseOptionalBool(arguments, key: "has_links"),
            conversationID: parseOptionalString(arguments, key: "conversation_id"),
            limit: parseOptionalInt(arguments, key: "limit").map(SnippetFilterParser.validateLimit) ?? (isSearch ? 20 : 50)
        )
    }

    private static func parsePlaceArguments(_ arguments: [String: JSONValue]) throws -> PlaceRecord {
        try rejectUnknownKeys(arguments, allowed: Set(placeProperties.keys), toolName: "upsert_place")
        let kind = try parseRequiredString(arguments, key: "kind").lowercased()
        let slug = try parseRequiredString(arguments, key: "slug")
        guard let kind = PlaceKind(rawValue: kind), let slug = PlaceSlug(slug) else {
            throw CLIValidationError("Invalid place kind or slug. Expected project, topic or person and a lowercase kebab-case slug.")
        }
        return try PlaceRecord(
            ref: PlaceRef(kind: kind, slug: slug),
            title: parseRequiredString(arguments, key: "title"),
            aliases: parseOptionalStringArray(arguments, key: "aliases") ?? [],
            externalRef: parseOptionalString(arguments, key: "external_ref"),
            archived: parseOptionalBool(arguments, key: "archived") ?? false
        )
    }

    private static func parseGetArguments(_ arguments: [String: JSONValue]) throws -> (id: String, includeContext: Bool) {
        try rejectUnknownKeys(
            arguments,
            allowed: ["id", "include_context"],
            toolName: "get_snippet"
        )
        let rawID = try parseRequiredString(arguments, key: "id")
        let id = try SnippetFilterParser.normalizeSnippetID(rawID)
        let includeContext = try parseOptionalBool(arguments, key: "include_context") ?? true
        return (id, includeContext)
    }

    private static func parseArchiveArguments(_ arguments: [String: JSONValue]) throws -> String {
        try rejectUnknownKeys(
            arguments,
            allowed: ["id"],
            toolName: "archive_snippet"
        )
        let rawID = try parseRequiredString(arguments, key: "id")
        return try SnippetFilterParser.normalizeSnippetID(rawID)
    }

    private static func parseRequiredVerbatimString(_ arguments: [String: JSONValue], key: String) throws -> String {
        guard let raw = arguments[key], raw != .null else {
            throw CLIValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let text) = raw else {
            throw CLIValidationError("Argument '\(key)' must be a string.")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIValidationError("Missing required '\(key)'.")
        }
        return text
    }

    private static func parseOptionalStringArray(_ arguments: [String: JSONValue], key: String) throws -> [String]? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard case .array(let items) = raw else {
            throw CLIValidationError("Argument '\(key)' must be an array of strings.")
        }
        var out: [String] = []
        out.reserveCapacity(items.count)
        for item in items {
            guard case .string(let s) = item else {
                throw CLIValidationError("Argument '\(key)' must be an array of strings.")
            }
            out.append(s)
        }
        return out
    }

    private static func parseCreateArguments(_ arguments: [String: JSONValue]) throws -> SnippetCreateInput {
        try rejectUnknownKeys(
            arguments,
            allowed: [
                "text",
                "title",
                "session_topic",
                "context_summary",
                "keywords",
                "tags",
                "source",
                "source_title",
                "source_url", "color", "snippet_role", "links", "step_index", "turn_index", "role"
            ],
            toolName: "create_snippet"
        )
        let text = try parseRequiredVerbatimString(arguments, key: "text")
        let title = try parseOptionalString(arguments, key: "title")
        let sessionTopic = try parseOptionalString(arguments, key: "session_topic")
        let contextSummary = try parseOptionalString(arguments, key: "context_summary")
        let rawKeywords = try parseOptionalStringArray(arguments, key: "keywords") ?? []
        let keywords = rawKeywords.flatMap(SnippetFilterParser.parseCommaSeparatedKeywords)
        let rawTags = try parseOptionalStringArray(arguments, key: "tags") ?? []
        let tags = try rawTags.map(SnippetFilterParser.parseCustomTag)

        let sourcePlatform: String
        if let rawSource = try parseOptionalString(arguments, key: "source"),
           !rawSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourcePlatform = try SnippetFilterParser.parsePlatform(rawSource)
        } else {
            sourcePlatform = "agent"
        }

        let sourceTitle = try parseOptionalString(arguments, key: "source_title")
        let sourceURL = try parseOptionalString(arguments, key: "source_url")

        let color = try parseOptionalString(arguments, key: "color").map(SnippetFilterParser.parseColor)
        let snippetRole = try parseOptionalString(arguments, key: "snippet_role").map(SnippetFilterParser.parseSnippetRole)
        let links = try parseOptionalCreateLinks(arguments, key: "links")
        let stepIndex = try parseOptionalInt(arguments, key: "step_index").map {
            try SnippetFilterParser.parseNonNegativeInt(String($0), fieldName: "step_index")
        }
        let turnIndex = try parseOptionalInt(arguments, key: "turn_index").map {
            try SnippetFilterParser.parseNonNegativeInt(String($0), fieldName: "turn_index")
        }
        let role = try parseOptionalString(arguments, key: "role").map(SnippetFilterParser.parseMessageRole)

        return SnippetCreateInput(
            text: text,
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
            messageAnchor: MessageAnchor(stepIndex: stepIndex, turnIndex: turnIndex, role: role)
        )
    }

    private static func parseUpdateMetadataArguments(
        _ arguments: [String: JSONValue]
    ) throws -> (id: String, patch: SnippetMetadataPatch) {
        try rejectUnknownKeys(
            arguments,
            allowed: [
                "id",
                "title",
                "session_topic",
                "context_summary",
                "keywords",
                "add_tags",
                "remove_tags",
                "archived", "color", "clear_color", "snippet_role", "clear_snippet_role"
            ],
            toolName: "update_snippet_metadata"
        )
        let rawID = try parseRequiredString(arguments, key: "id")
        let id = try SnippetFilterParser.normalizeSnippetID(rawID)
        let title = try parseOptionalString(arguments, key: "title")
        let sessionTopic = try parseOptionalString(arguments, key: "session_topic")
        let contextSummary = try parseOptionalString(arguments, key: "context_summary")
        let keywords = try parseOptionalStringArray(arguments, key: "keywords").map {
            $0.flatMap(SnippetFilterParser.parseCommaSeparatedKeywords)
        }
        var addTags = try (parseOptionalStringArray(arguments, key: "add_tags") ?? [])
            .map(SnippetFilterParser.parseCustomTag)
        var removeTags = try (parseOptionalStringArray(arguments, key: "remove_tags") ?? [])
            .map(SnippetFilterParser.parseCustomTag)
        let archived = try parseOptionalBool(arguments, key: "archived")

        let color = try parseOptionalString(arguments, key: "color").map(SnippetFilterParser.parseColor)
        let clearColor = try parseOptionalBool(arguments, key: "clear_color") ?? false
        if color != nil && clearColor {
            throw CLIValidationError("Specify either 'color' or 'clear_color', not both.")
        }
        if color != nil || clearColor {
            SnippetFilterParser.replaceColorTags(setting: color, addTags: &addTags, removeTags: &removeTags)
        }
        let snippetRole = try parseOptionalString(arguments, key: "snippet_role").map(SnippetFilterParser.parseSnippetRole)
        let clearSnippetRole = try parseOptionalBool(arguments, key: "clear_snippet_role") ?? false
        if snippetRole != nil && clearSnippetRole {
            throw CLIValidationError("Specify either 'snippet_role' or 'clear_snippet_role', not both.")
        }
        if snippetRole != nil || clearSnippetRole {
            SnippetFilterParser.replaceRoleTags(setting: snippetRole, addTags: &addTags, removeTags: &removeTags)
        }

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
            throw CLIValidationError(
                "At least one metadata field, tag update, or archived flag must be provided for update_snippet_metadata."
            )
        }
        return (id, patch)
    }

    private static func parseAppendNoteArguments(
        _ arguments: [String: JSONValue]
    ) throws -> (id: String, input: SnippetNoteInput) {
        try rejectUnknownKeys(
            arguments,
            allowed: ["id", "note", "author"],
            toolName: "append_snippet_note"
        )
        let rawID = try parseRequiredString(arguments, key: "id")
        let id = try SnippetFilterParser.normalizeSnippetID(rawID)
        let note = try parseRequiredVerbatimString(arguments, key: "note")
        let author = try parseOptionalString(arguments, key: "author")
        return (id, SnippetNoteInput(note: note, author: author))
    }

    private static func parseOptionalCreateLinks(
        _ arguments: [String: JSONValue],
        key: String
    ) throws -> [SnippetLink] {
        guard let raw = arguments[key], raw != .null else { return [] }
        guard case .array(let items) = raw else {
            throw CLIValidationError("Argument '\(key)' must be an array of link objects.")
        }
        var links: [SnippetLink] = []
        links.reserveCapacity(items.count)
        for item in items {
            guard case .object(let dict) = item else {
                throw CLIValidationError("Each entry in '\(key)' must be an object with 'target_id' and 'kind'.")
            }
            try rejectUnknownKeys(dict, allowed: ["target_id", "kind", "rationale"], toolName: "create_snippet.links")
            let targetID = try SnippetFilterParser.normalizeSnippetID(parseRequiredString(dict, key: "target_id"))
            let kind = try SnippetFilterParser.parseLinkKind(parseRequiredString(dict, key: "kind"))
            let rationale = try parseOptionalString(dict, key: "rationale")
            links.append(SnippetLink(kind: kind, targetID: targetID, rationale: rationale))
        }
        return links
    }

    private static func parseApplyKnowledgeGraphArguments(
        _ arguments: [String: JSONValue]
    ) throws -> KnowledgeGraphApplyInput {
        try rejectUnknownKeys(
            arguments,
            allowed: ["set_roles", "add_links", "remove_links"],
            toolName: "apply_knowledge_graph"
        )
        var setRoles: [KnowledgeRoleAssignment] = []
        if let rawRoles = arguments["set_roles"], rawRoles != .null {
            guard case .array(let items) = rawRoles else {
                throw CLIValidationError("Argument 'set_roles' must be an array of objects.")
            }
            for item in items {
                guard case .object(let dict) = item else {
                    throw CLIValidationError("Each entry in 'set_roles' must be an object with 'clip_id' and 'role'.")
                }
                try rejectUnknownKeys(dict, allowed: ["clip_id", "role"], toolName: "apply_knowledge_graph.set_roles")
                let clipID = try SnippetFilterParser.normalizeSnippetID(parseRequiredString(dict, key: "clip_id"))
                let role = try parseOptionalString(dict, key: "role").map(SnippetFilterParser.parseSnippetRole)
                setRoles.append(KnowledgeRoleAssignment(clipID: clipID, role: role))
            }
        }

        var addLinks: [KnowledgeLinkAddition] = []
        if let rawAdd = arguments["add_links"], rawAdd != .null {
            guard case .array(let items) = rawAdd else {
                throw CLIValidationError("Argument 'add_links' must be an array of objects.")
            }
            for item in items {
                guard case .object(let dict) = item else {
                    throw CLIValidationError("Each entry in 'add_links' must be an object.")
                }
                try rejectUnknownKeys(
                    dict,
                    allowed: ["source_id", "target_id", "kind", "rationale"],
                    toolName: "apply_knowledge_graph.add_links"
                )
                let sourceID = try SnippetFilterParser.normalizeSnippetID(parseRequiredString(dict, key: "source_id"))
                let targetID = try SnippetFilterParser.normalizeSnippetID(parseRequiredString(dict, key: "target_id"))
                let kind = try SnippetFilterParser.parseLinkKind(parseRequiredString(dict, key: "kind"))
                let rationale = try parseOptionalString(dict, key: "rationale")
                addLinks.append(KnowledgeLinkAddition(sourceID: sourceID, targetID: targetID, kind: kind, rationale: rationale))
            }
        }

        var removeLinks: [KnowledgeLinkRemoval] = []
        if let rawRemove = arguments["remove_links"], rawRemove != .null {
            guard case .array(let items) = rawRemove else {
                throw CLIValidationError("Argument 'remove_links' must be an array of objects.")
            }
            for item in items {
                guard case .object(let dict) = item else {
                    throw CLIValidationError("Each entry in 'remove_links' must be an object.")
                }
                try rejectUnknownKeys(
                    dict,
                    allowed: ["source_id", "target_id", "kind"],
                    toolName: "apply_knowledge_graph.remove_links"
                )
                let sourceID = try SnippetFilterParser.normalizeSnippetID(parseRequiredString(dict, key: "source_id"))
                let targetID = try SnippetFilterParser.normalizeSnippetID(parseRequiredString(dict, key: "target_id"))
                let kind = try SnippetFilterParser.parseLinkKind(parseRequiredString(dict, key: "kind"))
                removeLinks.append(KnowledgeLinkRemoval(sourceID: sourceID, targetID: targetID, kind: kind))
            }
        }

        let input = KnowledgeGraphApplyInput(setRoles: setRoles, addLinks: addLinks, removeLinks: removeLinks)
        guard !input.isEmpty else {
            throw CLIValidationError(
                "Provide at least one entry in 'set_roles', 'add_links', or 'remove_links' for apply_knowledge_graph."
            )
        }
        return input
    }

    private static func parseListKnowledgeTensionsArguments(
        _ arguments: [String: JSONValue]
    ) throws -> (place: PlaceRef?, windowHours: Double?, kinds: Set<KnowledgeTensionKind>?) {
        try rejectUnknownKeys(
            arguments,
            allowed: ["place", "window", "window_hours", "kinds"],
            toolName: "list_knowledge_tensions"
        )
        let place = try parseOptionalString(arguments, key: "place").map(SnippetFilterParser.parsePlaceRef)
        let windowString = try parseOptionalString(arguments, key: "window")
        let windowHoursNumber = try parseOptionalNumber(arguments, key: "window_hours")
        let windowHours: Double?
        if windowString == nil && windowHoursNumber == nil {
            windowHours = nil
        } else {
            windowHours = try resolveWindowHours(windowString: windowString, windowHoursNumber: windowHoursNumber)
        }
        let rawKinds = try parseOptionalStringArray(arguments, key: "kinds")
        let kinds: Set<KnowledgeTensionKind>?
        if let rawKinds, !rawKinds.isEmpty {
            kinds = Set(try rawKinds.map(SnippetFilterParser.parseTensionKind))
        } else {
            kinds = nil
        }
        return (place, windowHours, kinds)
    }

    private func makeSuccessResponse(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ])
    }

    private func makeErrorResponse(id: JSONValue, code: Int64, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message)
            ])
        ])
    }

    private func makeToolResultResponse(id: JSONValue, text: String, isError: Bool) -> JSONValue {
        makeSuccessResponse(
            id: id,
            result: .object([
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(text)
                    ])
                ]),
                "isError": .bool(isError)
            ])
        )
    }

    private static let colorProperty = JSONValue.object([
        "type": .string("string"),
        "enum": .array(SnippetColor.allCases.map { .string($0.rawValue) })
    ])

    private static let snippetRoleProperty = JSONValue.object([
        "type": .string("string"),
        "enum": .array(SnippetRole.allCases.map { .string($0.rawValue) }),
        "description": .string("Optional epistemic role tag (#role/question, #role/claim, #role/evidence, or #role/decision).")
    ])

    private static let linkKindProperty = JSONValue.object([
        "type": .string("string"),
        "enum": .array(SnippetLinkKind.allCases.map { .string($0.rawValue) })
    ])

    private static let queryProperties: [String: JSONValue] = [
        "window": .object(["type": .string("string"), "description": .string("Time window such as 72h (default), 168h, or all.")]),
        "window_hours": .object(["type": .string("number"), "exclusiveMinimum": .int(0)]),
        "status": .object([
            "type": .string("string"),
            "enum": .array(SnippetStatusFilter.allCases.map { .string($0.rawValue) }),
            "default": .string("active")
        ]),
        "source": .object(["type": .string("string")]),
        "limit": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(500)]),
        "place": .object(["type": .string("string"), "description": .string("Place tag in kind/slug form.")]),
        "unplaced": .object(["type": .string("boolean"), "description": .string("Only ready or archived snippets without a place.")]),
        "color": colorProperty,
        "snippet_role": snippetRoleProperty,
        "has_links": .object(["type": .string("boolean"), "description": .string("Filter by whether the snippet declares outgoing knowledge links.")]),
        "conversation_id": .object(["type": .string("string"), "description": .string("Antigravity or DSH conversation ID.")])
    ]

    private static let placeProperties: [String: JSONValue] = [
        "kind": .object(["type": .string("string"), "enum": .array(PlaceKind.allCases.map { .string($0.rawValue) })]),
        "slug": .object(["type": .string("string"), "minLength": .int(1), "maxLength": .int(Int64(PlaceSlug.maxLength))]),
        "title": .object(["type": .string("string"), "minLength": .int(1)]),
        "aliases": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
        "external_ref": .object(["type": .string("string")]),
        "archived": .object(["type": .string("boolean")])
    ]

    private static func tool(
        _ name: String, _ description: String, properties: [String: JSONValue],
        required: [String] = [], readOnly: Bool = true
    ) -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": .bool(false)
            ]),
            "annotations": .object([
                "readOnlyHint": .bool(readOnly),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true)
            ])
        ])
    }

    private static let toolNames = toolDefinitions.compactMap { definition -> String? in
        guard case .object(let object) = definition, case .string(let name) = object["name"] else { return nil }
        return name
    }

    public static let toolDefinitions: [JSONValue] = [
        tool(
            "list_snippets",
            "List snippets with original text and provenance. Defaults to 50 active snippets from the last 72h. Use window all and status all to include older and archived history.",
            properties: queryProperties
        ),
        tool(
            "search_snippets",
            "Match every whitespace-separated term across snippet metadata, place aliases, and verbatim text, ranked by relevance. Defaults to 20 active snippets from the last 72h.",
            properties: queryProperties.merging(["query": .object(["type": .string("string"), "minLength": .int(1)])]) { _, new in new },
            required: ["query"]
        ),
        .object([
            "name": .string("get_snippet"),
            "description": .string(
                "Fetch a single Coding Rewind snippet by ID (\"<id>\" or \"memos/<id>\"), returning full SnippetRecord JSON including verbatimText, metadata headers, tags, sourceURL, notes, and optional conversationContext."
            ),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "minLength": .int(1),
                        "description": .string("Snippet ID (\"<id>\" or \"memos/<id>\").")
                    ]),
                    "include_context": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to fetch and include captured conversation context (default true).")
                    ])
                ]),
                "required": .array([.string("id")]),
                "additionalProperties": .bool(false)
            ]),
            "annotations": .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true)
            ])
        ]),
        .object([
            "name": .string("archive_snippet"),
            "description": .string(
                "Mark a Coding Rewind snippet as #rewind/synthesized on Memos while preserving 100% verbatim Markdown text intact."
            ),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "minLength": .int(1),
                        "description": .string("Snippet ID (\"<id>\" or \"memos/<id>\") to archive.")
                    ])
                ]),
                "required": .array([.string("id")]),
                "additionalProperties": .bool(false)
            ]),
            "annotations": .object([
                "readOnlyHint": .bool(false),
                "idempotentHint": .bool(true),
                "destructiveHint": .bool(false)
            ])
        ]),
        .object([
            "name": .string("create_snippet"),
            "description": .string(
                "Create a new Coding Rewind snippet (default #source/agent) to stash a synthesized outline, draft, or highlight back into Coding Rewind with optional structured headers and custom tags."
            ),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "color": colorProperty,
                    "snippet_role": snippetRoleProperty,
                    "links": .object([
                        "type": .string("array"),
                        "description": .string("Optional directed knowledge links from this new snippet to existing clip IDs (e.g. derives-from or answers)."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "target_id": .object(["type": .string("string"), "minLength": .int(1)]),
                                "kind": linkKindProperty,
                                "rationale": .object(["type": .string("string")])
                            ]),
                            "required": .array([.string("target_id"), .string("kind")]),
                            "additionalProperties": .bool(false)
                        ])
                    ]),
                    "step_index": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "turn_index": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "role": .object(["type": .string("string"), "enum": .array([.string("user"), .string("assistant")])]),
                    "text": .object([
                        "type": .string("string"),
                        "minLength": .int(1),
                        "description": .string("Verbatim Markdown content to save.")
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Optional concise title header. Providing any metadata header emits #rewind/ready directly.")
                    ]),
                    "session_topic": .object([
                        "type": .string("string"),
                        "description": .string("Optional session or topic header.")
                    ]),
                    "context_summary": .object([
                        "type": .string("string"),
                        "description": .string("Optional 1-2 sentence context summary header.")
                    ]),
                    "keywords": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional topic keywords.")
                    ]),
                    "tags": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional custom #tag names (excluding reserved rewind/* and source/*).")
                    ]),
                    "source": .object([
                        "type": .string("string"),
                        "description": .string("Optional source platform token (default \"agent\").")
                    ]),
                    "source_title": .object([
                        "type": .string("string"),
                        "description": .string("Optional provenance display title (default \"AI Synthesis\").")
                    ]),
                    "source_url": .object([
                        "type": .string("string"),
                        "description": .string("Optional provenance link (e.g. conversation://<id> or https://...).")
                    ])
                ]),
                "required": .array([.string("text")]),
                "additionalProperties": .bool(false)
            ]),
            "annotations": .object([
                "readOnlyHint": .bool(false),
                "idempotentHint": .bool(false),
                "destructiveHint": .bool(false)
            ])
        ]),
        .object([
            "name": .string("update_snippet_metadata"),
            "description": .string(
                "Update a snippet's top metadata headers (title, session_topic, context_summary, keywords), custom tags, or archived status without modifying verbatimText."
            ),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "color": colorProperty,
                    "clear_color": .object(["type": .string("boolean")]),
                    "snippet_role": snippetRoleProperty,
                    "clear_snippet_role": .object(["type": .string("boolean")]),
                    "id": .object([
                        "type": .string("string"),
                        "minLength": .int(1),
                        "description": .string("Snippet ID (\"<id>\" or \"memos/<id>\").")
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Updated title header (pass empty string to clear).")
                    ]),
                    "session_topic": .object([
                        "type": .string("string"),
                        "description": .string("Updated session topic header (pass empty string to clear).")
                    ]),
                    "context_summary": .object([
                        "type": .string("string"),
                        "description": .string("Updated context summary header (pass empty string to clear).")
                    ]),
                    "keywords": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Replacement keywords list.")
                    ]),
                    "add_tags": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Custom tags to add to line 1.")
                    ]),
                    "remove_tags": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Custom tags to remove from line 1.")
                    ]),
                    "archived": .object([
                        "type": .string("boolean"),
                        "description": .string("true marks #rewind/synthesized; false unarchives back to active (#rewind/ready or #rewind/pending).")
                    ])
                ]),
                "required": .array([.string("id")]),
                "additionalProperties": .bool(false)
            ]),
            "annotations": .object([
                "readOnlyHint": .bool(false),
                "idempotentHint": .bool(true),
                "destructiveHint": .bool(false)
            ])
        ]),
        .object([
            "name": .string("append_snippet_note"),
            "description": .string(
                "Attach a private Markdown note/conclusion (<!-- rewind-note-v1 -->) to an existing snippet by ID while keeping verbatimText untouched."
            ),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "minLength": .int(1),
                        "description": .string("Target snippet ID (\"<id>\" or \"memos/<id>\").")
                    ]),
                    "note": .object([
                        "type": .string("string"),
                        "minLength": .int(1),
                        "description": .string("Markdown note or conclusion to attach.")
                    ]),
                    "author": .object([
                        "type": .string("string"),
                        "description": .string("Optional single-line author label (default \"agent\").")
                    ])
                ]),
                "required": .array([.string("id"), .string("note")]),
                "additionalProperties": .bool(false)
            ]),
            "annotations": .object([
                "readOnlyHint": .bool(false),
                "idempotentHint": .bool(false),
                "destructiveHint": .bool(false)
            ])
        ]),
        tool(
            "list_places", "List the place vocabulary. Archived places are excluded by default.",
            properties: ["include_archived": .object(["type": .string("boolean"), "default": .bool(false)])]
        ),
        tool(
            "upsert_place", "Create or update a private place memo by kind and slug.",
            properties: placeProperties, required: ["kind", "slug", "title"], readOnly: false
        ),
        tool(
            "apply_knowledge_graph",
            "Atomically validate and apply epistemic roles (#role/question|claim|evidence|decision) and directed links (supports, contradicts, answers, supersedes, derives-from) across existing snippets without modifying verbatimText. Rejects unknown clip IDs and self-links.",
            properties: [
                "set_roles": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "clip_id": .object(["type": .string("string"), "minLength": .int(1)]),
                            "role": .object([
                                "type": .array([.string("string"), .string("null")]),
                                "enum": .array(SnippetRole.allCases.map { .string($0.rawValue) } + [.null])
                            ])
                        ]),
                        "required": .array([.string("clip_id")]),
                        "additionalProperties": .bool(false)
                    ])
                ]),
                "add_links": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "source_id": .object(["type": .string("string"), "minLength": .int(1)]),
                            "target_id": .object(["type": .string("string"), "minLength": .int(1)]),
                            "kind": linkKindProperty,
                            "rationale": .object(["type": .string("string")])
                        ]),
                        "required": .array([.string("source_id"), .string("target_id"), .string("kind")]),
                        "additionalProperties": .bool(false)
                    ])
                ]),
                "remove_links": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "source_id": .object(["type": .string("string"), "minLength": .int(1)]),
                            "target_id": .object(["type": .string("string"), "minLength": .int(1)]),
                            "kind": linkKindProperty
                        ]),
                        "required": .array([.string("source_id"), .string("target_id"), .string("kind")]),
                        "additionalProperties": .bool(false)
                    ])
                ])
            ],
            readOnly: false
        ),
        tool(
            "list_knowledge_tensions",
            "Run deterministic knowledge checks over Coding Rewind snippets to find contradictions, open or answered questions, unsupported claims, superseded active clips, and 48h-72h expiring unconsumed hot clips.",
            properties: [
                "place": .object(["type": .string("string"), "description": .string("Optional place filter in kind/slug form.")]),
                "window": .object(["type": .string("string"), "description": .string("Optional time window such as 72h, 168h, or all.")]),
                "window_hours": .object(["type": .string("number"), "exclusiveMinimum": .int(0)]),
                "kinds": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("string"),
                        "enum": .array(KnowledgeTensionKind.allCases.map { .string($0.rawValue) })
                    ])
                ])
            ]
        )
    ]
}
