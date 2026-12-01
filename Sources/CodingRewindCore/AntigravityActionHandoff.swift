// SPDX-License-Identifier: MIT

import Darwin
import Foundation

public struct AntigravityActionRequest: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Equatable, Sendable {
        case jumpToSnippet
        case insertQuote
    }

    public let version: Int
    public let requestId: String
    public let action: Action
    public let sessionId: String?
    public let fingerprint: String?
    public let stepIndex: Int?
    public let turnIndex: Int?
    public let role: String?
    public let text: String?
    public let createdAtMs: Int64
    public let expiresAtMs: Int64

    public init(
        version: Int = 1,
        requestId: String = UUID().uuidString.lowercased(),
        action: Action,
        sessionId: String? = nil,
        fingerprint: String? = nil,
        stepIndex: Int? = nil,
        turnIndex: Int? = nil,
        role: String? = nil,
        text: String? = nil,
        createdAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.version = version
        self.requestId = requestId
        self.action = action
        self.sessionId = sessionId
        self.fingerprint = fingerprint
        self.stepIndex = stepIndex
        self.turnIndex = turnIndex
        self.role = role
        self.text = text
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
    }

    public static func normalizedFingerprint(_ text: String) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\0", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(120)).trimmingCharacters(in: .whitespaces)
    }

    public static func jumpToSnippet(
        sessionId: String,
        fingerprint: String? = nil,
        stepIndex: Int? = nil,
        turnIndex: Int? = nil,
        role: String? = nil,
        lifetime: TimeInterval = 5,
        now: Date = Date()
    ) -> AntigravityActionRequest {
        let createdMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let expiresMs = createdMs + Int64((lifetime * 1000.0).rounded())
        let cleanedSession = sessionId
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedFingerprint = fingerprint.map(normalizedFingerprint)
        let cleanedRole = role.flatMap { raw -> String? in
            let normalized = raw
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return MessageRole(rawValue: normalized)?.rawValue
        }
        return AntigravityActionRequest(
            version: 1,
            requestId: UUID().uuidString.lowercased(),
            action: .jumpToSnippet,
            sessionId: cleanedSession.isEmpty ? nil : cleanedSession,
            fingerprint: (cleanedFingerprint?.isEmpty == false) ? cleanedFingerprint : nil,
            stepIndex: stepIndex,
            turnIndex: turnIndex,
            role: cleanedRole,
            text: nil,
            createdAtMs: createdMs,
            expiresAtMs: expiresMs
        )
    }

    public static func insertQuote(
        text: String,
        sessionId: String? = nil,
        lifetime: TimeInterval = 5,
        now: Date = Date()
    ) -> AntigravityActionRequest {
        let createdMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let expiresMs = createdMs + Int64((lifetime * 1000.0).rounded())
        let cleanedSession = sessionId?
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return AntigravityActionRequest(
            version: 1,
            requestId: UUID().uuidString.lowercased(),
            action: .insertQuote,
            sessionId: (cleanedSession?.isEmpty == false) ? cleanedSession : nil,
            fingerprint: nil,
            stepIndex: nil,
            turnIndex: nil,
            role: nil,
            text: text.replacingOccurrences(of: "\0", with: ""),
            createdAtMs: createdMs,
            expiresAtMs: expiresMs
        )
    }
}

public struct AntigravityActionReceipt: Codable, Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case succeeded
        case unavailable
        case failed
        case expired
    }

    public let requestId: String
    public let state: State
    public let strategy: String?
    public let error: String?
    public let updatedAtMs: Int64

    public init(
        requestId: String,
        state: State,
        strategy: String? = nil,
        error: String? = nil,
        updatedAtMs: Int64
    ) {
        self.requestId = requestId
        self.state = state
        self.strategy = strategy
        self.error = error
        self.updatedAtMs = updatedAtMs
    }
}

private enum AntigravityQueueIO {
    static let label = "Antigravity action handoff"

    static func failure(_ operation: String) -> RewindError {
        .ioError("\(label): \(operation)")
    }

    static func prepareDirectories(dataDirectoryURL: URL) throws -> (root: URL, requests: URL, receipts: URL) {
        let base = dataDirectoryURL.standardizedFileURL
        try checkDataDirectory(base)
        let root = base.appendingPathComponent("antigravity-actions", isDirectory: true)
        let requests = root.appendingPathComponent("requests", isDirectory: true)
        let receipts = root.appendingPathComponent("receipts", isDirectory: true)
        for url in [root, requests, receipts] {
            if mkdir(url.path, 0o700) != 0 && errno != EEXIST {
                throw failure("create directory")
            }
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  (info.st_mode & 0o077) == 0 else {
                throw failure("directory must be private and owned by this user")
            }
        }
        return (root, requests, receipts)
    }

    private static func checkDataDirectory(_ base: URL) throws {
        var info = stat()
        if lstat(base.path, &info) != 0 {
            if errno == ENOENT {
                try checkAncestors(base.deletingLastPathComponent())
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                _ = chmod(base.path, 0o700)
                guard lstat(base.path, &info) == 0 else {
                    throw failure("create data directory")
                }
            } else {
                throw failure("unsafe data directory")
            }
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw failure("unsafe data directory")
        }
        try checkAncestors(base.deletingLastPathComponent())
    }

    private static func checkAncestors(_ url: URL) throws {
        var candidate = url
        while candidate.path != "/" {
            var info = stat()
            if stat(candidate.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else {
                    throw failure("unsafe data directory")
                }
            } else if errno != ENOENT {
                throw failure("unsafe data directory")
            }
            candidate.deleteLastPathComponent()
        }
    }

    static func read<T: Decodable>(_ type: T.Type, at url: URL, maxBytes: Int) throws -> T? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw failure("unsafe file") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_nlink == 1,
              (info.st_mode & 0o077) == 0,
              info.st_size <= maxBytes else {
            throw failure("invalid private file")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try JSONDecoder().decode(type, from: handle.readToEnd() ?? Data())
    }

    static func write<T: Encodable>(_ value: T, at url: URL, maxBytes: Int) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let payload = try encoder.encode(value)
        guard payload.count <= maxBytes else {
            throw failure("payload exceeds \(maxBytes) bytes")
        }
        var info = stat()
        if lstat(url.path, &info) == 0
            && ((info.st_mode & S_IFMT) != S_IFREG || info.st_uid != getuid() || info.st_nlink != 1) {
            throw failure("unsafe destination")
        }
        let parent = url.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".write-" + UUID().uuidString.lowercased())
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("create private file") }
        defer { close(fd); unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: payload)
        guard fsync(fd) == 0, rename(temporary.path, url.path) == 0 else {
            throw failure("persist file")
        }
        try fsyncDirectory(parent)
    }

    static func removeFile(_ url: URL) throws {
        if unlink(url.path) != 0 && errno != ENOENT {
            throw failure("remove private file")
        }
        try fsyncDirectory(url.deletingLastPathComponent())
    }

    static func fsyncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure("open directory") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw failure("persist directory") }
    }

    static func nowMs(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }
}

public struct AntigravityActionStore: Sendable {
    public static let defaultTimeout: TimeInterval = 2.5
    public static let maximumFileBytes = 256 * 1024
    private static let receiptRetentionSeconds: TimeInterval = 7 * 86400
    private static let tempCleanupAgeSeconds: TimeInterval = 120

    public let directory: URL
    public let requestsDirectory: URL
    public let receiptsDirectory: URL

    public init(dataDirectoryURL: URL) throws {
        let dirs = try AntigravityQueueIO.prepareDirectories(dataDirectoryURL: dataDirectoryURL)
        self.directory = dirs.root
        self.requestsDirectory = dirs.requests
        self.receiptsDirectory = dirs.receipts
    }

    public func requestURL(for requestId: String) -> URL {
        requestsDirectory.appendingPathComponent(requestId + ".json", isDirectory: false)
    }

    public func receiptURL(for requestId: String) -> URL {
        receiptsDirectory.appendingPathComponent(requestId + ".json", isDirectory: false)
    }

    public func submit(_ request: AntigravityActionRequest) throws {
        guard isValidRequest(request) else {
            throw AntigravityQueueIO.failure("invalid action request")
        }
        try AntigravityQueueIO.write(
            request,
            at: requestURL(for: request.requestId),
            maxBytes: Self.maximumFileBytes
        )
    }

    public func request(for requestId: String) throws -> AntigravityActionRequest? {
        guard let expectedUUID = UUID(uuidString: requestId),
              Self.isSafeIdentifier(requestId) else {
            return nil
        }
        let result = try AntigravityQueueIO.read(
            AntigravityActionRequest.self,
            at: requestURL(for: requestId),
            maxBytes: Self.maximumFileBytes
        )
        guard result == nil || result.flatMap({ UUID(uuidString: $0.requestId) }) == expectedUUID else {
            throw AntigravityQueueIO.failure("request identity mismatch")
        }
        return result
    }

    public func receipt(for requestId: String) throws -> AntigravityActionReceipt? {
        guard let expectedUUID = UUID(uuidString: requestId),
              Self.isSafeIdentifier(requestId) else {
            return nil
        }
        let result = try AntigravityQueueIO.read(
            AntigravityActionReceipt.self,
            at: receiptURL(for: requestId),
            maxBytes: Self.maximumFileBytes
        )
        guard result == nil || result.flatMap({ UUID(uuidString: $0.requestId) }) == expectedUUID else {
            throw AntigravityQueueIO.failure("receipt identity mismatch")
        }
        return result
    }

    public func saveReceipt(_ receipt: AntigravityActionReceipt) throws {
        guard UUID(uuidString: receipt.requestId) != nil,
              Self.isSafeIdentifier(receipt.requestId) else {
            throw AntigravityQueueIO.failure("invalid requestId")
        }
        try AntigravityQueueIO.write(
            receipt,
            at: receiptURL(for: receipt.requestId),
            maxBytes: Self.maximumFileBytes
        )
    }

    public func removeRequest(_ requestId: String) throws {
        guard UUID(uuidString: requestId) != nil,
              Self.isSafeIdentifier(requestId) else {
            return
        }
        try AntigravityQueueIO.removeFile(requestURL(for: requestId))
    }

    public func removeReceipt(_ requestId: String) throws {
        guard UUID(uuidString: requestId) != nil,
              Self.isSafeIdentifier(requestId) else {
            return
        }
        try AntigravityQueueIO.removeFile(receiptURL(for: requestId))
    }

    public func cleanupExpiredRequests(now: Date = Date()) throws {
        let nowMs = AntigravityQueueIO.nowMs(now)
        let nowSec = now.timeIntervalSince1970

        for dir in [requestsDirectory, receiptsDirectory] {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.lastPathComponent.hasPrefix(".write-") {
                var info = stat()
                if lstat(url.path, &info) == 0,
                   (info.st_mode & S_IFMT) == S_IFREG,
                   info.st_uid == getuid(),
                   nowSec - Double(info.st_mtimespec.tv_sec) > Self.tempCleanupAgeSeconds {
                    try? AntigravityQueueIO.removeFile(url)
                }
            }
        }

        let reqFiles = try FileManager.default.contentsOfDirectory(at: requestsDirectory, includingPropertiesForKeys: nil)
        for url in reqFiles where url.pathExtension == "json" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: stem) != nil, Self.isSafeIdentifier(stem) else { continue }
            if (try? receipt(for: stem)) != nil {
                try? AntigravityQueueIO.removeFile(url)
                continue
            }
            do {
                guard let decoded = try AntigravityQueueIO.read(
                    AntigravityActionRequest.self,
                    at: url,
                    maxBytes: Self.maximumFileBytes
                ) else { continue }
                if !isValidRequest(decoded) || decoded.requestId != stem {
                    try? AntigravityQueueIO.removeFile(url)
                } else if decoded.expiresAtMs <= nowMs {
                    try? saveReceipt(AntigravityActionReceipt(
                        requestId: stem,
                        state: .expired,
                        error: "Action request expired",
                        updatedAtMs: nowMs
                    ))
                    try? AntigravityQueueIO.removeFile(url)
                }
            } catch {
                try? AntigravityQueueIO.removeFile(url)
            }
        }

        let receiptFiles = try FileManager.default.contentsOfDirectory(at: receiptsDirectory, includingPropertiesForKeys: nil)
        for url in receiptFiles where url.pathExtension == "json" {
            var info = stat()
            if lstat(url.path, &info) == 0,
               (info.st_mode & S_IFMT) == S_IFREG,
               info.st_uid == getuid(),
               nowSec - Double(info.st_mtimespec.tv_sec) > Self.receiptRetentionSeconds {
                try? AntigravityQueueIO.removeFile(url)
            }
        }
    }

    private func isValidRequest(_ request: AntigravityActionRequest) -> Bool {
        guard request.version == 1,
              UUID(uuidString: request.requestId) != nil,
              Self.isSafeIdentifier(request.requestId),
              request.expiresAtMs >= request.createdAtMs else {
            return false
        }
        switch request.action {
        case .jumpToSnippet:
            if request.sessionId?.utf8.contains(0) == true
                || request.fingerprint?.utf8.contains(0) == true
                || request.role?.utf8.contains(0) == true
                || request.text?.utf8.contains(0) == true {
                return false
            }
            if let step = request.stepIndex, step < 0 { return false }
            if let turn = request.turnIndex, turn < 0 { return false }
            if let role = request.role, MessageRole(rawValue: role) == nil { return false }
            let hasSession = !(request.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let hasFingerprint = !(request.fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return hasSession || hasFingerprint || request.stepIndex != nil || request.turnIndex != nil
        case .insertQuote:
            guard let text = request.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.utf8.contains(0) else {
                return false
            }
            return true
        }
    }

    private static func isSafeIdentifier(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128, raw != ".", raw != ".." else { return false }
        return raw.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x2E
                || scalar.value == 0x5F
                || scalar.value == 0x2D
        }
    }
}

public struct AntigravityActionClient: Sendable {
    public static let defaultTimeout: TimeInterval = AntigravityActionStore.defaultTimeout
    public let dataDirectoryURL: URL

    public init(dataDirectoryURL: URL) {
        self.dataDirectoryURL = dataDirectoryURL.standardizedFileURL
    }

    public func perform(
        _ request: AntigravityActionRequest,
        timeout: TimeInterval = defaultTimeout,
        pollInterval: Duration = .milliseconds(50),
        beforePoll: (@Sendable () async -> Void)? = nil
    ) async -> AntigravityActionReceipt.State {
        let store: AntigravityActionStore
        do {
            store = try AntigravityActionStore(dataDirectoryURL: dataDirectoryURL)
        } catch {
            return .unavailable
        }
        try? store.cleanupExpiredRequests()
        if AntigravityQueueIO.nowMs() >= request.expiresAtMs {
            return .expired
        }
        do {
            try store.submit(request)
        } catch {
            return .failed
        }
        await beforePoll?()
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while !Task.isCancelled {
            if let found = try? store.receipt(for: request.requestId) {
                try? store.removeRequest(request.requestId)
                return found.state
            }
            if AntigravityQueueIO.nowMs() >= request.expiresAtMs {
                try? store.removeRequest(request.requestId)
                return .expired
            }
            if Date() >= deadline {
                break
            }
            try? await Task.sleep(for: pollInterval)
        }
        try? store.removeRequest(request.requestId)
        return .unavailable
    }
}
