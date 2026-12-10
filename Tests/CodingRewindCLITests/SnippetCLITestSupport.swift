// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Darwin
import Foundation

actor FakeSnippetBackend: SnippetQuerying {
    private var records: [SnippetRecord]
    private let resolution: SnippetResolutionMode
    private let pendingOutboxCount: Int
    private(set) var recordedListQueries: [SnippetQuery] = []
    private(set) var recordedGetCalls: [(id: String, includeContext: Bool)] = []
    private(set) var recordedCreateInputs: [SnippetCreateInput] = []
    private(set) var recordedUpdateCalls: [(id: String, patch: SnippetMetadataPatch)] = []
    private(set) var recordedNoteCalls: [(id: String, input: SnippetNoteInput)] = []
    private(set) var recordedArchiveIDs: [String] = []
    private(set) var recordedDeleteIDs: [String] = []

    init(
        records: [SnippetRecord],
        resolution: SnippetResolutionMode = .online,
        pendingOutboxCount: Int = 0
    ) {
        self.records = records
        self.resolution = resolution
        self.pendingOutboxCount = pendingOutboxCount
    }

    func listSnippets(_ query: SnippetQuery, now: Date) async throws -> SnippetQueryResult {
        recordedListQueries.append(query)
        let filtered = records.filter { record in
            if let windowHours = query.windowHours {
                let cutoff = now.addingTimeInterval(-windowHours * 3600)
                if record.createdAt < cutoff { return false }
            }
            switch query.status {
            case .active:
                if record.status == .synthesized { return false }
            case .ready:
                if record.status != .ready { return false }
            case .pending:
                if record.status != .pending { return false }
            case .synthesized:
                if record.status != .synthesized { return false }
            case .all:
                break
            }
            if let src = query.sourcePlatform?.lowercased(), record.sourcePlatform.lowercased() != src {
                return false
            }
            if let color = query.color, record.color != color {
                return false
            }
            if let role = query.role, record.role != role {
                return false
            }
            if let hasLinks = query.hasLinks, (!record.links.isEmpty) != hasLinks {
                return false
            }
            if let q = query.searchText?.lowercased(), !q.isEmpty {
                let haystacks = [
                    record.title ?? "",
                    record.sessionTopic ?? "",
                    record.contextSummary ?? "",
                    record.keywords.joined(separator: " "),
                    record.sourceTitle,
                    record.verbatimText
                ]
                if !haystacks.contains(where: { $0.lowercased().contains(q) }) {
                    return false
                }
            }
            return true
        }
        .sorted { $0.createdAt > $1.createdAt }

        let limited: [SnippetRecord]
        switch query.resultLimit {
        case .bounded(let count):
            limited = Array(filtered.prefix(min(max(count, 1), 500)))
        case .unbounded:
            limited = filtered
        }

        return SnippetQueryResult(
            snippets: limited,
            resolution: resolution,
            pendingOutboxCount: pendingOutboxCount
        )
    }

    func getSnippet(id: String, includeContext: Bool, now: Date) async throws -> SnippetRecord {
        recordedGetCalls.append((id: id, includeContext: includeContext))
        let cleanID = try MemosWireFormat.normalizeSnippetID(id)
        guard let found = records.first(where: { $0.id == cleanID }) else {
            throw RewindError.snippetNotFound(cleanID)
        }
        return includeContext ? found : found.withConversationContext(nil)
    }

    func createSnippet(_ input: SnippetCreateInput, now: Date) async throws -> SnippetRecord {
        recordedCreateInputs.append(input)
        let id = MemosWireFormat.makeClientClipID(now: now)
        let knownIDs = Set(records.map(\.id))
        for link in input.links {
            guard knownIDs.contains(link.targetID) else {
                throw RewindError.snippetNotFound(link.targetID)
            }
        }
        let raw = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: input.text,
            sourcePlatform: input.sourcePlatform,
            sourceTitle: input.sourceTitle ?? "AI Synthesis",
            sourceURL: input.sourceURL,
            capturedAt: now,
            title: input.title,
            sessionTopic: input.sessionTopic,
            contextSummary: input.contextSummary,
            keywords: input.keywords,
            tags: input.tags,
            color: input.color,
            role: input.role,
            links: input.links,
            messageAnchor: input.messageAnchor
        )
        let record = MemosWireFormat.parseSnippetRecord(
            id: id,
            rawContent: raw,
            createdAt: now,
            dataOrigin: .remote
        )!
        records.insert(record, at: 0)
        return record
    }

    func updateSnippetMetadata(id: String, patch: SnippetMetadataPatch, now: Date) async throws -> SnippetRecord {
        recordedUpdateCalls.append((id: id, patch: patch))
        let cleanID = try MemosWireFormat.normalizeSnippetID(id)
        guard let idx = records.firstIndex(where: { $0.id == cleanID }) else {
            throw RewindError.snippetNotFound(cleanID)
        }
        let existing = records[idx]
        let existingRaw = try MemosWireFormat.formatAgentCreatedContent(
            verbatimText: existing.verbatimText,
            sourcePlatform: existing.sourcePlatform,
            sourceTitle: existing.sourceTitle,
            sourceURL: existing.sourceURL,
            capturedAt: existing.createdAt,
            title: existing.title,
            sessionTopic: existing.sessionTopic,
            contextSummary: existing.contextSummary,
            keywords: existing.keywords,
            tags: existing.tags,
            links: existing.links,
            messageAnchor: existing.messageAnchor
        )
        let baseRaw = existing.status == .synthesized
            ? MemosWireFormat.replacingWithSynthesizedTag(existingRaw)
            : existingRaw
        let updatedRaw = MemosWireFormat.updatingSnippetMetadata(
            rawContent: baseRaw,
            title: patch.title,
            sessionTopic: patch.sessionTopic,
            contextSummary: patch.contextSummary,
            keywords: patch.keywords,
            addTags: patch.addTags,
            removeTags: patch.removeTags,
            addLinks: patch.addLinks,
            removeLinks: patch.removeLinks,
            selfID: existing.id,
            archived: patch.archived
        )
        let parsed = MemosWireFormat.parseSnippetRecord(
            id: existing.id,
            rawContent: updatedRaw,
            createdAt: existing.createdAt,
            dataOrigin: existing.dataOrigin,
            conversationContext: existing.conversationContext,
            notes: existing.notes
        )!
        records[idx] = parsed
        return parsed
    }

    func appendSnippetNote(id: String, input: SnippetNoteInput, now: Date) async throws -> SnippetRecord {
        recordedNoteCalls.append((id: id, input: input))
        let cleanID = try MemosWireFormat.normalizeSnippetID(id)
        guard let idx = records.firstIndex(where: { $0.id == cleanID }) else {
            throw RewindError.snippetNotFound(cleanID)
        }
        let existing = records[idx]
        let commentRaw = try MemosWireFormat.formatNoteComment(
            note: input.note,
            author: input.author,
            createdAt: now
        )
        let noteID = MemosWireFormat.makeNoteCommentID(snippetID: cleanID, now: now)
        let parsedNote = MemosWireFormat.parseNoteComment(id: noteID, rawComment: commentRaw, fallbackCreatedAt: now)!
        let updated = existing.withAttachments(
            conversationContext: existing.conversationContext,
            notes: existing.notes + [parsedNote]
        )
        records[idx] = updated
        return updated
    }

    func archiveSnippet(id: String) async throws -> SnippetRecord {
        recordedArchiveIDs.append(id)
        let cleanID = try MemosWireFormat.normalizeSnippetID(id)
        guard let idx = records.firstIndex(where: { $0.id == cleanID }) else {
            throw RewindError.snippetNotFound(cleanID)
        }
        let existing = records[idx]
        let updated = SnippetRecord(
            id: existing.id,
            status: .synthesized,
            sourcePlatform: existing.sourcePlatform,
            title: existing.title,
            sessionTopic: existing.sessionTopic,
            contextSummary: existing.contextSummary,
            keywords: existing.keywords,
            sourceTitle: existing.sourceTitle,
            sourceURL: existing.sourceURL,
            verbatimText: existing.verbatimText,
            createdAt: existing.createdAt,
            dataOrigin: existing.dataOrigin,
            conversationContext: existing.conversationContext,
            tags: existing.tags,
            notes: existing.notes
        )
        records[idx] = updated
        return updated
    }

    func deleteSnippet(id: String) async throws -> SnippetDeletionResult {
        recordedDeleteIDs.append(id)
        let cleanID = try MemosWireFormat.normalizeSnippetID(id)
        guard let idx = records.firstIndex(where: { $0.id == cleanID }) else {
            return SnippetDeletionResult(id: cleanID, deleted: false, disposition: .alreadyAbsent)
        }
        let existing = records.remove(at: idx)
        let disposition: SnippetDeletionDisposition = existing.dataOrigin == .offlinePending
            ? .localPendingOnly
            : .remoteAndLocal
        return SnippetDeletionResult(id: cleanID, deleted: true, disposition: disposition)
    }

    private(set) var places: [PlaceRecord] = []
    private(set) var recordedUpsertPlaces: [PlaceRecord] = []

    func seedPlaces(_ seeded: [PlaceRecord]) {
        places = seeded
    }

    func listPlaces(includeArchived: Bool) async throws -> PlaceListResult {
        PlaceListResult(places: places.filter { includeArchived || !$0.archived }, resolution: resolution)
    }

    func upsertPlace(_ place: PlaceRecord) async throws -> PlaceRecord {
        recordedUpsertPlaces.append(place)
        places = places.filter { $0.ref != place.ref } + [place]
        return place
    }

    private(set) var recordedKnowledgeGraphInputs: [KnowledgeGraphApplyInput] = []

    func applyKnowledgeGraph(_ input: KnowledgeGraphApplyInput, now: Date) async throws -> KnowledgeGraphApplyResult {
        recordedKnowledgeGraphInputs.append(input)
        let knownIDs = Set(records.map(\.id))
        var roleByClipID: [String: SnippetRole?] = [:]
        var addLinksBySource: [String: [SnippetLink]] = [:]
        var removeLinksBySource: [String: [SnippetLinkRemoval]] = [:]
        for assignment in input.setRoles {
            guard knownIDs.contains(assignment.clipID) else { throw RewindError.snippetNotFound(assignment.clipID) }
            roleByClipID[assignment.clipID] = assignment.role
        }
        for addition in input.addLinks {
            guard addition.sourceID != addition.targetID else {
                throw RewindError.invalidMetadataUpdate("Snippet '\(addition.sourceID)' cannot link to itself.")
            }
            guard knownIDs.contains(addition.sourceID) else { throw RewindError.snippetNotFound(addition.sourceID) }
            guard knownIDs.contains(addition.targetID) else { throw RewindError.snippetNotFound(addition.targetID) }
            addLinksBySource[addition.sourceID, default: []].append(
                SnippetLink(kind: addition.kind, targetID: addition.targetID, rationale: addition.rationale)
            )
        }
        for removal in input.removeLinks {
            guard knownIDs.contains(removal.sourceID) else { throw RewindError.snippetNotFound(removal.sourceID) }
            removeLinksBySource[removal.sourceID, default: []].append(
                SnippetLinkRemoval(kind: removal.kind, targetID: removal.targetID)
            )
        }
        let affectedIDs = Set(roleByClipID.keys).union(addLinksBySource.keys).union(removeLinksBySource.keys).sorted()
        var updatedIDs: [String] = []
        for clipID in affectedIDs {
            var addTags: [String] = []
            var removeTags: [String] = []
            if let roleBox = roleByClipID[clipID] {
                let delta = SnippetRole.replacementTags(setting: roleBox)
                addTags.append(contentsOf: delta.addTags)
                removeTags.append(contentsOf: delta.removeTags)
            }
            let patch = SnippetMetadataPatch(
                addTags: addTags,
                removeTags: removeTags,
                addLinks: addLinksBySource[clipID] ?? [],
                removeLinks: removeLinksBySource[clipID] ?? []
            )
            let updated = try await updateSnippetMetadata(id: clipID, patch: patch, now: now)
            updatedIDs.append(updated.id)
        }
        return KnowledgeGraphApplyResult(
            updatedClipIDs: updatedIDs,
            appliedRoles: input.setRoles.count,
            addedLinks: input.addLinks.count,
            removedLinks: input.removeLinks.count
        )
    }

    func listKnowledgeTensions(
        place: PlaceRef?,
        windowHours: Double?,
        kinds: Set<KnowledgeTensionKind>?,
        now: Date
    ) async throws -> KnowledgeTensionsResult {
        let nodes = records.map(KnowledgeNodeSnapshot.init(record:))
        let analysis = KnowledgeTensionDetector.analyze(nodes: nodes, now: now)
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let cutoff = windowHours.map { now.addingTimeInterval(-max(0, $0) * 3600) }
        let filtered = analysis.tensions.filter { tension in
            if let kinds, !kinds.isEmpty, !kinds.contains(tension.kind) { return false }
            let involved = tension.involvedClipIDs.compactMap { byID[$0] }
            if let place, !involved.contains(where: { $0.places.contains(place) }) { return false }
            if let cutoff, !involved.contains(where: { $0.createdAt >= cutoff }) { return false }
            return true
        }
        return KnowledgeTensionsResult(tensions: filtered, resolution: resolution, pendingOutboxCount: pendingOutboxCount)
    }
}

final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ chunk: String) {
        lock.lock()
        text += chunk
        lock.unlock()
    }

    func value() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

final class LoopbackMemosHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let target: String
        let authorization: String?
        let body: Data
    }

    let port: UInt16
    var baseURLString: String { "http://127.0.0.1:\(port)" }

    private let listenFD: Int32
    private let lock = NSLock()
    private var closed = false
    private let handler: @Sendable (Request) -> (Int, Data)

    init(handler: @escaping @Sendable (Request) -> (Int, Data)) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 32) == 0 else {
            let code = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: code)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let code = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: code)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        self.handler = handler

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func shutdown() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let fd = listenFD
        lock.unlock()
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
    }

    deinit {
        shutdown()
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                lock.lock()
                let isClosed = closed
                lock.unlock()
                if isClosed { return }
                if errno == EINTR { continue }
                return
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            handleConnection(clientFD)
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let headerSep = Data("\r\n\r\n".utf8)
        var headerEndIndex: Int?
        var expectedContentLength = 0

        while true {
            let n = Darwin.read(clientFD, &buf, buf.count)
            if n <= 0 { break }
            raw.append(buf, count: n)
            if headerEndIndex == nil, let range = raw.range(of: headerSep) {
                headerEndIndex = range.upperBound
                let headerText = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                for line in headerText.split(separator: "\r\n").dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                       let len = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
                        expectedContentLength = max(0, len)
                    }
                }
            }
            if let endIdx = headerEndIndex, raw.count >= endIdx + expectedContentLength {
                break
            }
        }

        guard let endIdx = headerEndIndex, let sepRange = raw.range(of: headerSep) else { return }
        let headerText = String(decoding: raw[..<sepRange.lowerBound], as: UTF8.self)
        let headerLines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = headerLines.first else { return }
        let reqTokens = requestLine.split(separator: " ")
        guard reqTokens.count >= 2 else { return }
        let method = String(reqTokens[0])
        let target = String(reqTokens[1])

        var authHeader: String?
        for line in headerLines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "authorization" {
                authHeader = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }

        let bodySliceEnd = min(raw.count, endIdx + expectedContentLength)
        let body = Data(raw[endIdx..<bodySliceEnd])
        let (status, respBody) = handler(Request(method: method, target: target, authorization: authHeader, body: body))

        let statusLine = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
        var responseData = Data(statusLine.utf8)
        responseData.append(respBody)
        _ = CLIRunner.writeAll(responseData, to: clientFD)
    }
}

enum SnippetCLIFixtures {
    static let fixedNow = ISO8601DateFormatter().date(from: "2026-11-15T12:00:00Z")!

    static func makeIsolatedDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/test-cli-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func builtExecutableURL(named binaryName: String) throws -> URL {
        for bundle in Bundle.allBundles {
            let candidate = bundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent(binaryName, isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let fallbackDebug = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/\(binaryName)", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: fallbackDebug.path) {
            return fallbackDebug
        }
        throw NSError(domain: "SnippetCLIFixtures", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Could not locate built executable \(binaryName)"
        ])
    }

    static func makeSampleRecords() -> [SnippetRecord] {
        let verbatimCode = """
            Here is the exact Swift actor snippet:

            ```swift
            actor Counter {
                private var value = 0

                func next() -> Int {
                    value += 1
                    return value
                }
            }
            ```
            #rewind/ready inside body must remain untouched!
            """
        let context = CaptureContext(
            sessionTitle: "Swift Concurrency Isolation",
            prompt: "Show me an actor counter\nwith blank lines preserved.",
            recentTurns: [
                ConversationTurn(role: "user", text: "How do actors isolate state?"),
                ConversationTurn(role: "assistant", text: "Actors serialize mutable state access.")
            ]
        )
        return [
            SnippetRecord(
                id: "rw-recent-ready",
                status: .ready,
                sourcePlatform: "antigravity",
                title: "Actor Counter Pattern",
                sessionTopic: "Swift 6 Concurrency",
                contextSummary: "Actor state isolation example",
                keywords: ["swift", "actor"],
                sourceTitle: "Antigravity Session",
                sourceURL: "conversation://a216ac8b-30fc-4662-b3a6-949aee033024",
                verbatimText: verbatimCode,
                createdAt: fixedNow.addingTimeInterval(-6 * 3600),
                dataOrigin: .remote,
                conversationContext: context
            ),
            SnippetRecord(
                id: "rw-old-120h",
                status: .ready,
                sourcePlatform: "chatgpt",
                title: "Historical Architecture Note",
                sessionTopic: "MCP Transport",
                contextSummary: "Comparison from 5 days ago",
                keywords: ["mcp", "stdio"],
                sourceTitle: "ChatGPT Thread",
                sourceURL: "https://chatgpt.com/c/thread-120h",
                verbatimText: "Single binary CLI + stdio MCP avoids 41 generic tools.",
                createdAt: fixedNow.addingTimeInterval(-120 * 3600),
                dataOrigin: .remote
            ),
            SnippetRecord(
                id: "rw-archived-synth",
                status: .synthesized,
                sourcePlatform: "claude",
                title: "Synthesized Essay Draft",
                sourceTitle: "Claude Chat",
                sourceURL: "https://claude.ai/chat/synth-1",
                verbatimText: "Already synthesized verbatim paragraph.",
                createdAt: fixedNow.addingTimeInterval(-12 * 3600),
                dataOrigin: .remote
            )
        ]
    }
}
