// SPDX-License-Identifier: MIT

import Foundation

enum ClipTags {
    private static let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    static func sanitizeCustomTag(_ raw: String) -> String? {
        if raw.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) {
            let tag = raw.utf8.drop(while: { $0 == 35 })
            guard !tag.isEmpty else { return nil }
            if tag.count == 6 || (tag.count > 6 && tag[tag.index(tag.startIndex, offsetBy: 6)] == 47) {
                let prefix = tag.prefix(6)
                if prefix.elementsEqual("rewind".utf8, by: { ($0 | 32) == $1 })
                    || prefix.elementsEqual("source".utf8, by: { ($0 | 32) == $1 }) {
                    return nil
                }
            }
            return tag.startIndex == raw.startIndex ? raw : String(raw[tag.startIndex...])
        }
        var cleaned = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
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
