// SPDX-License-Identifier: MIT

import Darwin
import Foundation

struct PendingRemoteDeleteStore: Sendable {
    private let fileURL: URL

    private let environment: [String: String]

    init(paths: StoragePaths, environment: [String: String] = [:]) {
        self.environment = environment
        fileURL = paths.dataDirectoryURL.appendingPathComponent("pending-remote-deletes.json")
    }

    func load() throws -> Set<String> {
        if SnippetRepository.queryFastPath(environment) {
            var st = stat()
            if lstat(fileURL.path, &st) != 0 && errno == ENOENT { return [] }
        }
        return try SidecarFileLock.withFileLock(at: fileURL) { try readLocked() }
    }

    func record(_ id: String) throws {
        // Atomic replacement gives even a repeated ID a new file identity.
        try update { ids in
            ids.insert(id)
            return true
        }
    }

    func clear(_ id: String) throws {
        try update { $0.remove(id) != nil }
    }

    // A late create does not own any existing tombstone, even for the same ID.
    func compensate(id: String, using client: MemosClient, baseURL: URL, token: String) async throws {
        if !(await deleteRemote(id, using: client, baseURL: baseURL, token: token)) {
            try record(id)
        }
    }

    func drain(_ ids: Set<String>, using client: MemosClient, baseURL: URL, token: String) async throws {
        for id in ids.sorted() {
            // Pin the inode, not the lock, while awaiting DELETE. A concurrent
            // replacement may have requeued this ID, so leave it for the next drain.
            let fd = try SidecarFileLock.withFileLock(at: fileURL) {
                guard try readLocked().contains(id) else { return Int32(-1) }
                let fd = open(fileURL.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
                guard fd >= 0 else { throw RewindError.ioError("open pending deletes errno=\(errno)") }
                return fd
            }
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard await deleteRemote(id, using: client, baseURL: baseURL, token: token) else { continue }
            try update { ids in
                var before = stat()
                var current = stat()
                guard fstat(fd, &before) == 0, lstat(fileURL.path, &current) == 0,
                      before.st_ino == current.st_ino, before.st_dev == current.st_dev else { return false }
                return ids.remove(id) != nil
            }
        }
    }

    private func deleteRemote(_ id: String, using client: MemosClient, baseURL: URL, token: String) async -> Bool {
        do {
            _ = try await client.deleteMemo(id: id, baseURL: baseURL, token: token)
            return true
        } catch RewindError.invalidClipID {
            return true
        } catch {
            return false
        }
    }

    private func readLocked() throws -> Set<String> {
        guard let data = try SidecarFile.read(at: fileURL) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: data)
    }

    private func update(_ mutate: (inout Set<String>) -> Bool) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            var ids = try readLocked()
            guard mutate(&ids) else { return }
            if ids.isEmpty {
                try FileManager.default.removeItem(at: fileURL)
            } else {
                try SidecarFile.write(JSONEncoder().encode(ids.sorted()), to: fileURL)
            }
        }
    }
}
