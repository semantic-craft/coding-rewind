// SPDX-License-Identifier: MIT

import Darwin
import Foundation

public enum MemosWireFormat {
    public static func isLoopbackMemosHost(_ rawHost: String) -> Bool {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = trimmed.lowercased()
        if lowered == "localhost" || lowered == "localhost."
            || lowered.hasSuffix(".localhost") || lowered.hasSuffix(".localhost.") {
            return true
        }
        var addr4 = in_addr()
        if lowered.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            return (UInt32(bigEndian: addr4.s_addr) & 0xFF00_0000) == 0x7F00_0000
        }
        let unbracketed: String
        if lowered.hasPrefix("[") && lowered.hasSuffix("]") && lowered.count >= 2 {
            unbracketed = String(lowered.dropFirst().dropLast())
        } else {
            unbracketed = lowered
        }
        var addr6 = in6_addr()
        if unbracketed.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            return bytes.count == 16 && bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1
        }
        return false
    }

    public static func isAllowedMemosBaseURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              (components.user == nil || components.user?.isEmpty == true),
              (components.password == nil || components.password?.isEmpty == true),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return false
        }
        switch scheme {
        case "https":
            return true
        case "http":
            return isLoopbackMemosHost(host)
        default:
            return false
        }
    }
    public static func normalizeBaseURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host, !host.isEmpty else {
            var fallback = trimmed
            while fallback.count > 1 && fallback.hasSuffix("/") {
                fallback.removeLast()
            }
            return fallback
        }
        var cleanPath = components.path
        while cleanPath.count > 1 && cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        if let range = cleanPath.range(
            of: #"/api(?:/v1)?(?:/memos)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            cleanPath.removeSubrange(range)
        }
        while cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        components.path = cleanPath
        components.query = nil
        components.fragment = nil
        return components.string ?? trimmed
    }

    public static func makeClientClipID(now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince1970
        let epoch = seconds.isFinite && seconds > 0
            ? UInt64(min(seconds, Double(UInt64.max).nextDown))
            : 0
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        var candidate = String("rw-\(epoch)-\(suffix)".prefix(32))
        while candidate.hasSuffix("-") {
            candidate.removeLast()
        }
        return candidate
    }

    public static func makeNoteCommentID(snippetID: String, now: Date = Date()) -> String {
        _ = snippetID
        let seconds = now.timeIntervalSince1970
        let epoch = seconds.isFinite && seconds > 0
            ? UInt64(min(seconds, Double(UInt64.max).nextDown))
            : 0
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        var candidate = String("rw-note-\(epoch)-\(suffix)".prefix(36))
        while candidate.hasSuffix("-") {
            candidate.removeLast()
        }
        return candidate
    }

    public static func sanitizeCustomTag(_ raw: String) -> String? {
        ClipTags.sanitizeCustomTag(raw)
    }

    public static func isPlaceNamespaceTag(_ raw: String) -> Bool {
        ClipTags.isPlaceNamespaceTag(raw)
    }

    public static func sanitizeUserCustomTag(_ raw: String) -> String? {
        ClipTags.sanitizeUserCustomTag(raw)
    }

    public static func isUserCustomTag(_ raw: String) -> Bool {
        ClipTags.isUserCustomTag(raw)
    }

    public static func extractUserCustomTags(fromTags tags: [String]) -> [String] {
        ClipTags.extractUserCustomTags(fromTags: tags)
    }

    static func parseCardMetadata(from rawContent: String) -> (
        places: [PlaceRef], customTags: [String], color: SnippetColor?,
        role: SnippetRole?, links: [SnippetLink], hasOriginal: Bool
    ) {
        let tokens = headerTokens(rawContent)
        let hashTokens = tokens.filter { $0.hasPrefix("#") }.map(String.init)
        let links = snippetStatus(tokens) != nil ? splitSnippetHeader(rawContent, tags: tokens).0.links : []
        return (
            PlaceRef.refs(inTags: hashTokens),
            extractUserCustomTags(fromTags: hashTokens),
            SnippetColor.first(inTags: hashTokens),
            SnippetRole.first(inTags: hashTokens),
            links,
            tokens.contains(Substring(originalTag))
        )
    }

    public static func sanitizePlatformToken(_ raw: String, fallback: String) -> String {
        var cleaned = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
            return fallback
        }
        return cleaned
    }

    public static func isValidMemoID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard !bytes.isEmpty && bytes.count <= 36 else { return false }
        let isAlphaNum: (UInt8) -> Bool = { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        guard isAlphaNum(bytes[0]), isAlphaNum(bytes[bytes.count - 1]) else { return false }
        return bytes.allSatisfy { isAlphaNum($0) || $0 == 0x2D }
    }

    public static func normalizeSnippetID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("memos/") ? String(trimmed.dropFirst("memos/".count)) : trimmed
        let forbiddenScalars = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !stripped.isEmpty,
              !stripped.contains("/"),
              stripped != ".",
              stripped != "..",
              !stripped.contains(".."),
              stripped.rangeOfCharacter(from: forbiddenScalars) == nil else {
            throw RewindError.invalidClipID(raw)
        }
        return stripped
    }

    public static func inferWebPlatform(urlString: String?, title: String?) -> String {
        let host = urlString.flatMap(URL.init(string:))?.host?.lowercased() ?? ""
        let loweredTitle = title?.lowercased() ?? ""
        if host.contains("chatgpt.com") || host.contains("openai.com") || loweredTitle.contains("chatgpt") {
            return "chatgpt"
        }
        if host.contains("claude.ai") || loweredTitle.contains("claude") {
            return "claude"
        }
        if host.contains("gemini.google.com") || loweredTitle.contains("gemini") {
            return "gemini"
        }
        return "macos"
    }

    // Avoid materializing the entire process environment for every absent wire flag.
    static func disabled(_ key: String, environment: [String: String] = [:]) -> Bool {
        if let value = environment[key] { return value == "1" }
        return getenv(key) != nil && ProcessInfo.processInfo.environment[key] == "1"
    }

    public static func formatISO8601UTC(_ date: Date) -> String {
        let seconds = date.timeIntervalSince1970
        if !disabled("CODING_REWIND_NO_FAST_ISO8601"), seconds.isFinite {
            // Foundation rounds the Unix time to milliseconds before formatting seconds.
            let whole = floor((seconds * 1000).rounded(.toNearestOrEven) / 1000)
            if whole >= -62_135_769_600, whole < 253_402_300_800 {
                return utcString(seconds: Int(whole))
            }
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    public static func parseISO8601(_ raw: String) -> Date? {
        if !disabled("CODING_REWIND_NO_FAST_ISO8601"),
           let date = raw.utf8.withContiguousStorageIfAvailable(parseTimestamp) ?? nil {
            return date
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func parseTimestamp(_ b: UnsafeBufferPointer<UInt8>) -> Date? {
        guard (20...35).contains(b.count), b[4] == 45, b[7] == 45, b[10] == 84,
              b[13] == 58, b[16] == 58 else { return nil }
        func pair(_ i: Int) -> Int? {
            let a = b[i] &- 48, c = b[i + 1] &- 48
            guard a < 10, c < 10 else { return nil }
            return Int(a) * 10 + Int(c)
        }
        guard let century = pair(0), let yy = pair(2), let month = pair(5), (1...12).contains(month),
              let day = pair(8), day > 0, let hour = pair(11), hour < 24,
              let minute = pair(14), minute < 60, let second = pair(17), second < 60 else { return nil }
        let year = century * 100 + yy
        guard year > 0 else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let length = switch month {
        case 2: leap ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
        guard day <= length else { return nil }
        var i = 19, millis = 0
        if b[i] == 46 {
            i += 1
            var scale = 100
            while i < b.count, b[i] &- 48 < 10 {
                millis += Int(b[i] - 48) * scale
                scale /= 10
                i += 1
            }
            guard (21...29).contains(i) else { return nil }
        }
        var offset = 0
        if i + 6 == b.count, b[i] == 43 || b[i] == 45, b[i + 3] == 58,
           let h = pair(i + 1), h < 24, let m = pair(i + 4), m < 60 {
            offset = (h * 60 + m) * (b[i] == 43 ? 60 : -60)
        } else if i + 1 != b.count || (b[i] != 90 && b[i] != 122) {
            return nil
        }

        // Hinnant days_from_civil. Foundation uses the Julian calendar before the cutover.
        let y = year - (month <= 2 ? 1 : 0)
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        var days = y * 365 + y / 4 + doy
        if (year, month, day) < (1582, 10, 15) {
            guard (year, month, day) <= (1582, 10, 4) else { return nil }
            days -= 719_470
        } else {
            days += y / 400 - y / 100 - 719_468
        }
        let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds * 1000 + millis) / 1000)
    }

    private static func utcString(seconds: Int) -> String {
        let days = (seconds < 0 ? seconds - 86_399 : seconds) / 86_400
        let time = seconds - days * 86_400
        // Inverse civil_from_days, with a four-year Julian era before 1582-10-15.
        let julian = days < -141_427
        let z = days + (julian ? 719_470 : 719_468)
        let eraLength = julian ? 1461 : 146097
        let doe = z % eraLength
        let yoe = julian ? min(doe / 365, 3) : (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - (julian ? 0 : yoe / 100))
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = z / eraLength * (julian ? 4 : 400) + yoe + (month <= 2 ? 1 : 0)
        return String(unsafeUninitializedCapacity: 20) { bytes in
            func pair(_ index: Int, _ value: Int) {
                bytes[index] = UInt8(value / 10) + 48
                bytes[index + 1] = UInt8(value % 10) + 48
            }
            pair(0, year / 100)
            pair(2, year % 100)
            bytes[4] = 45
            pair(5, month)
            bytes[7] = 45
            pair(8, day)
            bytes[10] = 84
            pair(11, time / 3600)
            bytes[13] = 58
            pair(14, time / 60 % 60)
            bytes[16] = 58
            pair(17, time % 60)
            bytes[19] = 90
            return 20
        }
    }

    public static func escapeMarkdownLinkLabel(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }

    public static let anchorMarkerPrefix = "<!-- rewind-anchor:"
    public static let anchorMarkerSuffix = "-->"

    public static func formatAnchorMarker(_ anchor: MessageAnchor) -> String? {
        var parts: [String] = []
        if let stepIndex = anchor.stepIndex, stepIndex >= 0 {
            parts.append("step=\(stepIndex)")
        }
        if let turnIndex = anchor.turnIndex, turnIndex >= 0 {
            parts.append("turn=\(turnIndex)")
        }
        if let role = anchor.role {
            parts.append("role=\(role.rawValue)")
        }
        guard !parts.isEmpty else { return nil }
        return "\(anchorMarkerPrefix)\(parts.joined(separator: ";")) \(anchorMarkerSuffix)"
    }

    public static func parseAnchorMarker(from raw: String) -> (cleaned: String, anchor: MessageAnchor?) {
        let trimmedEnd = trimTrailingHorizontalWhitespace(raw[...])
        guard trimmedEnd.hasSuffix(anchorMarkerSuffix),
              let prefixRange = trimmedEnd.range(of: anchorMarkerPrefix, options: .backwards) else {
            return (raw, nil)
        }
        let suffixStart = trimmedEnd.index(trimmedEnd.endIndex, offsetBy: -anchorMarkerSuffix.count)
        guard prefixRange.upperBound <= suffixStart else {
            return (raw, nil)
        }
        let payloadSlice = trimmedEnd[prefixRange.upperBound..<suffixStart]
        if payloadSlice.contains(anchorMarkerSuffix) {
            return (raw, nil)
        }
        let cleaned = trimTrailingHorizontalWhitespace(trimmedEnd[..<prefixRange.lowerBound])
        let payload = payloadSlice.trimmingCharacters(in: .whitespaces)
        guard !payload.isEmpty else {
            return (cleaned, nil)
        }

        var stepIndex: Int?
        var turnIndex: Int?
        var role: MessageRole?

        for part in payload.split(separator: ";", omittingEmptySubsequences: false) {
            guard let eqIndex = part.firstIndex(of: "=") else {
                return (cleaned, nil)
            }
            let key = part[..<eqIndex]
            let value = part[part.index(after: eqIndex)...]
            guard !key.isEmpty, !value.isEmpty else {
                return (cleaned, nil)
            }
            switch key {
            case "step":
                guard stepIndex == nil, let parsed = parseNonNegativeASCIIInt(value) else {
                    return (cleaned, nil)
                }
                stepIndex = parsed
            case "turn":
                guard turnIndex == nil, let parsed = parseNonNegativeASCIIInt(value) else {
                    return (cleaned, nil)
                }
                turnIndex = parsed
            case "role":
                guard role == nil, let parsed = MessageRole(rawValue: String(value)) else {
                    return (cleaned, nil)
                }
                role = parsed
            default:
                return (cleaned, nil)
            }
        }

        let anchor = MessageAnchor(stepIndex: stepIndex, turnIndex: turnIndex, role: role)
        return (cleaned, anchor.isEmpty ? nil : anchor)
    }

    public static func formatSourceLine(
        sourceTitle: String,
        sourcePlatform: String,
        sourceURL: String?,
        capturedAt: Date,
        messageAnchor: MessageAnchor? = nil
    ) -> String {
        let safePlatform = sourcePlatform.isEmpty ? "macos" : sourcePlatform
        let singleLineTitle = (sourceTitle.isEmpty ? safePlatform : sourceTitle)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let effectiveTitle = singleLineTitle.trimmingCharacters(in: .whitespaces).isEmpty ? safePlatform : singleLineTitle
        let escapedTitle = escapeMarkdownLinkLabel(effectiveTitle)
        let sanitizedURL = sourceURL.map(sanitizeMarkdownURL) ?? ""
        let targetLink = !sanitizedURL.isEmpty ? sanitizedURL : "macos://\(safePlatform)"
        let iso = formatISO8601UTC(capturedAt)
        let baseLine = "> **Source:** [\(escapedTitle)](\(targetLink)) · \(iso)"
        if let marker = messageAnchor.flatMap(formatAnchorMarker) {
            return "\(baseLine) \(marker)"
        }
        return baseLine
    }

    public static func parseSourceLineMetadata(_ raw: String) -> (title: String, url: String?, anchor: MessageAnchor?) {
        // The wire writer normally emits an unescaped ASCII label and a UTC
        // timestamp. Slice those fields directly, retaining the full Markdown
        // parser for escaped labels, anchors and other source line shapes.
        let bytes = raw.utf8
        if bytes.first == 91, bytes.last == 90, bytes.count >= 29 {
            let close = bytes.index(bytes.endIndex, offsetBy: -25)
            if bytes[close...].starts(with: ") · ".utf8),
               bytes.suffix(20).allSatisfy({ $0 &- 48 < 10 || $0 == 45 || $0 == 58 || $0 == 84 || $0 == 90 }),
               let split = bytes[..<close].firstIndex(of: 93),
               bytes[bytes.index(after: split)] == 40,
               bytes[..<split].allSatisfy({ $0 < 128 && $0 != 92 }) {
                let linkStart = bytes.index(split, offsetBy: 2)
                if bytes[linkStart..<close].allSatisfy({ $0 < 128 }) {
                    let title = String(raw[bytes.index(after: bytes.startIndex)..<split])
                    let link = String(raw[linkStart..<close])
                    return (title, isAllowedParsedSourceLink(link) ? link : nil, nil)
                }
            }
        }
        let (stripped, anchor) = parseAnchorMarker(from: raw)
        let mainPart: String
        if let sepRange = stripped.range(of: " · ", options: .backwards),
           !stripped[sepRange.upperBound...].contains("](") {
            mainPart = String(stripped[..<sepRange.lowerBound])
        } else {
            mainPart = stripped
        }

        if mainPart.hasPrefix("["),
           mainPart.hasSuffix(")"),
           let splitIndex = markdownLinkSplitIndex(in: mainPart) {
            let labelStart = mainPart.index(after: mainPart.startIndex)
            let linkStart = mainPart.index(splitIndex, offsetBy: 2)
            let linkEnd = mainPart.index(before: mainPart.endIndex)
            if splitIndex >= labelStart && linkStart <= linkEnd {
                let label = unescapeMarkdownLinkLabel(String(mainPart[labelStart..<splitIndex]))
                let link = String(mainPart[linkStart..<linkEnd])
                let exposedURL = isAllowedParsedSourceLink(link) ? link : nil
                return (label, exposedURL, anchor)
            }
        }
        return (unescapeMarkdownLinkLabel(mainPart.trimmingCharacters(in: .whitespaces)), nil, anchor)
    }

    public static func parseSourceLine(_ raw: String) -> (title: String, url: String?) {
        let parsed = parseSourceLineMetadata(raw)
        return (parsed.title, parsed.url)
    }

    public static func sanitizeMarkdownURL(_ raw: String) -> String {
        let strippedControls = String(raw.unicodeScalars.filter { scalar in
            scalar.value > 0x1F && scalar.value != 0x7F
        })
        let trimmed = strippedControls.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let encoded = trimmed
            .replacingOccurrences(of: #"\s+"#, with: "%20", options: .regularExpression)
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
        guard isValidAllowedSourceURL(encoded) else { return "" }
        return encoded
    }

    private static func isValidAllowedSourceURL(_ encoded: String) -> Bool {
        guard !encoded.isEmpty else { return false }
        // Fast accept only a plain ASCII host and simple path. Ports, escapes,
        // IP literals, queries and non-ASCII URLs still use Foundation below.
        let bytes = encoded.utf8
        let schemeLength = bytes.starts(with: "https://".utf8) ? 8 : (bytes.starts(with: "http://".utf8) ? 7 : 0)
        if schemeLength > 0 {
            let rest = bytes.dropFirst(schemeLength)
            if let first = rest.first, (first | 32) &- 97 < 26,
               rest.allSatisfy({ ($0 | 32) &- 97 < 26 || $0 &- 48 < 10 || $0 == 45 || $0 == 46 || $0 == 47 }) {
                return true
            }
        }
        guard encoded.unicodeScalars.allSatisfy({ scalar in
            if scalar.value < 128 {
                return scalar.value > 32 && scalar.value != 127 && scalar != "(" && scalar != ")"
            }
            return !CharacterSet.whitespacesAndNewlines.contains(scalar) && !CharacterSet.controlCharacters.contains(scalar)
        }) else { return false }
        let lower = encoded.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let parsed = URL(string: encoded) ?? URL(string: encoded, encodingInvalidCharacters: true),
                  let scheme = parsed.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = parsed.host, !host.isEmpty else {
                return false
            }
            return true
        }
        if lower.hasPrefix("conversation://") {
            let rest = String(encoded.dropFirst("conversation://".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return !rest.isEmpty
        }
        if lower.hasPrefix("dsh-session://") {
            let rest = String(encoded.dropFirst("dsh-session://".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return !rest.isEmpty
        }
        if lower.hasPrefix("file://") {
            guard (lower.hasPrefix("file:///") || lower.hasPrefix("file://localhost/")),
                  let parsed = URL(string: encoded) ?? URL(string: encoded, encodingInvalidCharacters: true),
                  parsed.scheme?.lowercased() == "file",
                  parsed.isFileURL,
                  !parsed.path.isEmpty else {
                return false
            }
            return true
        }
        return false
    }

    private static func isAllowedParsedSourceLink(_ link: String) -> Bool {
        // isValidAllowedSourceURL also rejects closing parentheses and non-local file URLs.
        let encoded = link.utf8.contains(40) ? link.replacingOccurrences(of: "(", with: "%28") : link
        return isValidAllowedSourceURL(encoded)
    }

    private static func markdownLinkSplitIndex(in linkMarkdown: String) -> String.Index? {
        guard linkMarkdown.hasPrefix("[") else { return nil }
        var cursor = linkMarkdown.index(after: linkMarkdown.startIndex)
        while cursor < linkMarkdown.endIndex {
            let ch = linkMarkdown[cursor]
            if ch == "\\" {
                let escaped = linkMarkdown.index(after: cursor)
                guard escaped < linkMarkdown.endIndex else { break }
                cursor = linkMarkdown.index(after: escaped)
                continue
            }
            if ch == "]" {
                let next = linkMarkdown.index(after: cursor)
                if next < linkMarkdown.endIndex, linkMarkdown[next] == "(" {
                    return cursor
                }
            }
            cursor = linkMarkdown.index(after: cursor)
        }
        return nil
    }

    private static func unescapeMarkdownLinkLabel(_ label: String) -> String {
        guard label.contains("\\") else { return label }
        var result = String()
        result.reserveCapacity(label.count)
        var cursor = label.startIndex
        while cursor < label.endIndex {
            let ch = label[cursor]
            if ch == "\\" {
                let next = label.index(after: cursor)
                if next < label.endIndex {
                    let escaped = label[next]
                    if escaped == "\\" || escaped == "[" || escaped == "]" {
                        result.append(escaped)
                        cursor = label.index(after: next)
                        continue
                    }
                }
            }
            result.append(ch)
            cursor = label.index(after: cursor)
        }
        return result
    }

    public static func formatRawMemoContent(
        verbatimText: String,
        sourcePlatform: String,
        sourceTitle: String,
        sourceURL: String?,
        capturedAt: Date,
        hasContext: Bool,
        hasOriginal: Bool = false,
        preferences: CapturePreferences = CapturePreferences(),
        messageAnchor: MessageAnchor? = nil
    ) throws -> String {
        let cleanedBody = verbatimText.replacingOccurrences(of: "\0", with: "")
        guard !cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RewindError.emptySelection
        }
        let safePlatform = sourcePlatform.isEmpty ? "macos" : sourcePlatform
        var tags = [preferences.enrichWithAI ? "#rewind/pending" : "#rewind/ready"]
        if preferences.enrichWithAI && preferences.includeContext && hasContext {
            tags.append("#rewind/has-ctx")
        }
        tags.append("#source/\(safePlatform)")
        if hasOriginal { tags.append(originalTag) }
        if let place = preferences.defaultPlace { tags.append("#\(place.tag)") }
        tags.append(contentsOf: preferences.defaultTags.map { "#\($0)" })
        let sourceLine = formatSourceLine(
            sourceTitle: sourceTitle,
            sourcePlatform: safePlatform,
            sourceURL: sourceURL,
            capturedAt: capturedAt,
            messageAnchor: messageAnchor
        )
        return "\(tags.joined(separator: " "))\n\n\(sourceLine)\n\n\(cleanedBody)"
    }

    public static let originalTag = "#rewind/original"

    public static func hasOriginal(in rawContent: String) -> Bool {
        headerTokens(rawContent).contains(Substring(originalTag))
    }

    public static let contextCommentMarker = "<!-- rewind-context-v1 -->"
    public static let noteCommentMarker = "<!-- rewind-note-v1 -->"
    public static let linkLinePrefix = "> **Link:**"

    public static func formatLinkLine(_ link: SnippetLink) -> String {
        if let rationale = SnippetLink.sanitizeRationale(link.rationale) {
            return "\(linkLinePrefix) \(link.kind.rawValue) `\(link.targetID)` · \(rationale)"
        }
        return "\(linkLinePrefix) \(link.kind.rawValue) `\(link.targetID)`"
    }

    public static func parseLinkLine(_ line: Substring) -> SnippetLink? {
        guard line.hasPrefix(linkLinePrefix) else { return nil }
        let remainder = trimHorizontalWhitespace(line.dropFirst(linkLinePrefix.count))
        guard !remainder.isEmpty else { return nil }
        guard let spaceIdx = remainder.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return nil
        }
        let kindRaw = String(remainder[..<spaceIdx]).lowercased()
        guard let kind = SnippetLinkKind(rawValue: kindRaw) else { return nil }
        let afterKind = trimHorizontalWhitespace(remainder[spaceIdx...])
        guard afterKind.hasPrefix("`") else { return nil }
        let afterOpenTick = afterKind.index(after: afterKind.startIndex)
        guard let closeTick = afterKind[afterOpenTick...].firstIndex(of: "`") else { return nil }
        let targetID = String(afterKind[afterOpenTick..<closeTick])
        guard isValidMemoID(targetID) else { return nil }
        let trailing = trimHorizontalWhitespace(afterKind[afterKind.index(after: closeTick)...])
        if trailing.isEmpty {
            return SnippetLink(kind: kind, targetID: targetID, rationale: nil)
        }
        guard trailing.hasPrefix("·") else { return nil }
        let rationale = SnippetLink.sanitizeRationale(String(trailing.dropFirst()))
        return SnippetLink(kind: kind, targetID: targetID, rationale: rationale)
    }

    public static func parseLinks(in rawContent: String) -> [SnippetLink] {
        let tags = headerTokens(rawContent)
        guard snippetStatus(tags) != nil else { return [] }
        return splitSnippetHeader(rawContent, tags: tags).0.links
    }

    public static func mergeLinks(
        existing: [SnippetLink],
        add: [SnippetLink] = [],
        remove: [SnippetLinkRemoval] = [],
        selfID: String? = nil
    ) -> [SnippetLink] {
        let normalizedSelf = selfID?.lowercased()
        let removalKeys = Set(remove.map { "\($0.kind.rawValue)|\($0.targetID.lowercased())" })
        var result: [SnippetLink] = []
        var indexByKey: [String: Int] = [:]

        func upsert(_ link: SnippetLink) {
            guard isValidMemoID(link.targetID) else { return }
            if let normalizedSelf, link.targetID.lowercased() == normalizedSelf { return }
            let key = "\(link.kind.rawValue)|\(link.targetID.lowercased())"
            let sanitized = SnippetLink(kind: link.kind, targetID: link.targetID, rationale: link.rationale)
            if let existingIndex = indexByKey[key] {
                result[existingIndex] = sanitized
            } else {
                indexByKey[key] = result.count
                result.append(sanitized)
            }
        }

        for link in existing {
            let key = "\(link.kind.rawValue)|\(link.targetID.lowercased())"
            if !removalKeys.contains(key) {
                upsert(link)
            }
        }
        for link in add {
            upsert(link)
        }
        return result
    }

    private static func sanitizeSingleLineMetadata(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return singleLine.isEmpty ? nil : singleLine
    }

    private static func sanitizeKeywords(_ rawKeywords: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for rawItem in rawKeywords {
            for piece in rawItem.split(separator: ",") {
                if let cleaned = sanitizeSingleLineMetadata(String(piece)),
                   seen.insert(cleaned.lowercased()).inserted {
                    result.append(cleaned)
                }
            }
        }
        return result
    }

    private static func deduplicateCustomTags(
        _ rawTags: [String],
        explicitColor: SnippetColor?,
        explicitRole: SnippetRole? = nil
    ) throws -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        var resolvedColor: SnippetColor? = explicitColor
        var resolvedRole: SnippetRole? = explicitRole
        for rawTag in rawTags {
            guard let cleaned = sanitizeCustomTag(rawTag) else {
                throw RewindError.invalidMetadataUpdate("Invalid custom tag '\(rawTag)'.")
            }
            if SnippetColor.isColorNamespaceTag(cleaned) {
                guard let parsedColor = SnippetColor(tag: cleaned) else {
                    throw RewindError.invalidMetadataUpdate("Invalid color tag '\(rawTag)'.")
                }
                if explicitColor == nil {
                    resolvedColor = parsedColor
                }
                continue
            }
            if SnippetRole.isRoleNamespaceTag(cleaned) {
                guard let parsedRole = SnippetRole(tag: cleaned) else {
                    throw RewindError.invalidMetadataUpdate("Invalid role tag '\(rawTag)'.")
                }
                if explicitRole == nil {
                    resolvedRole = parsedRole
                }
                continue
            }
            if seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        if let resolvedColor {
            result.append(resolvedColor.tag)
        }
        if let resolvedRole {
            result.append(resolvedRole.tag)
        }
        return result
    }

    public static func formatAgentCreatedContent(
        verbatimText: String,
        sourcePlatform: String = "agent",
        sourceTitle: String = "AI Synthesis",
        sourceURL: String? = nil,
        capturedAt: Date = Date(),
        title: String? = nil,
        sessionTopic: String? = nil,
        contextSummary: String? = nil,
        keywords: [String] = [],
        tags: [String] = [],
        color: SnippetColor? = nil,
        role: SnippetRole? = nil,
        links: [SnippetLink] = [],
        messageAnchor: MessageAnchor? = nil,
        hasContext: Bool = false
    ) throws -> String {
        let cleanedBody = verbatimText.replacingOccurrences(of: "\0", with: "")
        guard !cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RewindError.emptySelection
        }

        let safePlatform = sanitizePlatformToken(sourcePlatform, fallback: "agent")
        let trimmedSourceTitle = sanitizeSingleLineMetadata(sourceTitle) ?? "AI Synthesis"
        let cleanTitle = sanitizeSingleLineMetadata(title)
        let cleanSession = sanitizeSingleLineMetadata(sessionTopic)
        let cleanContext = sanitizeSingleLineMetadata(contextSummary)
        let cleanKeywords = sanitizeKeywords(keywords)
        let customTags = try deduplicateCustomTags(tags, explicitColor: color, explicitRole: role)
        let mergedLinks = mergeLinks(existing: [], add: links)

        let hasMetadataHeaders = cleanTitle != nil
            || cleanSession != nil
            || cleanContext != nil
            || !cleanKeywords.isEmpty

        let statusTag = hasMetadataHeaders ? "#rewind/ready" : "#rewind/pending"
        var tagTokens = [statusTag]
        if !hasMetadataHeaders && hasContext {
            tagTokens.append("#rewind/has-ctx")
        }
        tagTokens.append("#source/\(safePlatform)")
        tagTokens.append(contentsOf: customTags.map { "#\($0)" })
        let tagLine = tagTokens.joined(separator: " ")

        var headerLines: [String] = []
        if let cleanTitle {
            headerLines.append("> **Title:** \(cleanTitle)")
        }
        if let cleanSession {
            headerLines.append("> **Session:** \(cleanSession)")
        }
        if let cleanContext {
            headerLines.append("> **Context:** \(cleanContext)")
        }
        if !cleanKeywords.isEmpty {
            headerLines.append("> **Keywords:** \(cleanKeywords.joined(separator: ", "))")
        }
        for link in mergedLinks {
            headerLines.append(formatLinkLine(link))
        }
        headerLines.append(
            formatSourceLine(
                sourceTitle: trimmedSourceTitle,
                sourcePlatform: safePlatform,
                sourceURL: sourceURL,
                capturedAt: capturedAt,
                messageAnchor: messageAnchor
            )
        )

        return "\(tagLine)\n\n\(headerLines.joined(separator: "\n"))\n\n\(cleanedBody)"
    }

    public static func updatingSnippetMetadata(
        rawContent: String,
        title: String? = nil,
        sessionTopic: String? = nil,
        contextSummary: String? = nil,
        keywords: [String]? = nil,
        addTags: [String] = [],
        removeTags: [String] = [],
        addLinks: [SnippetLink] = [],
        removeLinks: [SnippetLinkRemoval] = [],
        selfID: String? = nil,
        archived: Bool? = nil
    ) -> String {
        let tags = headerTokens(rawContent)
        let oldStatus = snippetStatus(tags) ?? .pending
        let (header, verbatim) = splitSnippetHeader(rawContent, tags: tags)
        let effectiveTitle = title != nil ? sanitizeSingleLineMetadata(title) : header.title
        let effectiveSession = sessionTopic != nil ? sanitizeSingleLineMetadata(sessionTopic) : header.sessionTopic
        let effectiveContext = contextSummary != nil ? sanitizeSingleLineMetadata(contextSummary) : header.contextSummary
        let effectiveKeywords = keywords.map(sanitizeKeywords) ?? header.keywords
        let effectiveLinks = mergeLinks(
            existing: header.links,
            add: addLinks,
            remove: removeLinks,
            selfID: selfID
        )

        let addedColor = addTags.compactMap { sanitizeCustomTag($0).flatMap(SnippetColor.init(tag:)) }.last
        let addedRole = addTags.compactMap { sanitizeCustomTag($0).flatMap(SnippetRole.init(tag:)) }.last
        let removeSet = Set(removeTags.compactMap { sanitizeCustomTag($0)?.lowercased() })
        var mergedTags = header.customTags.filter { existing in
            let lowered = existing.lowercased()
            if removeSet.contains(lowered) { return false }
            if addedColor != nil && SnippetColor.isColorNamespaceTag(existing) { return false }
            if addedRole != nil && SnippetRole.isRoleNamespaceTag(existing) { return false }
            return true
        }
        var seenMerged = Set(mergedTags.map { $0.lowercased() })
        for rawAdd in addTags {
            if let cleaned = sanitizeCustomTag(rawAdd) {
                if SnippetColor.isColorNamespaceTag(cleaned) {
                    guard let parsedColor = SnippetColor(tag: cleaned) else { continue }
                    if parsedColor != addedColor { continue }
                }
                if SnippetRole.isRoleNamespaceTag(cleaned) {
                    guard let parsedRole = SnippetRole(tag: cleaned) else { continue }
                    if parsedRole != addedRole { continue }
                }
                if seenMerged.insert(cleaned.lowercased()).inserted {
                    mergedTags.append(cleaned)
                }
            }
        }

        let hasMetadataHeaders = effectiveTitle != nil
            || effectiveSession != nil
            || effectiveContext != nil
            || !effectiveKeywords.isEmpty

        let newStatus: SnippetStatus
        switch archived {
        case .some(true):
            newStatus = .synthesized
        case .some(false):
            newStatus = (oldStatus == .pending && !hasMetadataHeaders) ? .pending : .ready
        case .none:
            newStatus = (oldStatus == .pending && hasMetadataHeaders) ? .ready : oldStatus
        }

        var outTagTokens: [String] = ["#rewind/\(newStatus.rawValue)"]
        if newStatus == .pending && tags.contains("#rewind/has-ctx") {
            outTagTokens.append("#rewind/has-ctx")
        }
        if tags.contains(Substring(originalTag)) {
            outTagTokens.append(originalTag)
        }
        outTagTokens.append("#source/\(header.sourcePlatform)")
        outTagTokens.append(contentsOf: mergedTags.map { "#\($0)" })
        let tagLine = outTagTokens.joined(separator: " ")

        var metaLines: [String] = []
        if let effectiveTitle {
            metaLines.append("> **Title:** \(effectiveTitle)")
        }
        if let effectiveSession {
            metaLines.append("> **Session:** \(effectiveSession)")
        }
        if let effectiveContext {
            metaLines.append("> **Context:** \(effectiveContext)")
        }
        if !effectiveKeywords.isEmpty {
            metaLines.append("> **Keywords:** \(effectiveKeywords.joined(separator: ", "))")
        }
        for link in effectiveLinks {
            metaLines.append(formatLinkLine(link))
        }
        if let sourceLine = header.sourceLines.last {
            metaLines.append(trimHorizontalWhitespace(sourceLine))
        }

        if metaLines.isEmpty {
            return "\(tagLine)\n\n" + verbatim
        }
        return "\(tagLine)\n\n\(metaLines.joined(separator: "\n"))\n\n" + verbatim
    }

    public static func formatNoteComment(
        note: String,
        author: String? = nil,
        createdAt: Date = Date()
    ) throws -> String {
        let cleanedNote = note.replacingOccurrences(of: "\0", with: "")
        guard !cleanedNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RewindError.invalidMetadataUpdate("Note text must not be empty.")
        }
        let effectiveAuthor = sanitizeSingleLineMetadata(author) ?? "agent"
        let iso = formatISO8601UTC(createdAt)
        return "\(noteCommentMarker)\nCreated At: \(iso)\nAuthor: \(effectiveAuthor)\n\n\(cleanedNote)"
    }

    public static func parseNoteComment(
        id: String,
        rawComment: String,
        fallbackCreatedAt: Date = Date()
    ) -> SnippetNote? {
        let cleaned = rawComment.replacingOccurrences(of: "\0", with: "")
        var cursor = cleaned.startIndex
        while let (line, afterLine) = nextLine(in: cleaned, from: cursor),
              isHorizontalBlank(line) {
            cursor = afterLine
        }
        guard let (markerLine, afterMarker) = nextLine(in: cleaned, from: cursor),
              trimHorizontalWhitespace(markerLine) == noteCommentMarker else {
            return nil
        }
        cursor = afterMarker

        var parsedCreatedAt: Date?
        var parsedAuthor: String?
        while let (line, afterLine) = nextLine(in: cleaned, from: cursor) {
            if line.hasPrefix("Created At:") {
                let rawDate = trimHorizontalWhitespace(line.dropFirst("Created At:".count))
                parsedCreatedAt = parseISO8601(rawDate)
                cursor = afterLine
            } else if line.hasPrefix("Author:") {
                let rawAuthor = trimHorizontalWhitespace(line.dropFirst("Author:".count))
                if !rawAuthor.isEmpty {
                    parsedAuthor = rawAuthor
                }
                cursor = afterLine
            } else {
                break
            }
        }

        if let (separatorLine, afterSeparator) = nextLine(in: cleaned, from: cursor),
           isHorizontalBlank(separatorLine) {
            cursor = afterSeparator
        }
        let content = String(cleaned[cursor...])
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedID = trimmedID.hasPrefix("memos/") ? String(trimmedID.dropFirst("memos/".count)) : trimmedID
        return SnippetNote(
            id: normalizedID.isEmpty ? "note" : normalizedID,
            author: parsedAuthor ?? "agent",
            content: content,
            createdAt: parsedCreatedAt ?? fallbackCreatedAt
        )
    }

    public static func replacingWithSynthesizedTag(_ rawContent: String) -> String {
        let headerEnd = rawContent.firstIndex(where: \.isNewline) ?? rawContent.endIndex
        var emittedSynthesized = false
        let updatedHeader = headerTokens(rawContent).compactMap { token -> String? in
            switch token {
            case "#rewind/pending", "#rewind/ready", "#rewind/synthesized":
                guard !emittedSynthesized else { return nil }
                emittedSynthesized = true
                return "#rewind/synthesized"
            case "#rewind/has-ctx": return nil
            default: return String(token)
            }
        }.joined(separator: " ")
        return updatedHeader + rawContent[headerEnd...]
    }

    static func headerTokens(_ rawContent: String) -> [Substring] {
        let bytes = rawContent.utf8
        var tokens: [Substring] = []
        var start = bytes.startIndex
        var i = start
        while i < bytes.endIndex {
            let byte = bytes[i]
            if byte >= 128 {
                // Preserve Unicode whitespace and grapheme semantics on non-ASCII headers.
                return rawContent.prefix { !$0.isNewline }.split(whereSeparator: \.isWhitespace)
            }
            if (10...13).contains(byte) { break }
            bytes.formIndex(after: &i)
            if byte == 32 || byte == 9 {
                let end = bytes.index(before: i)
                if start < end { tokens.append(rawContent[start..<end]) }
                start = i
            }
        }
        if start < i { tokens.append(rawContent[start..<i]) }
        return tokens
    }

    public static func parseMemo(
        id: String,
        rawContent: String,
        createdAt: Date,
        now: Date = Date(),
        hotWindow: TimeInterval = RewindCard.hotWindowSeconds,
        isOfflinePending: Bool = false
    ) -> RewindCard? {
        guard createdAt >= now.addingTimeInterval(-hotWindow),
              let record = parseSnippetRecord(
                  id: id,
                  rawContent: rawContent,
                  createdAt: createdAt,
                  dataOrigin: isOfflinePending ? .offlinePending : .remote
              ) else {
            return nil
        }
        let cardStatus: CardStatus
        switch record.status {
        case .pending:
            cardStatus = .pending
        case .ready:
            cardStatus = .ready
        case .synthesized:
            return nil
        }
        return RewindCard(from: record, rawContent: rawContent, status: cardStatus, isOfflinePending: isOfflinePending)
    }

    public static func parseSnippetRecord(
        id: String,
        rawContent: String,
        createdAt: Date,
        dataOrigin: SnippetDataOrigin,
        conversationContext: CaptureContext? = nil,
        notes: [SnippetNote] = []
    ) -> SnippetRecord? {
        let tags = headerTokens(rawContent)
        guard let status = snippetStatus(tags) else { return nil }
        let (header, verbatim) = splitSnippetHeader(rawContent, tags: tags)

        var sourceTitle = header.sourcePlatform
        var sourceURL: String?
        var sourceAnchor: MessageAnchor?
        for line in header.sourceLines {
            let start = line.utf8.index(line.startIndex, offsetBy: "> **Source:**".utf8.count)
            let value = trimHorizontalWhitespace(line[start...])
            let parsed = parseSourceLineMetadata(value)
            if !parsed.title.isEmpty { sourceTitle = parsed.title }
            sourceURL = parsed.url
            sourceAnchor = parsed.anchor
        }
        let normalizedID = id.hasPrefix("memos/") ? String(id[id.utf8.index(id.startIndex, offsetBy: "memos/".utf8.count)...]) : id

        return SnippetRecord(
            id: normalizedID,
            status: status,
            sourcePlatform: header.sourcePlatform,
            title: header.title,
            sessionTopic: header.sessionTopic,
            contextSummary: header.contextSummary,
            keywords: header.keywords,
            sourceTitle: sourceTitle,
            sourceURL: sourceURL,
            verbatimText: String(verbatim),
            createdAt: createdAt,
            dataOrigin: dataOrigin,
            conversationContext: conversationContext,
            tags: header.customTags,
            links: header.links,
            notes: notes,
            hasOriginal: tags.contains(Substring(originalTag)),
            messageAnchor: sourceAnchor ?? conversationContext?.messageAnchor
        )
    }

    private struct SnippetHeader {
        var sourcePlatform = "macos"
        var customTags: [String] = []
        var title: String?
        var sessionTopic: String?
        var contextSummary: String?
        var keywords: [String] = []
        var links: [SnippetLink] = []
        var sourceLines: [Substring] = []
    }

    private static func snippetStatus(_ tags: [Substring]) -> SnippetStatus? {
        if tags.contains("#rewind/synthesized") { return .synthesized }
        if tags.contains("#rewind/ready") { return .ready }
        return tags.contains("#rewind/pending") ? .pending : nil
    }

    private static func splitSnippetHeader(_ rawContent: String, tags: [Substring]) -> (SnippetHeader, Substring) {
        var header = SnippetHeader()
        var seenCustomTags: Set<String> = []
        for token in tags {
            if token.hasPrefix("#source/") {
                let candidate = String(token[token.utf8.index(token.startIndex, offsetBy: "#source/".utf8.count)...])
                if !candidate.isEmpty {
                    header.sourcePlatform = candidate
                }
            } else if token.hasPrefix("#"),
                      !token.hasPrefix("#rewind/"),
                      let custom = sanitizeCustomTag(String(token)),
                      seenCustomTags.insert(custom.lowercased()).inserted {
                header.customTags.append(custom)
            }
        }

        var cursor = nextLine(in: rawContent, from: rawContent.startIndex)?.nextStart ?? rawContent.endIndex
        var metadataCursor = cursor
        while let (line, afterLine) = nextLine(in: rawContent, from: metadataCursor),
              isHorizontalBlank(line) {
            metadataCursor = afterLine
        }

        while let (line, afterLine) = nextLine(in: rawContent, from: metadataCursor), line.utf8.first == 62 {
            // Prefixes are ASCII. Keep the value as a slice until its final field is known.
            func value(after prefix: String) -> Substring {
                line[line.utf8.index(line.startIndex, offsetBy: prefix.utf8.count)...]
            }
            func field(after prefix: String) -> String? {
                let text = trimHorizontalWhitespace(value(after: prefix))
                return text.isEmpty ? nil : text
            }
            if line.hasPrefix("> **Title:**") {
                header.title = field(after: "> **Title:**")
            } else if line.hasPrefix("> **Session:**") {
                header.sessionTopic = field(after: "> **Session:**")
            } else if line.hasPrefix("> **Context:**") {
                header.contextSummary = field(after: "> **Context:**")
            } else if line.hasPrefix("> **Keywords:**") {
                header.keywords = value(after: "> **Keywords:**").split(separator: ",").compactMap {
                    let keyword = trimHorizontalWhitespace($0)
                    return keyword.isEmpty ? nil : keyword
                }
            } else if line.hasPrefix(linkLinePrefix) {
                guard let parsedLink = parseLinkLine(line) else { break }
                header.links.append(parsedLink)
            } else if line.hasPrefix("> **Source:**") {
                header.sourceLines.append(line)
            } else {
                break
            }
            cursor = afterLine
            metadataCursor = afterLine
        }

        if let (line, afterLine) = nextLine(in: rawContent, from: cursor), isHorizontalBlank(line) {
            cursor = afterLine
        }
        return (header, rawContent[cursor...])
    }

    static func nextLine(in text: String, from start: String.Index) -> (line: Substring, nextStart: String.Index)? {
        guard start < text.endIndex else { return nil }
        let bytes = text.utf8
        guard let end = bytes[start...].firstIndex(where: { $0 == 10 || $0 == 13 }) else {
            return (text[start...], text.endIndex)
        }
        var next = bytes.index(after: end)
        if bytes[end] == 13, next < bytes.endIndex, bytes[next] == 10 { bytes.formIndex(after: &next) }
        return (text[start..<end], next)
    }

    static func isHorizontalBlank(_ text: Substring) -> Bool {
        text.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    static func trimHorizontalWhitespace(_ text: Substring) -> String {
        // A single leading separator and no trailing space is the wire writer's common form.
        let bytes = text.utf8
        if let last = bytes.last, last != 32, last != 9, last != 13 {
            if bytes.first == 32 {
                let next = bytes.index(after: bytes.startIndex)
                if (33...126).contains(bytes[next]) { return String(text[next...]) }
            } else if bytes.first != 9, bytes.first != 13 {
                return String(text)
            }
        }
        let isHorizontalSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\r" }
        guard let first = text.firstIndex(where: { !isHorizontalSpace($0) }),
              let last = text.lastIndex(where: { !isHorizontalSpace($0) }) else {
            return ""
        }
        return String(text[first...last])
    }

    static func trimTrailingHorizontalWhitespace(_ text: Substring) -> String {
        let isHorizontalSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\r" }
        guard let last = text.lastIndex(where: { !isHorizontalSpace($0) }) else {
            return ""
        }
        return String(text[...last])
    }

    static func parseNonNegativeASCIIInt(_ raw: Substring) -> Int? {
        guard !raw.isEmpty,
              raw.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let value = Int(raw),
              value >= 0 else {
            return nil
        }
        return value
    }
}
