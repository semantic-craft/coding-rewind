// SPDX-License-Identifier: MIT

import Foundation

extension MemosWireFormat {
    private struct CodeFenceState {
        let character: Character
        let length: Int
    }

    private static func updateCodeFenceState(_ state: inout CodeFenceState?, line: Substring) {
        var cursor = line.startIndex
        var leadingSpaces = 0
        while cursor < line.endIndex && line[cursor] == " " && leadingSpaces < 4 {
            leadingSpaces += 1
            cursor = line.index(after: cursor)
        }
        guard leadingSpaces <= 3, cursor < line.endIndex else { return }

        let marker = line[cursor]
        guard marker == "`" || marker == "~" else { return }

        var markerCount = 0
        while cursor < line.endIndex && line[cursor] == marker {
            markerCount += 1
            cursor = line.index(after: cursor)
        }
        guard markerCount >= 3 else { return }
        let remainder = line[cursor...]

        if let active = state {
            if marker == active.character,
               markerCount >= active.length,
               remainder.allSatisfy({ $0 == " " || $0 == "\t" }) {
                state = nil
            }
        } else {
            if marker == "`" && remainder.contains("`") {
                return
            }
            state = CodeFenceState(character: marker, length: markerCount)
        }
    }

    public static func closeUnbalancedCodeFence(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var fenceState: CodeFenceState?
        for line in lines {
            updateCodeFenceState(&fenceState, line: line)
        }
        guard let active = fenceState else {
            return text
        }
        let closingFence = String(repeating: active.character, count: active.length)
        if text.hasSuffix("\n") || text.hasSuffix("\r") {
            return text + closingFence
        }
        return text + "\n" + closingFence
    }

    public static let maxContextCommentUTF8Bytes = 7_680

    private static func truncateUTF8ScalarSafe(_ text: String, maxBytes: Int, appendEllipsis: Bool) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes {
            return text
        }
        let ellipsis = appendEllipsis ? "…" : ""
        let ellipsisBytes = ellipsis.utf8.count
        let contentBudget = maxBytes - ellipsisBytes
        guard contentBudget > 0 else {
            return truncateUTF8ScalarSafe(text, maxBytes: maxBytes, appendEllipsis: false)
        }
        var collectedBytes = 0
        var endIndex = text.startIndex
        for idx in text.unicodeScalars.indices {
            let scalar = text.unicodeScalars[idx]
            let scalarBytes = scalar.utf8.count
            if collectedBytes + scalarBytes > contentBudget {
                break
            }
            collectedBytes += scalarBytes
            endIndex = text.unicodeScalars.index(after: idx)
        }
        var prefix = String(text.unicodeScalars[..<endIndex])
        while let last = prefix.last, last == " " || last == "\t" {
            prefix.removeLast()
        }
        return prefix + ellipsis
    }

    private static func truncateMarkdownPreservingFences(_ text: String, maxUTF8Bytes: Int) -> String {
        guard maxUTF8Bytes > 0 else { return "" }
        let closedFull = closeUnbalancedCodeFence(text)
        if closedFull.utf8.count <= maxUTF8Bytes {
            return closedFull
        }
        var candidateBudget = maxUTF8Bytes
        for _ in 0..<6 {
            guard candidateBudget > 0 else { return "" }
            let truncated = truncateUTF8ScalarSafe(text, maxBytes: candidateBudget, appendEllipsis: candidateBudget >= 6)
            let closed = closeUnbalancedCodeFence(truncated)
            if closed.utf8.count <= maxUTF8Bytes {
                return closed
            }
            let overflow = closed.utf8.count - maxUTF8Bytes
            candidateBudget -= max(overflow, 4)
        }
        return truncateUTF8ScalarSafe(text, maxBytes: maxUTF8Bytes, appendEllipsis: false)
    }

    public static func formatContextComment(_ context: CaptureContext) -> String {
        let singleLineTitle = context.sessionTitle
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let singleLineID = context.sessionID?
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var fixedHeaderLines: [String] = [contextCommentMarker]
        if !singleLineTitle.isEmpty {
            fixedHeaderLines.append("Session Title: \(singleLineTitle)")
        }
        if let singleLineID, !singleLineID.isEmpty {
            fixedHeaderLines.append("Session ID: \(singleLineID)")
        }
        if let stepIndex = context.messageAnchor?.stepIndex {
            fixedHeaderLines.append("Step Index: \(stepIndex)")
        }
        if let turnIndex = context.messageAnchor?.turnIndex {
            fixedHeaderLines.append("Turn Index: \(turnIndex)")
        }
        if let role = context.messageAnchor?.role {
            fixedHeaderLines.append("Message Role: \(role.rawValue)")
        }

        let promptText = context.prompt
        let leadHeading: String?
        let leadRawText: String?
        switch context.lead {
        case .sessionOpening(let text) where !text.isEmpty:
            leadHeading = "### Session Opening"
            leadRawText = text
        case .pageLead(let text) where !text.isEmpty:
            leadHeading = "### Page Lead"
            leadRawText = text
        default:
            leadHeading = nil
            leadRawText = nil
        }

        func renderFull(
            headers: [String],
            prompt: String?,
            lead: (heading: String, text: String)?,
            turns: [String]
        ) -> String {
            var headerLines = headers
            if let prompt, !prompt.isEmpty {
                headerLines.append("Prompt: \(prompt)")
            }
            var blocks: [String] = [headerLines.joined(separator: "\n")]
            if let lead, !lead.text.isEmpty {
                blocks.append("\(lead.heading)\n\(lead.text)")
            }
            if !turns.isEmpty {
                blocks.append("### Recent Turns\n\(turns.joined(separator: "\n"))")
            }
            return blocks.joined(separator: "\n\n")
        }

        let closedPrompt = promptText.isEmpty ? nil : closeUnbalancedCodeFence(promptText)
        let closedLead: (heading: String, text: String)? = if let leadHeading, let leadRawText {
            (leadHeading, closeUnbalancedCodeFence(leadRawText))
        } else {
            nil
        }
        let fullTurnLines = context.recentTurns.map { "\($0.role): \(closeUnbalancedCodeFence($0.text))" }

        let fastPath = renderFull(
            headers: fixedHeaderLines,
            prompt: closedPrompt,
            lead: closedLead,
            turns: fullTurnLines
        )
        if fastPath.utf8.count <= maxContextCommentUTF8Bytes {
            return fastPath
        }

        // Step 1: Truncate Recent Turns first while keeping headers, Prompt, and Session Opening / Page Lead intact.
        let baseWithoutTurns = renderFull(
            headers: fixedHeaderLines,
            prompt: closedPrompt,
            lead: closedLead,
            turns: []
        )
        if baseWithoutTurns.utf8.count <= maxContextCommentUTF8Bytes {
            let turnsSectionOverhead = "\n\n### Recent Turns\n".utf8.count
            let remainingForTurns = maxContextCommentUTF8Bytes - baseWithoutTurns.utf8.count - turnsSectionOverhead
            var keptTurns: [String] = []
            if remainingForTurns > 0, !context.recentTurns.isEmpty {
                var usedBytes = 0
                // Prefer the most recent turns (tail of the slice) when truncating.
                for idx in stride(from: context.recentTurns.count - 1, through: 0, by: -1) {
                    let turnLine = fullTurnLines[idx]
                    let separatorBytes = keptTurns.isEmpty ? 0 : 1
                    let lineBytes = turnLine.utf8.count + separatorBytes
                    if usedBytes + lineBytes <= remainingForTurns {
                        keptTurns.append(turnLine)
                        usedBytes += lineBytes
                    } else if keptTurns.isEmpty {
                        let rolePrefix = "\(context.recentTurns[idx].role): "
                        let availableForBody = remainingForTurns - rolePrefix.utf8.count
                        if availableForBody >= 12 {
                            let truncatedBody = truncateMarkdownPreservingFences(
                                context.recentTurns[idx].text,
                                maxUTF8Bytes: availableForBody
                            )
                            if !truncatedBody.isEmpty {
                                keptTurns.append(rolePrefix + truncatedBody)
                            }
                        }
                        break
                    } else {
                        break
                    }
                }
                keptTurns.reverse()
            }
            let result = renderFull(
                headers: fixedHeaderLines,
                prompt: closedPrompt,
                lead: closedLead,
                turns: keptTurns
            )
            if result.utf8.count <= maxContextCommentUTF8Bytes {
                return result
            }
        }

        // Step 2: Drop Recent Turns and budget Prompt + Session Opening / Page Lead while preserving Session ID & anchors.
        var compactedHeaders: [String] = [contextCommentMarker]
        if !singleLineTitle.isEmpty {
            let cappedTitle = truncateUTF8ScalarSafe(singleLineTitle, maxBytes: 512, appendEllipsis: true)
            compactedHeaders.append("Session Title: \(cappedTitle)")
        }
        if let singleLineID, !singleLineID.isEmpty {
            compactedHeaders.append("Session ID: \(singleLineID)")
        }
        if let stepIndex = context.messageAnchor?.stepIndex {
            compactedHeaders.append("Step Index: \(stepIndex)")
        }
        if let turnIndex = context.messageAnchor?.turnIndex {
            compactedHeaders.append("Turn Index: \(turnIndex)")
        }
        if let role = context.messageAnchor?.role {
            compactedHeaders.append("Message Role: \(role.rawValue)")
        }

        let headersOnlyBytes = compactedHeaders.joined(separator: "\n").utf8.count
        var availableBodyBytes = max(0, maxContextCommentUTF8Bytes - headersOnlyBytes)

        let promptOverhead = promptText.isEmpty ? 0 : "\nPrompt: ".utf8.count
        let leadOverhead = leadHeading.map { "\n\n\($0)\n".utf8.count } ?? 0

        let finalPrompt: String?
        let finalLead: (heading: String, text: String)?

        if !promptText.isEmpty, let leadHeading, let leadRawText {
            let netAvailable = max(0, availableBodyBytes - promptOverhead - leadOverhead)
            let desiredLeadBytes = closedLead?.text.utf8.count ?? 0
            let desiredPromptBytes = closedPrompt?.utf8.count ?? 0
            let leadShare = min(desiredLeadBytes, max(min(netAvailable / 3, 1_536), netAvailable - min(desiredPromptBytes, netAvailable)))
            let promptShare = max(0, netAvailable - leadShare)
            let truncatedPrompt = truncateMarkdownPreservingFences(promptText, maxUTF8Bytes: promptShare)
            let unusedPromptBytes = max(0, promptShare - truncatedPrompt.utf8.count)
            let truncatedLead = truncateMarkdownPreservingFences(leadRawText, maxUTF8Bytes: leadShare + unusedPromptBytes)
            finalPrompt = truncatedPrompt.isEmpty ? nil : truncatedPrompt
            finalLead = truncatedLead.isEmpty ? nil : (leadHeading, truncatedLead)
        } else if !promptText.isEmpty {
            availableBodyBytes = max(0, availableBodyBytes - promptOverhead)
            let truncatedPrompt = truncateMarkdownPreservingFences(promptText, maxUTF8Bytes: availableBodyBytes)
            finalPrompt = truncatedPrompt.isEmpty ? nil : truncatedPrompt
            finalLead = nil
        } else if let leadHeading, let leadRawText {
            availableBodyBytes = max(0, availableBodyBytes - leadOverhead)
            let truncatedLead = truncateMarkdownPreservingFences(leadRawText, maxUTF8Bytes: availableBodyBytes)
            finalPrompt = nil
            finalLead = truncatedLead.isEmpty ? nil : (leadHeading, truncatedLead)
        } else {
            finalPrompt = nil
            finalLead = nil
        }

        let budgeted = renderFull(
            headers: compactedHeaders,
            prompt: finalPrompt,
            lead: finalLead,
            turns: []
        )
        if budgeted.utf8.count <= maxContextCommentUTF8Bytes {
            return budgeted
        }
        return truncateUTF8ScalarSafe(budgeted, maxBytes: maxContextCommentUTF8Bytes, appendEllipsis: false)
    }

    public static func parseMemoComments(
        _ comments: [MemoWireDTO],
        localNotes: [SnippetNote],
        includeContext: Bool = true,
        now: Date = Date()
    ) -> (context: CaptureContext?, notes: [SnippetNote]) {
        var conversationContext: CaptureContext?
        var collectedNotes = localNotes
        for comment in comments {
            if includeContext, conversationContext == nil,
               let parsedCtx = parseContextComment(comment.content) {
                conversationContext = parsedCtx
                continue
            }
            let fallbackDate = comment.createTime.flatMap(parseISO8601)
                ?? comment.updateTime.flatMap(parseISO8601)
                ?? now
            if let parsedNote = parseNoteComment(
                id: comment.name,
                rawComment: comment.content,
                fallbackCreatedAt: fallbackDate
            ) {
                collectedNotes.append(parsedNote)
            }
        }
        let sortedNotes = LocalNotesStore.sortAndDeduplicate(collectedNotes)
        return (includeContext ? conversationContext : nil, sortedNotes)
    }

    private enum ContextSection {
        case headers
        case sessionOpening
        case pageLead
        case promptSection
        case recentTurns
    }

    public static func parseContextComment(_ rawComment: String) -> CaptureContext? {
        let normalized = rawComment
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmedLeading = normalized.drop(while: { $0.isWhitespace || $0.isNewline })
        guard let newlineIdx = trimmedLeading.firstIndex(of: "\n"),
              trimHorizontalWhitespace(trimmedLeading[..<newlineIdx]) == contextCommentMarker else {
            return nil
        }

        let afterMarkerLine = trimmedLeading[trimmedLeading.index(after: newlineIdx)...]
        let lines = afterMarkerLine.split(separator: "\n", omittingEmptySubsequences: false)

        var section: ContextSection = .headers
        var fenceState: CodeFenceState?

        var sawSessionTitleHeader = false
        var sawSessionIDHeader = false
        var sawStepIndexHeader = false
        var sawTurnIndexHeader = false
        var sawMessageRoleHeader = false
        var sawHeaderPrompt = false
        var inHeaderPrompt = false

        var sessionTitle = ""
        var sessionID: String?
        var parsedStepIndex: Int?
        var parsedTurnIndex: Int?
        var parsedMessageRole: MessageRole?
        var headerPromptLines: [Substring] = []
        var sectionPromptLines: [Substring] = []
        var sessionOpeningLines: [Substring] = []
        var pageLeadLines: [Substring] = []
        var recentTurns: [ConversationTurn] = []

        var currentRole: String?
        var currentTurnLines: [Substring] = []

        func flushTurn() {
            guard let role = currentRole else { return }
            let text = currentTurnLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                recentTurns.append(ConversationTurn(role: role, text: text))
            }
            currentRole = nil
            currentTurnLines.removeAll(keepingCapacity: true)
        }

        for rawLine in lines {
            if fenceState == nil {
                let trimmedHeading = trimHorizontalWhitespace(rawLine)
                switch trimmedHeading {
                case "### Session Opening":
                    flushTurn()
                    inHeaderPrompt = false
                    section = .sessionOpening
                    continue
                case "### Page Lead":
                    flushTurn()
                    inHeaderPrompt = false
                    section = .pageLead
                    continue
                case "### Prompt":
                    flushTurn()
                    inHeaderPrompt = false
                    section = .promptSection
                    continue
                case "### Recent Turns":
                    flushTurn()
                    inHeaderPrompt = false
                    section = .recentTurns
                    continue
                default:
                    break
                }
            }

            switch section {
            case .headers:
                if fenceState == nil {
                    if !inHeaderPrompt && !sawSessionTitleHeader && rawLine.hasPrefix("Session Title:") {
                        sawSessionTitleHeader = true
                        inHeaderPrompt = false
                        sessionTitle = String(rawLine.dropFirst("Session Title:".count))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        continue
                    }
                    if !inHeaderPrompt && !sawSessionIDHeader && rawLine.hasPrefix("Session ID:") {
                        sawSessionIDHeader = true
                        inHeaderPrompt = false
                        let parsedID = String(rawLine.dropFirst("Session ID:".count))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        sessionID = parsedID.isEmpty ? nil : parsedID
                        continue
                    }
                    if !inHeaderPrompt && !sawStepIndexHeader && rawLine.hasPrefix("Step Index:") {
                        sawStepIndexHeader = true
                        inHeaderPrompt = false
                        let trimmed = trimHorizontalWhitespace(rawLine.dropFirst("Step Index:".count))
                        parsedStepIndex = parseNonNegativeASCIIInt(trimmed[...])
                        continue
                    }
                    if !inHeaderPrompt && !sawTurnIndexHeader && rawLine.hasPrefix("Turn Index:") {
                        sawTurnIndexHeader = true
                        inHeaderPrompt = false
                        let trimmed = trimHorizontalWhitespace(rawLine.dropFirst("Turn Index:".count))
                        parsedTurnIndex = parseNonNegativeASCIIInt(trimmed[...])
                        continue
                    }
                    if !inHeaderPrompt && !sawMessageRoleHeader && rawLine.hasPrefix("Message Role:") {
                        sawMessageRoleHeader = true
                        inHeaderPrompt = false
                        let trimmed = trimHorizontalWhitespace(rawLine.dropFirst("Message Role:".count))
                        parsedMessageRole = MessageRole(rawValue: trimmed)
                        continue
                    }
                    if !sawHeaderPrompt && rawLine.hasPrefix("Prompt:") {
                        sawHeaderPrompt = true
                        inHeaderPrompt = true
                        var remainder = rawLine.dropFirst("Prompt:".count)
                        if remainder.first == " " {
                            remainder = remainder.dropFirst()
                        }
                        headerPromptLines.append(remainder)
                        updateCodeFenceState(&fenceState, line: remainder)
                        continue
                    }
                }
                if inHeaderPrompt {
                    headerPromptLines.append(rawLine)
                    updateCodeFenceState(&fenceState, line: rawLine)
                } else {
                    updateCodeFenceState(&fenceState, line: rawLine)
                }

            case .sessionOpening:
                sessionOpeningLines.append(rawLine)
                updateCodeFenceState(&fenceState, line: rawLine)

            case .pageLead:
                pageLeadLines.append(rawLine)
                updateCodeFenceState(&fenceState, line: rawLine)

            case .promptSection:
                sectionPromptLines.append(rawLine)
                updateCodeFenceState(&fenceState, line: rawLine)

            case .recentTurns:
                if fenceState == nil, let (role, firstLineBody) = parseTurnHeader(rawLine) {
                    flushTurn()
                    currentRole = role
                    currentTurnLines = [firstLineBody]
                    updateCodeFenceState(&fenceState, line: firstLineBody)
                } else {
                    if currentRole != nil {
                        currentTurnLines.append(rawLine)
                    }
                    updateCodeFenceState(&fenceState, line: rawLine)
                }
            }
        }
        flushTurn()

        let headerPrompt = headerPromptLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sectionPrompt = sectionPromptLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPrompt = !headerPrompt.isEmpty ? headerPrompt : sectionPrompt

        let openingText = sessionOpeningLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pageLeadText = pageLeadLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLead: CaptureContextLead?
        if !openingText.isEmpty {
            resolvedLead = .sessionOpening(openingText)
        } else if !pageLeadText.isEmpty {
            resolvedLead = .pageLead(pageLeadText)
        } else {
            resolvedLead = nil
        }

        let candidateAnchor = MessageAnchor(
            stepIndex: parsedStepIndex,
            turnIndex: parsedTurnIndex,
            role: parsedMessageRole
        )
        let context = CaptureContext(
            sessionTitle: sessionTitle,
            sessionID: sessionID,
            lead: resolvedLead,
            prompt: resolvedPrompt,
            recentTurns: recentTurns,
            messageAnchor: candidateAnchor.isEmpty ? nil : candidateAnchor
        )
        return context.isEmpty ? nil : context
    }

    private static func parseTurnHeader(_ line: Substring) -> (role: String, body: Substring)? {
        guard let colonIndex = line.firstIndex(of: ":") else { return nil }
        let rawRole = line[..<colonIndex]
        let lowered = rawRole.lowercased()
        guard lowered == "user" || lowered == "assistant" else {
            return nil
        }
        var remainder = line[line.index(after: colonIndex)...]
        if remainder.first == " " {
            remainder = remainder.dropFirst()
        }
        return (String(rawRole), remainder)
    }
}
