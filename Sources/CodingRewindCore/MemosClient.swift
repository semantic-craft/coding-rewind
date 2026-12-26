// SPDX-License-Identifier: MIT

import Foundation

public struct MemoWireDTO: Codable, Equatable, Sendable {
    public let name: String
    public let content: String
    public let createTime: String?
    public let updateTime: String?
    public let visibility: String?
    public let state: String?

    enum CodingKeys: String, CodingKey {
        case name
        case content
        case createTime
        case updateTime
        case visibility
        case state
    }

    public init(
        name: String,
        content: String,
        createTime: String? = nil,
        updateTime: String? = nil,
        visibility: String? = nil,
        state: String? = nil
    ) {
        self.name = name
        self.content = content
        self.createTime = createTime
        self.updateTime = updateTime
        self.visibility = visibility
        self.state = state
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        self.createTime = try container.decodeIfPresent(String.self, forKey: .createTime)
        self.updateTime = try container.decodeIfPresent(String.self, forKey: .updateTime)
        self.visibility = try container.decodeIfPresent(String.self, forKey: .visibility)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
    }
}

private struct OriginalUploadDTO: Encodable {
    let filename: String
    let type = "application/octet-stream"
    let content: Data
    let memo: String
}

private struct OriginalMetadataDTO: Decodable {
    let name: String
    let type: String
    let filename: String
    let memo: String
    let size: String
}

private struct ListMemosResponseDTO: Codable {
    let memos: [MemoWireDTO]?
    let nextPageToken: String?
}

private struct CommentItemWireDTO: Codable {
    let name: String
    let content: String
    let createTime: String?
    let updateTime: String?

    enum CodingKeys: String, CodingKey {
        case name
        case content
        case createTime
        case updateTime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        self.createTime = try container.decodeIfPresent(String.self, forKey: .createTime)
        self.updateTime = try container.decodeIfPresent(String.self, forKey: .updateTime)
    }

    var memoDTO: MemoWireDTO {
        MemoWireDTO(name: name, content: content, createTime: createTime, updateTime: updateTime)
    }
}

private struct ListCommentsResponseDTO: Codable {
    let memos: [CommentItemWireDTO]?
    let comments: [CommentItemWireDTO]?
    let nextPageToken: String?
}

private struct CreateMemoRequestDTO: Codable {
    let content: String
    let visibility: String
}

private struct UpdateMemoRequestDTO: Codable {
    let content: String
}

private struct UpdateMemoStateRequestDTO: Encodable {
    let state: String
}

private final class MemosRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = MemosRedirectGuardDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              MemosWireFormat.isAllowedMemosBaseURL(nextURL) else {
            completionHandler(nil)
            return
        }
        var forwarded = request
        if let originalURL = task.originalRequest?.url {
            let sameOrigin = originalURL.scheme?.lowercased() == nextURL.scheme?.lowercased()
                && originalURL.host?.lowercased() == nextURL.host?.lowercased()
                && originalURL.port == nextURL.port
            if !sameOrigin {
                let method = task.originalRequest?.httpMethod ?? ""
                guard ["GET", "HEAD"].contains(method),
                      !originalURL.path.contains("/attachments/") else {
                    completionHandler(nil)
                    return
                }
                forwarded.setValue(nil, forHTTPHeaderField: "Authorization")
            }
        } else {
            completionHandler(nil)
            return
        }
        completionHandler(forwarded)
    }
}

public struct MemosClient: Sendable {
    public let session: URLSession
    private let onUnauthorized: (@Sendable () -> Void)?

    public init(session: URLSession = .shared) {
        self.init(session: session, onUnauthorized: nil)
    }

    package init(session: URLSession = .shared, onUnauthorized: (@Sendable () -> Void)?) {
        self.session = session
        self.onUnauthorized = onUnauthorized
    }

    public func createClip(
        clientClipId: String,
        content: String,
        contextComment: String?,
        baseURL: URL,
        token: String,
        fallbackCreatedAt: Date = Date(),
        original: ClipOriginal? = nil
    ) async throws -> RewindCard {
        try await createClip(
            clientClipId: clientClipId,
            content: content,
            contextComment: contextComment,
            baseURL: baseURL,
            token: token,
            fallbackCreatedAt: fallbackCreatedAt,
            original: original,
            onRemoteMemoCreated: nil
        )
    }

    func createClip(
        clientClipId: String,
        content: String,
        contextComment: String?,
        baseURL: URL,
        token: String,
        fallbackCreatedAt: Date = Date(),
        original: ClipOriginal? = nil,
        originalUploadAlreadyAttempted: Bool = false,
        onRemoteMemoCreated: (@Sendable (String) -> Void)?
    ) async throws -> RewindCard {
        guard MemosWireFormat.isValidMemoID(clientClipId) else {
            throw RewindError.invalidClipID(clientClipId)
        }

        let createURL = try endpointURL(
            baseURL: baseURL,
            path: "/api/memos",
            queryItems: [URLQueryItem(name: "memoId", value: clientClipId)]
        )
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.withoutEscapingSlashes]
        let createBody = try jsonEncoder.encode(CreateMemoRequestDTO(content: content, visibility: "PRIVATE"))
        let (data, status) = try await performRequest(url: createURL, method: "POST", token: token, body: createBody)

        let serverId: String
        let createdDate: Date
        let storedContent: String
        let visibility: String?

        if (200..<300).contains(status) {
            let dto: MemoWireDTO
            do {
                dto = try JSONDecoder().decode(MemoWireDTO.self, from: data)
            } catch {
                onRemoteMemoCreated?(clientClipId)
                throw error
            }
            serverId = Self.parseServerMemoID(from: dto.name) ?? (dto.name.isEmpty ? clientClipId : dto.name)
            createdDate = dto.createTime.flatMap(MemosWireFormat.parseISO8601) ?? fallbackCreatedAt
            storedContent = dto.content.isEmpty ? content : dto.content
            visibility = dto.visibility
        } else if status == 409 {
            guard let existing = await resolveExistingMemo(
                clientClipId: clientClipId,
                baseURL: baseURL,
                token: token
            ),
            existing.visibility == nil || existing.visibility == "PRIVATE",
            let remoteContent = existing.content,
            let expected = MemosWireFormat.parseSnippetRecord(
                id: clientClipId, rawContent: content, createdAt: fallbackCreatedAt, dataOrigin: .remote
            ),
            let stored = MemosWireFormat.parseSnippetRecord(
                id: existing.serverId, rawContent: remoteContent, createdAt: fallbackCreatedAt, dataOrigin: .remote
            ),
            stored.verbatimText.utf8.elementsEqual(expected.verbatimText.utf8) else {
                throw RewindError.httpError(statusCode: 409, body: "Could not verify the stored private clip")
            }
            serverId = existing.serverId
            createdDate = existing.createTime ?? fallbackCreatedAt
            storedContent = remoteContent
            visibility = existing.visibility
        } else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }

        let validatedServerID = (try? MemosWireFormat.normalizeSnippetID(serverId)) ?? clientClipId
        onRemoteMemoCreated?(validatedServerID)

        let encodedServerID = try Self.encodedMemoPathComponent(from: serverId)
        if let comment = contextComment, !comment.isEmpty {
            let commentId = "\(clientClipId)-ctx"
            let commentURL = try endpointURL(
                baseURL: baseURL,
                path: "/api/memos/\(encodedServerID)/comments",
                queryItems: [URLQueryItem(name: "commentId", value: commentId)]
            )
            let commentBody = try jsonEncoder.encode(CreateMemoRequestDTO(content: comment, visibility: "PRIVATE"))
            let (cData, cStatus) = try await performRequest(url: commentURL, method: "POST", token: token, body: commentBody)
            if !(200..<300).contains(cStatus) && cStatus != 409 {
                throw RewindError.httpError(statusCode: cStatus, body: String(decoding: cData, as: UTF8.self))
            }
        }

        if let original {
            guard serverId == clientClipId, visibility == "PRIVATE",
                  MemosWireFormat.hasOriginal(in: storedContent),
                  let expected = MemosWireFormat.parseSnippetRecord(
                    id: clientClipId, rawContent: content, createdAt: createdDate, dataOrigin: .remote
                  ),
                  let stored = MemosWireFormat.parseSnippetRecord(
                    id: serverId, rawContent: storedContent, createdAt: createdDate, dataOrigin: .remote
                  ),
                  stored.verbatimText.utf8.elementsEqual(expected.verbatimText.utf8) else {
                throw RewindError.invalidServerResponse
            }
            try await uploadOriginal(
                original,
                clipID: serverId,
                baseURL: baseURL,
                token: token,
                alreadyAttempted: originalUploadAlreadyAttempted
            )
        }

        if let parsed = MemosWireFormat.parseMemo(
            id: serverId,
            rawContent: storedContent,
            createdAt: createdDate,
            now: createdDate
        ) {
            return parsed
        }
        return RewindCard(
            id: serverId,
            rawContent: storedContent,
            status: .pending,
            sourcePlatform: "macos",
            sourceTitle: "macOS",
            verbatimText: storedContent,
            createdAt: createdDate
        )
    }

    private func uploadOriginal(
        _ original: ClipOriginal,
        clipID: String,
        baseURL: URL,
        token: String,
        alreadyAttempted: Bool
    ) async throws {
        if alreadyAttempted {
            do {
                guard try await downloadOriginal(clipID: clipID, baseURL: baseURL, token: token) == original else {
                    throw RewindError.invalidServerResponse
                }
                return
            } catch RewindError.httpError(statusCode: 404, body: _) {
            }
        }

        let id = ClipOriginal.attachmentID(for: clipID)
        let url = try endpointURL(
            baseURL: baseURL,
            path: "/api/attachments",
            queryItems: [URLQueryItem(name: "attachmentId", value: id)]
        )
        let envelope = original.envelope
        let body = try JSONEncoder().encode(OriginalUploadDTO(
            filename: original.storedFilename,
            content: envelope,
            memo: "memos/\(clipID)"
        ))
        let (data, status) = try await performCheckedRequest(url: url, method: "POST", token: token, body: body)
        if (200..<300).contains(status), !alreadyAttempted,
           let metadata = try? JSONDecoder().decode(OriginalMetadataDTO.self, from: data) {
            guard metadata.name == "attachments/\(id)",
                  metadata.memo == "memos/\(clipID)",
                  metadata.type == "application/octet-stream",
                  metadata.filename == original.storedFilename,
                  let size = Int(metadata.size),
                  size == envelope.count else {
                throw RewindError.invalidServerResponse
            }
            let expectedPrefix = Data(envelope.prefix(64))
            let fileURL = try endpointURL(baseURL: baseURL, path: "/file/attachments/\(id)", queryItems: [])
            let (prefixBytes, fileStatus) = try await performCheckedRequest(
                url: fileURL,
                method: "GET",
                token: token,
                body: nil,
                additionalHeaders: ["Range": "bytes=0-63"]
            )
            if fileStatus == 206 {
                guard prefixBytes == expectedPrefix else {
                    throw RewindError.invalidServerResponse
                }
                return
            } else if fileStatus == 200 {
                guard prefixBytes.count == envelope.count, prefixBytes.starts(with: expectedPrefix) else {
                    throw RewindError.invalidServerResponse
                }
                return
            } else if (500..<600).contains(fileStatus) {
                throw RewindError.httpError(statusCode: fileStatus, body: String(decoding: prefixBytes, as: UTF8.self))
            } else {
                throw RewindError.invalidServerResponse
            }
        }
        guard (200..<300).contains(status) || status == 409 || (500..<600).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        guard try await downloadOriginal(clipID: clipID, baseURL: baseURL, token: token) == original else {
            throw RewindError.invalidServerResponse
        }
    }

    public func downloadOriginal(clipID: String, baseURL: URL, token: String) async throws -> ClipOriginal {
        let normalized = try MemosWireFormat.normalizeSnippetID(clipID)
        let id = ClipOriginal.attachmentID(for: normalized)
        let metadataURL = try endpointURL(baseURL: baseURL, path: "/api/attachments/\(id)", queryItems: [])
        let (data, status) = try await performCheckedRequest(url: metadataURL, method: "GET", token: token, body: nil)
        guard (200..<300).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        let metadata = try JSONDecoder().decode(OriginalMetadataDTO.self, from: data)
        guard metadata.name == "attachments/\(id)", metadata.memo == "memos/\(normalized)",
              metadata.type == "application/octet-stream",
              let size = Int(metadata.size), (1...(ClipOriginal.maximumBytes + 64)).contains(size) else {
            throw RewindError.invalidServerResponse
        }
        let fileURL = try endpointURL(baseURL: baseURL, path: "/file/attachments/\(id)", queryItems: [])
        let (bytes, fileStatus) = try await performCheckedRequest(url: fileURL, method: "GET", token: token, body: nil)
        guard (200..<300).contains(fileStatus), bytes.count == size else {
            throw RewindError.invalidServerResponse
        }
        return try ClipOriginal.decodeEnvelope(filename: metadata.filename, data: bytes)
    }

    /// Returns nil when a memo with `memoID` already exists.
    public func createMemo(
        memoID: String,
        content: String,
        baseURL: URL,
        token: String
    ) async throws -> MemoWireDTO? {
        guard MemosWireFormat.isValidMemoID(memoID) else {
            throw RewindError.invalidClipID(memoID)
        }
        let createURL = try endpointURL(
            baseURL: baseURL,
            path: "/api/memos",
            queryItems: [URLQueryItem(name: "memoId", value: memoID)]
        )
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try jsonEncoder.encode(CreateMemoRequestDTO(content: content, visibility: "PRIVATE"))
        let (data, status) = try await performCheckedRequest(url: createURL, method: "POST", token: token, body: body)
        if status == 409 {
            return nil
        }
        guard (200..<300).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        let decoded = try? JSONDecoder().decode(MemoWireDTO.self, from: data)
        return MemoWireDTO(
            name: decoded?.name.isEmpty == false ? decoded!.name : "memos/\(memoID)",
            content: decoded?.content.isEmpty == false ? decoded!.content : content,
            createTime: decoded?.createTime,
            updateTime: decoded?.updateTime
        )
    }

    public func listHotClips(
        baseURL: URL,
        token: String,
        now: Date = Date()
    ) async throws -> [RewindCard] {
        let cutoff = now.addingTimeInterval(-RewindCard.hotWindowSeconds)
        let memos = try await listMemos(baseURL: baseURL, token: token, pageSize: 100, stopBefore: cutoff)
        var cardsByID: [String: RewindCard] = [:]
        for dto in memos {
            guard let created = dto.createTime.flatMap(MemosWireFormat.parseISO8601),
                  let card = MemosWireFormat.parseMemo(id: dto.name, rawContent: dto.content, createdAt: created, now: now) else {
                continue
            }
            cardsByID[card.id] = card
        }
        return cardsByID.values.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
    }

    public func verifyConnection(baseURL: URL, token: String) async throws {
        let probeURL = try endpointURL(
            baseURL: baseURL,
            path: "/api/memos",
            queryItems: [URLQueryItem(name: "pageSize", value: "1")]
        )
        let data: Data
        let status: Int
        do {
            (data, status) = try await performRequest(url: probeURL, method: "GET", token: token, body: nil)
        } catch let error as URLError {
            throw RewindError.networkFailure(error.localizedDescription)
        }
        guard (200..<300).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        guard (try? JSONDecoder().decode(ListMemosResponseDTO.self, from: data)) != nil else {
            throw RewindError.invalidServerResponse
        }
    }

    public func listAllMemos(
        baseURL: URL,
        token: String,
        pageSize: Int = 100
    ) async throws -> [MemoWireDTO] {
        try await listMemos(baseURL: baseURL, token: token, state: nil, pageSize: pageSize, stopBefore: nil)
    }

    public func listMemos(
        baseURL: URL,
        token: String,
        state: String? = nil,
        pageSize: Int = 100
    ) async throws -> [MemoWireDTO] {
        try await listMemos(baseURL: baseURL, token: token, state: state, pageSize: pageSize, stopBefore: nil)
    }

    private func listMemos(
        baseURL: URL,
        token: String,
        state: String? = nil,
        pageSize: Int,
        stopBefore cutoff: Date?
    ) async throws -> [MemoWireDTO] {
        let clampedPageSize = min(max(pageSize, 1), 500)
        var pageToken: String?
        var seenPageTokens: Set<String> = []
        var allMemos: [MemoWireDTO] = []

        repeat {
            var queryItems = [URLQueryItem(name: "pageSize", value: String(clampedPageSize))]
            if let state {
                queryItems.append(URLQueryItem(name: "state", value: state))
            }
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let listURL = try endpointURL(baseURL: baseURL, path: "/api/memos", queryItems: queryItems)
            let (data, status) = try await performCheckedRequest(url: listURL, method: "GET", token: token, body: nil)
            guard (200..<300).contains(status) else {
                throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
            }
            let decoded: ListMemosResponseDTO
            do {
                decoded = try JSONDecoder().decode(ListMemosResponseDTO.self, from: data)
            } catch {
                throw RewindError.invalidServerResponse
            }
            if let pageMemos = decoded.memos {
                if let cutoff, !pageMemos.isEmpty, pageMemos.allSatisfy({
                    $0.createTime.flatMap(MemosWireFormat.parseISO8601).map { $0 < cutoff } == true
                }) {
                    break
                }
                allMemos.append(contentsOf: pageMemos)
            }
            if let next = decoded.nextPageToken, !next.isEmpty {
                guard seenPageTokens.insert(next).inserted else {
                    throw RewindError.invalidServerResponse
                }
                pageToken = next
            } else {
                pageToken = nil
            }
        } while pageToken != nil

        return allMemos
    }

    public func getMemo(
        id: String,
        baseURL: URL,
        token: String
    ) async throws -> MemoWireDTO {
        let encodedID = try Self.encodedMemoPathComponent(from: id)
        let getURL = try endpointURL(baseURL: baseURL, path: "/api/memos/\(encodedID)", queryItems: [])
        let (data, status) = try await performCheckedRequest(url: getURL, method: "GET", token: token, body: nil)
        guard (200..<300).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        do {
            return try JSONDecoder().decode(MemoWireDTO.self, from: data)
        } catch {
            throw RewindError.invalidServerResponse
        }
    }

    public func listMemoComments(
        id: String,
        baseURL: URL,
        token: String,
        pageSize: Int = 100
    ) async throws -> [MemoWireDTO] {
        let encodedID = try Self.encodedMemoPathComponent(from: id)
        let clampedPageSize = min(max(pageSize, 1), 500)
        var pageToken: String?
        var seenPageTokens: Set<String> = []
        var allComments: [MemoWireDTO] = []

        repeat {
            var queryItems = [URLQueryItem(name: "pageSize", value: String(clampedPageSize))]
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let commentsURL = try endpointURL(
                baseURL: baseURL,
                path: "/api/memos/\(encodedID)/comments",
                queryItems: queryItems
            )
            let (data, status) = try await performCheckedRequest(url: commentsURL, method: "GET", token: token, body: nil)
            guard (200..<300).contains(status) else {
                throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
            }
            let decoded: ListCommentsResponseDTO
            do {
                decoded = try JSONDecoder().decode(ListCommentsResponseDTO.self, from: data)
            } catch {
                throw RewindError.invalidServerResponse
            }
            let items = decoded.memos ?? decoded.comments ?? []
            allComments.append(contentsOf: items.map(\.memoDTO))
            if let next = decoded.nextPageToken, !next.isEmpty {
                guard seenPageTokens.insert(next).inserted else {
                    throw RewindError.invalidServerResponse
                }
                pageToken = next
            } else {
                pageToken = nil
            }
        } while pageToken != nil

        return allComments
    }

    @discardableResult
    public func postMemoComment(
        memoID: String,
        commentID: String,
        content: String,
        baseURL: URL,
        token: String
    ) async throws -> MemoWireDTO {
        guard MemosWireFormat.isValidMemoID(commentID) else {
            throw RewindError.invalidClipID(commentID)
        }
        let encodedID = try Self.encodedMemoPathComponent(from: memoID)
        let commentURL = try endpointURL(
            baseURL: baseURL,
            path: "/api/memos/\(encodedID)/comments",
            queryItems: [URLQueryItem(name: "commentId", value: commentID)]
        )
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try jsonEncoder.encode(CreateMemoRequestDTO(content: content, visibility: "PRIVATE"))
        let (data, status) = try await performCheckedRequest(url: commentURL, method: "POST", token: token, body: body)
        if (200..<300).contains(status) {
            if let decoded = try? JSONDecoder().decode(CommentItemWireDTO.self, from: data) {
                let effectiveName = decoded.name.isEmpty ? "memos/\(commentID)" : decoded.name
                let effectiveContent = decoded.content.isEmpty ? content : decoded.content
                return MemoWireDTO(
                    name: effectiveName,
                    content: effectiveContent,
                    createTime: decoded.createTime,
                    updateTime: decoded.updateTime
                )
            }
            return MemoWireDTO(name: "memos/\(commentID)", content: content)
        }
        if status == 409 {
            return MemoWireDTO(name: "memos/\(commentID)", content: content)
        }
        throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
    }

    @discardableResult
    public func updateMemoContent(
        id: String,
        content: String,
        baseURL: URL,
        token: String
    ) async throws -> MemoWireDTO? {
        let encodedID = try Self.encodedMemoPathComponent(from: id)
        let patchURL = try endpointURL(
            baseURL: baseURL,
            path: "/api/memos/\(encodedID)",
            queryItems: [URLQueryItem(name: "updateMask", value: "content")]
        )
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try jsonEncoder.encode(UpdateMemoRequestDTO(content: content))
        let (data, status) = try await performCheckedRequest(url: patchURL, method: "PATCH", token: token, body: body)
        guard (200..<300).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        return try? JSONDecoder().decode(MemoWireDTO.self, from: data)
    }

    @discardableResult
    public func updateMemoState(
        id: String,
        state: String,
        baseURL: URL,
        token: String
    ) async throws -> MemoWireDTO? {
        guard state == "NORMAL" || state == "ARCHIVED" else {
            throw RewindError.invalidMetadataUpdate("Invalid memo state '\(state)'. Only NORMAL or ARCHIVED is allowed.")
        }
        let encodedID = try Self.encodedMemoPathComponent(from: id)
        let patchURL = try endpointURL(
            baseURL: baseURL,
            path: "/api/memos/\(encodedID)",
            queryItems: [URLQueryItem(name: "updateMask", value: "state")]
        )
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try jsonEncoder.encode(UpdateMemoStateRequestDTO(state: state))
        let (data, status) = try await performCheckedRequest(url: patchURL, method: "PATCH", token: token, body: body)
        guard (200..<300).contains(status) else {
            throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
        }
        return try? JSONDecoder().decode(MemoWireDTO.self, from: data)
    }

    @discardableResult
    public func deleteMemo(
        id: String,
        baseURL: URL,
        token: String
    ) async throws -> Bool {
        let encodedID = try Self.encodedMemoPathComponent(from: id)
        let deleteURL = try endpointURL(baseURL: baseURL, path: "/api/memos/\(encodedID)", queryItems: [])
        let (data, status) = try await performCheckedRequest(url: deleteURL, method: "DELETE", token: token, body: nil)
        if (200..<300).contains(status) {
            return true
        }
        if status == 404 {
            return false
        }
        throw RewindError.httpError(statusCode: status, body: String(decoding: data, as: UTF8.self))
    }

    private func performCheckedRequest(
        url: URL,
        method: String,
        token: String,
        body: Data?,
        additionalHeaders: [String: String] = [:]
    ) async throws -> (Data, Int) {
        do {
            return try await performRequest(
                url: url,
                method: method,
                token: token,
                body: body,
                additionalHeaders: additionalHeaders
            )
        } catch let error as URLError {
            throw RewindError.networkFailure(error.localizedDescription)
        }
    }

    private static func encodedMemoPathComponent(from rawID: String) throws -> String {
        let normalized = try MemosWireFormat.normalizeSnippetID(rawID)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowed),
              !encoded.isEmpty else {
            throw RewindError.invalidClipID(rawID)
        }
        return encoded
    }

    private static func parseServerMemoID(from resourceName: String) -> String? {
        guard resourceName.hasPrefix("memos/") else { return nil }
        let id = String(resourceName.dropFirst("memos/".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains("/") else { return nil }
        return id
    }

    private func resolveExistingMemo(
        clientClipId: String,
        baseURL: URL,
        token: String
    ) async -> (serverId: String, createTime: Date?, content: String?, visibility: String?)? {
        guard let getURL = try? endpointURL(
            baseURL: baseURL,
            path: "/api/memos/\(clientClipId)",
            queryItems: []
        ),
        let (data, status) = try? await performRequest(url: getURL, method: "GET", token: token, body: nil),
        (200..<300).contains(status),
        let dto = try? JSONDecoder().decode(MemoWireDTO.self, from: data),
        let serverId = Self.parseServerMemoID(from: dto.name) ?? (dto.name.isEmpty ? nil : dto.name) else {
            return nil
        }
        return (
            serverId: serverId,
            createTime: dto.createTime.flatMap(MemosWireFormat.parseISO8601),
            content: dto.content.isEmpty ? nil : dto.content,
            visibility: dto.visibility
        )
    }

    private func endpointURL(baseURL: URL, path: String, queryItems: [URLQueryItem]) throws -> URL {
        guard MemosWireFormat.isAllowedMemosBaseURL(baseURL) else {
            throw RewindError.invalidMemosURL(baseURL.absoluteString)
        }
        let baseStr = MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString)
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        guard var components = URLComponents(string: baseStr + normalizedPath) else {
            throw RewindError.invalidMemosURL(baseURL.absoluteString)
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let finalURL = components.url,
              MemosWireFormat.isAllowedMemosBaseURL(finalURL) else {
            throw RewindError.invalidMemosURL(baseURL.absoluteString)
        }
        return finalURL
    }

    private func performRequest(
        url: URL,
        method: String,
        token: String,
        body: Data?,
        additionalHeaders: [String: String] = [:]
    ) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 12
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request, delegate: MemosRedirectGuardDelegate.shared)
        guard let http = response as? HTTPURLResponse else {
            throw RewindError.ioError("Non-HTTP response")
        }
        if http.statusCode == 401 { onUnauthorized?() }
        return (data, http.statusCode)
    }
}
