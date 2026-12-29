// SPDX-License-Identifier: MIT

import Darwin
import Foundation

struct PrivateFileQueue: Sendable {
    let label: String
    let maxBytes: Int

    func failure(_ operation: String) -> RewindError {
        .ioError("\(label): \(operation)")
    }

    func prepareDirectories(
        dataDirectoryURL: URL,
        subdirectory: String,
        createDataDirectory: Bool = false
    ) throws -> (root: URL, requests: URL, receipts: URL) {
        let base = dataDirectoryURL.standardizedFileURL
        try checkAncestors(base.deletingLastPathComponent(), allowMissing: createDataDirectory)
        var info = stat()
        if lstat(base.path, &info) != 0 {
            guard createDataDirectory, errno == ENOENT else { throw failure("unsafe data directory") }
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            guard lstat(base.path, &info) == 0 else { throw failure("create data directory") }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, !createDataDirectory || info.st_uid == getuid() else {
            throw failure("unsafe data directory")
        }

        let root = base.appendingPathComponent(subdirectory, isDirectory: true)
        let requests = root.appendingPathComponent("requests", isDirectory: true)
        let receipts = root.appendingPathComponent("receipts", isDirectory: true)
        for url in [root, requests, receipts] {
            if mkdir(url.path, 0o700) != 0 && errno != EEXIST { throw failure("create directory") }
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                throw failure("directory must be private and owned by this user")
            }
        }
        return (root, requests, receipts)
    }

    private func checkAncestors(_ url: URL, allowMissing: Bool) throws {
        var candidate = url
        while candidate.path != "/" {
            var info = stat()
            if stat(candidate.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { throw failure("unsafe data directory") }
            } else if !allowMissing || errno != ENOENT {
                throw failure("unsafe data directory")
            }
            candidate.deleteLastPathComponent()
        }
    }

    func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw failure("unsafe file") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_size <= maxBytes else { throw failure("invalid private file") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try JSONDecoder().decode(type, from: handle.readToEnd() ?? Data())
    }

    func write<T: Encodable>(_ value: T, at url: URL, enforceSizeLimit: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let payload = try encoder.encode(value)
        guard !enforceSizeLimit || payload.count <= maxBytes else {
            throw failure("payload exceeds \(maxBytes) bytes")
        }
        var info = stat()
        if lstat(url.path, &info) == 0
            && (info.st_mode & S_IFMT != S_IFREG || info.st_uid != getuid() || info.st_nlink != 1) {
            throw failure("unsafe destination")
        }
        let parent = url.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".write-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("create private file") }
        defer {
            close(fd)
            unlink(temporary.path)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: payload)
        guard fsync(fd) == 0, rename(temporary.path, url.path) == 0 else { throw failure("persist file") }
        try fsyncDirectory(parent)
    }

    func removeFile(_ url: URL) throws {
        if unlink(url.path) != 0 && errno != ENOENT { throw failure("remove private file") }
        try fsyncDirectory(url.deletingLastPathComponent())
    }

    private func fsyncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure("open directory") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw failure("persist directory") }
    }

    static func nowMs(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }
}
