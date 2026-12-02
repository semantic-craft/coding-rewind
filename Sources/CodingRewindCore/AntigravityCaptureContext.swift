// SPDX-License-Identifier: MIT

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

public struct AntigravityConversationID: Equatable, Sendable {
    fileprivate let uuid: UUID

    package init?(conversationID rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              let uuid = UUID(uuidString: trimmed) else {
            return nil
        }
        self.uuid = uuid
    }

    package init?(sourceURL: String) {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "conversation://"
        guard trimmed.count > prefix.count,
              trimmed.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else {
            return nil
        }
        let rawRemainder = String(trimmed.dropFirst(prefix.count))
        guard rawRemainder.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !rawRemainder.hasPrefix("/") else {
            return nil
        }
        let remainder = rawRemainder.hasSuffix("/") ? String(rawRemainder.dropLast()) : rawRemainder
        guard !remainder.isEmpty, !remainder.contains("/") else {
            return nil
        }
        self.init(conversationID: remainder)
    }

    package init?(webAreaURL: URL) {
        guard let components = URLComponents(url: webAreaURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              components.host == "127.0.0.1",
              components.user == nil, components.password == nil,
              components.percentEncodedPath.hasPrefix("/c/") else {
            return nil
        }
        let afterPrefix = components.percentEncodedPath.dropFirst(3)
        guard !afterPrefix.hasPrefix("/") else { return nil }
        let rawUUID = afterPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rawUUID.contains("/"), let uuid = UUID(uuidString: rawUUID) else {
            return nil
        }
        self.uuid = uuid
    }

    public var rawValue: String { uuid.uuidString.lowercased() }

    public var backlink: String { "conversation://\(rawValue)" }
}

public struct AntigravityCaptureContext: Sendable {
    package static let maximumTranscriptBytes = 32 * 1024 * 1024

    private let brainDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.brainDirectory = homeDirectory.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
    }

    package func resolve(
        conversationID: AntigravityConversationID,
        selectedText: String,
        sessionTitle: String,
        preferredStepIndex: Int? = nil,
        preferredRole: ConversationContextSlicer.Role? = nil
    ) async -> CaptureContext? {
        let rawSessionID = conversationID.rawValue
        let sessionDirectory = brainDirectory.appendingPathComponent(rawSessionID, isDirectory: true)
        let systemGeneratedDirectory = sessionDirectory.appendingPathComponent(".system_generated", isDirectory: true)
        let logsDirectory = systemGeneratedDirectory.appendingPathComponent("logs", isDirectory: true)
        let transcript = logsDirectory.appendingPathComponent("transcript.jsonl", isDirectory: false)
        let task = Task.detached {
            guard Self.isRealDirectory(sessionDirectory),
                  Self.isRealDirectory(systemGeneratedDirectory),
                  Self.isRealDirectory(logsDirectory),
                  let messages = try? Self.readMessages(from: transcript) else {
                return nil as CaptureContext?
            }
            if let preferredStepIndex, preferredStepIndex >= 0 {
                for index in messages.indices {
                    let message = messages[index]
                    guard message.stepIndex == preferredStepIndex,
                          preferredRole == nil || message.role == preferredRole else {
                        continue
                    }
                    if let anchored = ConversationContextSlicer.slice(
                        selectedText: selectedText,
                        messages: messages,
                        anchor: .explicitIndex(index),
                        sessionTitle: sessionTitle,
                        sessionID: rawSessionID
                    ) {
                        return anchored
                    }
                }
            }
            return ConversationContextSlicer.slice(
                selectedText: selectedText,
                messages: messages,
                anchor: .uniqueSubstring,
                sessionTitle: sessionTitle,
                sessionID: rawSessionID
            )
        }
        return await task.value
    }

    private static func parseMessage(record: [String: Any]) throws -> ConversationContextSlicer.Message? {
        let stepType = (record["type"] as? String) ?? (record["event"] as? [String: Any])?["type"] as? String
        let userInput = record["userInput"] as? [String: Any]
        let role: ConversationContextSlicer.Role
        switch stepType {
        case "USER_INPUT":
            let source = (record["source"] as? String) ?? (userInput?["source"] as? String) ?? "USER"
            guard source == "USER" || source == "USER_EXPLICIT" else { return nil }
            role = .user
        case "PLANNER_RESPONSE", "MODEL_OUTPUT":
            role = .assistant
        case .some:
            return nil
        case nil:
            throw CocoaError(.fileReadCorruptFile)
        }

        let content = record["content"] ?? userInput?["content"] ?? record["text"]
        let text: String
        switch content {
        case let string as String:
            text = string
        case let parts as [[String: Any]]:
            text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        case nil:
            guard role == .user else { return nil }
            text = ""
        default:
            throw CocoaError(.fileReadCorruptFile)
        }
        let truncatedByHost = (record["truncated_fields"] as? [String])?.contains("content") == true
        let stepIndex = parseStepIndex(record["step_index"])
        return ConversationContextSlicer.Message(
            role: role,
            matchText: text,
            truncatedByHost: truncatedByHost,
            stepIndex: stepIndex
        )
    }

    private static func parseStepIndex(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number),
              let value = Int(exactly: number),
              value >= 0 else {
            return nil
        }
        return value
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    package static func readMessages(from transcript: URL) throws -> [ConversationContextSlicer.Message] {
        let fd = open(transcript.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_uid == getuid(),
              st.st_size >= 0 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        guard st.st_size <= Int64(maximumTranscriptBytes) else {
            close(fd)
            throw CocoaError(.fileReadTooLarge)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard st.st_size > 0 else { return [] }
        let bytes = try handle.read(upToCount: maximumTranscriptBytes + 1) ?? Data()
        guard bytes.count <= maximumTranscriptBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        guard !bytes.isEmpty else { return [] }
        return bytes.split(separator: 0x0a).compactMap { line in
            guard !line.isEmpty,
                  let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                return nil
            }
            return try? parseMessage(record: record)
        }
    }
}
