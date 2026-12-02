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
        let createdMs = PrivateFileQueue.nowMs(now)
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
        let createdMs = PrivateFileQueue.nowMs(now)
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

public struct AntigravityActionStore: Sendable {
    public static let defaultTimeout: TimeInterval = 2.5
    public static let maximumFileBytes = 256 * 1024
    private static let queue = PrivateFileQueue(label: "Antigravity action handoff", maxBytes: maximumFileBytes)
    private static let receiptRetentionSeconds: TimeInterval = 7 * 86400
    private static let tempCleanupAgeSeconds: TimeInterval = 120

    public let directory: URL
    public let requestsDirectory: URL
    public let receiptsDirectory: URL

    public init(dataDirectoryURL: URL) throws {
        let dirs = try Self.queue.prepareDirectories(
            dataDirectoryURL: dataDirectoryURL,
            subdirectory: "antigravity-actions",
            createDataDirectory: true
        )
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
            throw Self.queue.failure("invalid action request")
        }
        try Self.queue.write(
            request,
            at: requestURL(for: request.requestId),
            enforceSizeLimit: true
        )
    }

    public func request(for requestId: String) throws -> AntigravityActionRequest? {
        guard let expectedUUID = UUID(uuidString: requestId),
              Self.isSafeIdentifier(requestId) else {
            return nil
        }
        let result = try Self.queue.read(AntigravityActionRequest.self, at: requestURL(for: requestId))
        guard result == nil || result.flatMap({ UUID(uuidString: $0.requestId) }) == expectedUUID else {
            throw Self.queue.failure("request identity mismatch")
        }
        return result
    }

    public func receipt(for requestId: String) throws -> AntigravityActionReceipt? {
        guard let expectedUUID = UUID(uuidString: requestId),
              Self.isSafeIdentifier(requestId) else {
            return nil
        }
        let result = try Self.queue.read(AntigravityActionReceipt.self, at: receiptURL(for: requestId))
        guard result == nil || result.flatMap({ UUID(uuidString: $0.requestId) }) == expectedUUID else {
            throw Self.queue.failure("receipt identity mismatch")
        }
        return result
    }

    public func saveReceipt(_ receipt: AntigravityActionReceipt) throws {
        guard UUID(uuidString: receipt.requestId) != nil,
              Self.isSafeIdentifier(receipt.requestId) else {
            throw Self.queue.failure("invalid requestId")
        }
        try Self.queue.write(
            receipt,
            at: receiptURL(for: receipt.requestId),
            enforceSizeLimit: true
        )
    }

    public func removeRequest(_ requestId: String) throws {
        guard UUID(uuidString: requestId) != nil,
              Self.isSafeIdentifier(requestId) else {
            return
        }
        try Self.queue.removeFile(requestURL(for: requestId))
    }

    public func removeReceipt(_ requestId: String) throws {
        guard UUID(uuidString: requestId) != nil,
              Self.isSafeIdentifier(requestId) else {
            return
        }
        try Self.queue.removeFile(receiptURL(for: requestId))
    }

    public func cleanupExpiredRequests(now: Date = Date()) throws {
        let nowMs = PrivateFileQueue.nowMs(now)
        let nowSec = now.timeIntervalSince1970

        for dir in [requestsDirectory, receiptsDirectory] {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.lastPathComponent.hasPrefix(".write-") {
                var info = stat()
                if lstat(url.path, &info) == 0,
                   (info.st_mode & S_IFMT) == S_IFREG,
                   info.st_uid == getuid(),
                   nowSec - Double(info.st_mtimespec.tv_sec) > Self.tempCleanupAgeSeconds {
                    try? Self.queue.removeFile(url)
                }
            }
        }

        let reqFiles = try FileManager.default.contentsOfDirectory(at: requestsDirectory, includingPropertiesForKeys: nil)
        for url in reqFiles where url.pathExtension == "json" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: stem) != nil, Self.isSafeIdentifier(stem) else { continue }
            if (try? receipt(for: stem)) != nil {
                try? Self.queue.removeFile(url)
                continue
            }
            do {
                guard let decoded = try Self.queue.read(AntigravityActionRequest.self, at: url) else { continue }
                if !isValidRequest(decoded) || decoded.requestId != stem {
                    try? Self.queue.removeFile(url)
                } else if decoded.expiresAtMs <= nowMs {
                    try? saveReceipt(AntigravityActionReceipt(
                        requestId: stem,
                        state: .expired,
                        error: "Action request expired",
                        updatedAtMs: nowMs
                    ))
                    try? Self.queue.removeFile(url)
                }
            } catch {
                try? Self.queue.removeFile(url)
            }
        }

        let receiptFiles = try FileManager.default.contentsOfDirectory(at: receiptsDirectory, includingPropertiesForKeys: nil)
        for url in receiptFiles where url.pathExtension == "json" {
            var info = stat()
            if lstat(url.path, &info) == 0,
               (info.st_mode & S_IFMT) == S_IFREG,
               info.st_uid == getuid(),
               nowSec - Double(info.st_mtimespec.tv_sec) > Self.receiptRetentionSeconds {
                try? Self.queue.removeFile(url)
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
        if PrivateFileQueue.nowMs() >= request.expiresAtMs {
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
            if PrivateFileQueue.nowMs() >= request.expiresAtMs {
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
