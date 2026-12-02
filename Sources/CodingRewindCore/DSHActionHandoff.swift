// SPDX-License-Identifier: MIT

import Foundation

public struct DSHActionRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let requestId: String
    public let action: String
    public let sessionId: String
    public let createdAtMs: Int64
    public let expiresAtMs: Int64

    public init(
        version: Int = 1,
        requestId: String = UUID().uuidString,
        action: String = "openSession",
        sessionId: String,
        createdAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.version = version
        self.requestId = requestId
        self.action = action
        self.sessionId = sessionId
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
    }
}

public struct DSHActionReceipt: Codable, Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case succeeded
        case failed
        case expired
    }

    public let requestId: String
    public let state: State
    public let sessionId: String?
    public let error: String?
    public let updatedAtMs: Int64

    public init(
        requestId: String,
        state: State,
        sessionId: String? = nil,
        error: String? = nil,
        updatedAtMs: Int64
    ) {
        self.requestId = requestId
        self.state = state
        self.sessionId = sessionId
        self.error = error
        self.updatedAtMs = updatedAtMs
    }
}

public struct DSHCaptureBridgeRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let captureId: String
    public let text: String
    public let sessionId: String?
    public let sessionTitle: String?
    public let messages: [DSHSnapshotMessage]?
    public let createdAtMs: Int64
    public let expiresAtMs: Int64

    public init(
        version: Int = 1,
        captureId: String = UUID().uuidString,
        text: String,
        sessionId: String? = nil,
        sessionTitle: String? = nil,
        messages: [DSHSnapshotMessage]? = nil,
        createdAtMs: Int64,
        expiresAtMs: Int64
    ) {
        self.version = version
        self.captureId = captureId
        self.text = text
        self.sessionId = sessionId
        self.sessionTitle = sessionTitle
        self.messages = messages
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
    }
}

public struct DSHCaptureBridgeReceipt: Codable, Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case saved
        case queuedOffline = "queued_offline"
        case failed
    }

    public let captureId: String
    public let state: State
    public let clipId: String?
    public let error: String?
    public let updatedAtMs: Int64

    public init(
        captureId: String,
        state: State,
        clipId: String? = nil,
        error: String? = nil,
        updatedAtMs: Int64
    ) {
        self.captureId = captureId
        self.state = state
        self.clipId = clipId
        self.error = error
        self.updatedAtMs = updatedAtMs
    }
}

public struct DSHActionStore: Sendable {
    public static let defaultTimeout: TimeInterval = 2.5
    private static let maximumFileBytes = 256 * 1024
    private static let queue = PrivateFileQueue(label: "DSH action handoff", maxBytes: maximumFileBytes)

    public let directory: URL
    public let requestsDirectory: URL
    public let receiptsDirectory: URL

    public init(dataDirectoryURL: URL) throws {
        let dirs = try Self.queue.prepareDirectories(
            dataDirectoryURL: dataDirectoryURL,
            subdirectory: "dsh-actions"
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

    public func submitOpenSession(
        sessionID: String,
        lifetime: TimeInterval = 5,
        now: Date = Date()
    ) throws -> DSHActionRequest {
        guard let cleaned = DSHCaptureContext.sanitizeSessionID(sessionID) else {
            throw Self.queue.failure("invalid session ID")
        }
        let createdMs = PrivateFileQueue.nowMs(now)
        let expiresMs = createdMs + Int64(max(1.0, lifetime) * 1000.0)
        let request = DSHActionRequest(
            version: 1,
            requestId: UUID().uuidString,
            action: "openSession",
            sessionId: cleaned,
            createdAtMs: createdMs,
            expiresAtMs: expiresMs
        )
        try Self.queue.write(request, at: requestURL(for: request.requestId))
        return request
    }

    public func receipt(for requestId: String) throws -> DSHActionReceipt? {
        guard let expectedUUID = UUID(uuidString: requestId) else { return nil }
        let result = try Self.queue.read(DSHActionReceipt.self, at: receiptURL(for: requestId))
        guard result == nil || result.flatMap({ UUID(uuidString: $0.requestId) }) == expectedUUID else {
            throw Self.queue.failure("receipt identity mismatch")
        }
        return result
    }

    public func saveReceipt(_ receipt: DSHActionReceipt) throws {
        guard UUID(uuidString: receipt.requestId) != nil else {
            throw Self.queue.failure("invalid requestId")
        }
        try Self.queue.write(receipt, at: receiptURL(for: receipt.requestId))
    }

    public func removeRequest(_ requestId: String) throws {
        guard UUID(uuidString: requestId) != nil else { return }
        try Self.queue.removeFile(requestURL(for: requestId))
    }

    public func openSession(
        sessionID: String,
        timeout: TimeInterval = defaultTimeout,
        pollInterval: Duration = .milliseconds(50),
        beforePoll: (@Sendable () async -> Void)? = nil
    ) async -> Bool {
        let request: DSHActionRequest
        do {
            request = try submitOpenSession(sessionID: sessionID, lifetime: max(timeout + 2, 5))
        } catch {
            return false
        }
        await beforePoll?()
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while !Task.isCancelled {
            if let found = try? receipt(for: request.requestId) {
                try? removeRequest(request.requestId)
                return found.state == .succeeded
            }
            if Date() >= deadline {
                break
            }
            try? await Task.sleep(for: pollInterval)
        }
        try? removeRequest(request.requestId)
        return false
    }
}

public struct DSHCaptureBridgeStore: Sendable {
    public static let maximumTextBytes = 256 * 1024
    public static let maximumFileBytes = 4 * 1024 * 1024
    private static let queue = PrivateFileQueue(label: "DSH capture bridge", maxBytes: maximumFileBytes)

    public let directory: URL
    public let requestsDirectory: URL
    public let receiptsDirectory: URL

    public init(dataDirectoryURL: URL) throws {
        let dirs = try Self.queue.prepareDirectories(
            dataDirectoryURL: dataDirectoryURL,
            subdirectory: "dsh-captures"
        )
        self.directory = dirs.root
        self.requestsDirectory = dirs.requests
        self.receiptsDirectory = dirs.receipts
    }

    public func requestURL(for captureId: String) -> URL {
        requestsDirectory.appendingPathComponent(captureId + ".json", isDirectory: false)
    }

    public func receiptURL(for captureId: String) -> URL {
        receiptsDirectory.appendingPathComponent(captureId + ".json", isDirectory: false)
    }

    public func submit(_ request: DSHCaptureBridgeRequest) throws {
        guard UUID(uuidString: request.captureId) != nil else {
            throw Self.queue.failure("invalid captureId")
        }
        try Self.queue.write(request, at: requestURL(for: request.captureId))
    }

    public func receipt(for captureId: String) throws -> DSHCaptureBridgeReceipt? {
        guard let expectedUUID = UUID(uuidString: captureId) else { return nil }
        let result = try Self.queue.read(DSHCaptureBridgeReceipt.self, at: receiptURL(for: captureId))
        guard result == nil || result.flatMap({ UUID(uuidString: $0.captureId) }) == expectedUUID else {
            throw Self.queue.failure("receipt identity mismatch")
        }
        return result
    }

    public func consumeAndRecordReceipt(_ receipt: DSHCaptureBridgeReceipt) throws {
        guard UUID(uuidString: receipt.captureId) != nil else {
            throw Self.queue.failure("invalid captureId")
        }
        try Self.queue.write(receipt, at: receiptURL(for: receipt.captureId))
        try Self.queue.removeFile(requestURL(for: receipt.captureId))
    }

    public func pendingRequests(now: Date = Date()) throws -> [DSHCaptureBridgeRequest] {
        let nowMs = PrivateFileQueue.nowMs(now)
        let files = try FileManager.default.contentsOfDirectory(
            at: requestsDirectory,
            includingPropertiesForKeys: nil
        )
        var valid: [DSHCaptureBridgeRequest] = []

        for url in files where url.pathExtension == "json" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: stem) != nil else { continue }
            if (try? receipt(for: stem)) != nil {
                try? Self.queue.removeFile(url)
                continue
            }
            let decoded: DSHCaptureBridgeRequest?
            do {
                decoded = try Self.queue.read(DSHCaptureBridgeRequest.self, at: url)
            } catch {
                try? consumeAndRecordReceipt(
                    DSHCaptureBridgeReceipt(
                        captureId: stem,
                        state: .failed,
                        error: "invalid capture request",
                        updatedAtMs: nowMs
                    )
                )
                continue
            }
            guard let request = decoded else { continue }
            let trimmedText = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard request.version == 1,
                  let stemUUID = UUID(uuidString: stem),
                  UUID(uuidString: request.captureId) == stemUUID,
                  !trimmedText.isEmpty,
                  !request.text.utf8.contains(0),
                  request.text.utf8.count <= Self.maximumTextBytes,
                  request.expiresAtMs > request.createdAtMs else {
                try? consumeAndRecordReceipt(
                    DSHCaptureBridgeReceipt(
                        captureId: stem,
                        state: .failed,
                        error: "rejected capture request",
                        updatedAtMs: nowMs
                    )
                )
                continue
            }
            if request.expiresAtMs <= nowMs {
                try? consumeAndRecordReceipt(
                    DSHCaptureBridgeReceipt(
                        captureId: stem,
                        state: .failed,
                        error: "capture request expired",
                        updatedAtMs: nowMs
                    )
                )
                continue
            }
            valid.append(request)
        }

        return valid.sorted { lhs, rhs in
            if lhs.createdAtMs != rhs.createdAtMs {
                return lhs.createdAtMs < rhs.createdAtMs
            }
            return lhs.captureId < rhs.captureId
        }
    }
}
