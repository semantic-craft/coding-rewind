// SPDX-License-Identifier: MIT

import Foundation

enum ClipTags {
    static func sanitizeCustomTag(_ raw: String) -> String? {
        var cleaned = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !cleaned.isEmpty,
              cleaned.rangeOfCharacter(from: forbidden) == nil else {
            return nil
        }
        let lowered = cleaned.lowercased()
        if lowered == "rewind" || lowered.hasPrefix("rewind/")
            || lowered == "source" || lowered.hasPrefix("source/") {
            return nil
        }
        return cleaned
    }

    static func isPlaceNamespaceTag(_ raw: String) -> Bool {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        let lowered = cleaned.lowercased()
        return PlaceKind.allCases.contains { lowered.hasPrefix("\($0.rawValue)/") }
    }

    static func sanitizeUserCustomTag(_ raw: String) -> String? {
        guard let cleaned = sanitizeCustomTag(raw),
              !isPlaceNamespaceTag(cleaned),
              !SnippetColor.isColorNamespaceTag(cleaned),
              !SnippetRole.isRoleNamespaceTag(cleaned) else {
            return nil
        }
        return cleaned
    }

    static func isUserCustomTag(_ raw: String) -> Bool {
        sanitizeUserCustomTag(raw) != nil
    }

    static func extractUserCustomTags(fromTags tags: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for rawTag in tags {
            if let cleaned = sanitizeUserCustomTag(rawTag),
               seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        return result
    }
}
