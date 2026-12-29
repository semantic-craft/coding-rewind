// SPDX-License-Identifier: MIT

import Darwin
import Foundation

public enum AtomicFile {
    public static func writeData(_ data: Data, to destinationURL: URL, permissions: mode_t = 0o600) throws {
        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, permissions)
        guard fd >= 0 else {
            throw RewindError.ioError("open(\(tempURL.lastPathComponent)) errno=\(errno)")
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var remaining = rawBuffer.count
                var offset = 0
                while remaining > 0 {
                    let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw RewindError.ioError("write errno=\(errno)")
                    }
                    remaining -= written
                    offset += written
                }
            }
            _ = fchmod(fd, permissions)
            close(fd)
        } catch {
            close(fd)
            unlink(tempURL.path)
            throw error
        }
        if rename(tempURL.path, destinationURL.path) != 0 {
            let code = errno
            unlink(tempURL.path)
            throw RewindError.ioError("rename errno=\(code)")
        }
    }

    public static func writeUTF8(_ text: String, to destinationURL: URL, permissions: mode_t = 0o600) throws {
        try writeData(Data(text.utf8), to: destinationURL, permissions: permissions)
    }
}

enum SidecarFileLock {
    static func withFileLock<T>(at fileURL: URL, _ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lockURL = fileURL.appendingPathExtension("lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw RewindError.ioError("open(\(lockURL.lastPathComponent)) errno=\(errno)")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            throw RewindError.ioError("unsafe lock file(\(lockURL.lastPathComponent))")
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw RewindError.ioError("flock errno=\(errno)")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }
}

enum SidecarFile {
    static func readRegularFileDescriptor(_ fd: Int32, maxBytes: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 {
                return buffer
            }
            if buffer.count + count > maxBytes {
                return nil
            }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    // The outbox can contain 64 MiB of originals before Base64 and JSON escaping.
    static let maxBytes = 256 * 1024 * 1024

    /// Only absence is nil. Mutating callers must propagate unsafe or oversized reads.
    static func read(at url: URL, maxBytes: Int = SidecarFile.maxBytes) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw RewindError.ioError("open(\(url.lastPathComponent)) errno=\(errno)")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_size <= maxBytes,
              let data = readRegularFileDescriptor(fd, maxBytes: maxBytes) else {
            throw RewindError.ioError("Unsafe or unreadable sidecar: \(url.lastPathComponent)")
        }
        return data
    }

    static func write(_ data: Data, to url: URL) throws {
        guard data.count <= maxBytes else {
            throw RewindError.ioError("Sidecar exceeds size limit: \(url.lastPathComponent)")
        }
        try AtomicFile.writeData(data, to: url, permissions: 0o600)
    }
}
