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
        var messages: [ConversationContextSlicer.Message] = []
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let total = raw.count
            var offset = 0
            while offset < total {
                let start = base.advanced(by: offset)
                let remaining = total - offset
                let length: Int
                if let newline = memchr(start, 0x0a, remaining) {
                    length = UnsafeRawPointer(start).distance(to: UnsafeRawPointer(newline))
                    offset += length + 1
                } else {
                    length = remaining
                    offset = total
                }
                guard length > 0, Self.mightYieldMessage(start, count: length) else { continue }
                autoreleasepool {
                    let slice = Data(
                        bytesNoCopy: UnsafeMutableRawPointer(mutating: start),
                        count: length,
                        deallocator: .none
                    )
                    guard let record = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any],
                          let message = try? parseMessage(record: record) else {
                        return
                    }
                    messages.append(message)
                }
            }
        }
        return messages
    }

    @inline(__always)
    private static func loadSIMD16(_ base: UnsafePointer<UInt8>, at offset: Int) -> SIMD16<UInt8> {
        UnsafeRawPointer(base).loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
    }

    @inline(__always)
    private static func matchLiteral(
        _ ptr: UnsafePointer<UInt8>,
        _ count: Int,
        at offset: Int,
        _ literal: StaticString
    ) -> Bool {
        let length = literal.utf8CodeUnitCount
        guard offset >= 0, offset + length <= count else { return false }
        return memcmp(ptr.advanced(by: offset), literal.utf8Start, length) == 0
    }

    // Fail-open RFC-8259 byte pre-filter: returns true whenever a JSON line contains `\u`
    // (which could escape a target key/value), literal `"USER_INPUT"`, or an assistant step
    // type (`"PLANNER_RESPONSE"`/`"MODEL_OUTPUT"`) alongside `"content"`, `"text"`, or `"userInput"`.
    package static func mightYieldMessage(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard count >= 2 else { return false }

        let vBackslash = SIMD16<UInt8>(repeating: 0x5C)
        let vLowerU = SIMD16<UInt8>(repeating: 0x75)
        let vUnder = SIMD16<UInt8>(repeating: 0x5F)
        let vCapI = SIMD16<UInt8>(repeating: 0x49)
        let vCapR = SIMD16<UInt8>(repeating: 0x52)
        let vCapO = SIMD16<UInt8>(repeating: 0x4F)

        var sawAssistantType = false
        var i = 0
        let limit1 = count - 16
        while i < limit1 {
            let v0 = loadSIMD16(ptr, at: i)
            let v1 = loadSIMD16(ptr, at: i + 1)
            let hitU = (v0 .== vBackslash) .& (v1 .== vLowerU)
            let hitType = (v0 .== vUnder) .& ((v1 .== vCapI) .| (v1 .== vCapR) .| (v1 .== vCapO))
            let hit = hitU .| hitType
            if any(hit) {
                for lane in 0..<16 where hit[lane] {
                    let k = i + lane
                    if ptr[k] == 0x5C {
                        return true
                    }
                    let b1 = ptr[k + 1]
                    if b1 == 0x49 {
                        if matchLiteral(ptr, count, at: k - 5, #""USER_INPUT""#) {
                            return true
                        }
                    } else if b1 == 0x52 {
                        if matchLiteral(ptr, count, at: k - 8, #""PLANNER_RESPONSE""#) {
                            sawAssistantType = true
                        }
                    } else if b1 == 0x4F {
                        if matchLiteral(ptr, count, at: k - 6, #""MODEL_OUTPUT""#) {
                            sawAssistantType = true
                        }
                    }
                }
            }
            i += 16
        }
        let tailEnd1 = count - 1
        while i < tailEnd1 {
            let b0 = ptr[i]
            if b0 == 0x5C && ptr[i + 1] == 0x75 {
                return true
            }
            if b0 == 0x5F {
                let b1 = ptr[i + 1]
                if b1 == 0x49 && matchLiteral(ptr, count, at: i - 5, #""USER_INPUT""#) {
                    return true
                } else if b1 == 0x52 && matchLiteral(ptr, count, at: i - 8, #""PLANNER_RESPONSE""#) {
                    sawAssistantType = true
                } else if b1 == 0x4F && matchLiteral(ptr, count, at: i - 6, #""MODEL_OUTPUT""#) {
                    sawAssistantType = true
                }
            }
            i += 1
        }

        guard sawAssistantType else { return false }

        let vQuote = SIMD16<UInt8>(repeating: 0x22)
        let vC = SIMD16<UInt8>(repeating: 0x63)
        let vO = SIMD16<UInt8>(repeating: 0x6F)
        let vT = SIMD16<UInt8>(repeating: 0x74)
        let vE = SIMD16<UInt8>(repeating: 0x65)
        let vS = SIMD16<UInt8>(repeating: 0x73)

        var j = 0
        let limit2 = count - 17
        while j < limit2 {
            let v0 = loadSIMD16(ptr, at: j)
            let v1 = loadSIMD16(ptr, at: j + 1)
            let v2 = loadSIMD16(ptr, at: j + 2)
            let hit = (v0 .== vQuote) .& (
                ((v1 .== vC) .& (v2 .== vO))
                .| ((v1 .== vT) .& (v2 .== vE))
                .| ((v1 .== vLowerU) .& (v2 .== vS))
            )
            if any(hit) {
                for lane in 0..<16 where hit[lane] {
                    let k = j + lane
                    let b1 = ptr[k + 1]
                    if b1 == 0x63 {
                        if matchLiteral(ptr, count, at: k, #""content""#) { return true }
                    } else if b1 == 0x74 {
                        if matchLiteral(ptr, count, at: k, #""text""#) { return true }
                    } else if b1 == 0x75 {
                        if matchLiteral(ptr, count, at: k, #""userInput""#) { return true }
                    }
                }
            }
            j += 16
        }
        let tailEnd2 = count - 5
        while j < tailEnd2 {
            if ptr[j] == 0x22 {
                let b1 = ptr[j + 1]
                if b1 == 0x63 && matchLiteral(ptr, count, at: j, #""content""#) { return true }
                if b1 == 0x74 && matchLiteral(ptr, count, at: j, #""text""#) { return true }
                if b1 == 0x75 && matchLiteral(ptr, count, at: j, #""userInput""#) { return true }
            }
            j += 1
        }
        return false
    }
}
