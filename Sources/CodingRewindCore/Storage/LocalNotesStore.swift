// SPDX-License-Identifier: MIT

import Foundation

public struct LocalNotesStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func loadNotes(for snippetID: String) -> [SnippetNote] {
        guard let normalized = try? MemosWireFormat.normalizeSnippetID(snippetID) else {
            return []
        }
        let all = (try? loadAll()) ?? [:]
        return SnippetNote.merged(all[normalized] ?? [])
    }

    public func loadAllNotes() -> [String: [SnippetNote]] {
        guard let all = try? loadAll() else { return [:] }
        var normalized = all
        // Merge aliases deterministically, giving the canonical key the last word.
        for key in all.keys.sorted() {
            let id = try? MemosWireFormat.normalizeSnippetID(key)
            guard id != key, let notes = normalized.removeValue(forKey: key) else { continue }
            if let id { normalized[id] = notes + (normalized[id] ?? []) }
        }
        return normalized.mapValues(SnippetNote.merged)
    }

    public func appendNote(_ note: SnippetNote, for snippetID: String) throws {
        let normalized = try MemosWireFormat.normalizeSnippetID(snippetID)
        try SidecarFileLock.withFileLock(at: fileURL) {
            var all = try loadAll()
            var list = all[normalized] ?? []
            if let idx = list.firstIndex(where: { $0.id == note.id }) {
                list[idx] = note
            } else {
                list.append(note)
            }
            all[normalized] = SnippetNote.merged(list)
            try writeAll(all)
        }
    }

    @discardableResult
    public func removeNotes(for snippetID: String) throws -> Bool {
        let normalized = try MemosWireFormat.normalizeSnippetID(snippetID)
        return try SidecarFileLock.withFileLock(at: fileURL) {
            var all = try loadAll()
            let removed = all.removeValue(forKey: normalized) != nil
            if removed {
                try writeAll(all)
            }
            return removed
        }
    }

    public func remapCardID(from oldID: String, to newID: String) throws {
        let normalizedOld = try MemosWireFormat.normalizeSnippetID(oldID)
        let normalizedNew = try MemosWireFormat.normalizeSnippetID(newID)
        guard normalizedOld != normalizedNew else { return }
        try SidecarFileLock.withFileLock(at: fileURL) {
            var all = try loadAll()
            guard let oldNotes = all.removeValue(forKey: normalizedOld) else { return }
            let existingNew = all[normalizedNew] ?? []
            all[normalizedNew] = SnippetNote.merged(existingNew + oldNotes)
            try writeAll(all)
        }
    }

    public static func sortAndDeduplicate(_ notes: [SnippetNote]) -> [SnippetNote] {
        SnippetNote.merged(notes)
    }

    private func loadAll() throws -> [String: [SnippetNote]] {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return [:]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: [SnippetNote]].self, from: data)) ?? [:]
    }

    private func writeAll(_ map: [String: [SnippetNote]]) throws {
        if map.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(map)
        try SidecarFile.write(data, to: fileURL)
    }
}
