// SPDX-License-Identifier: MIT

import CryptoKit
import Darwin
import Foundation
import os
import Security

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

public struct StoragePaths: Equatable, Sendable {
    public static let dataDirEnvironmentKey = "CODING_REWIND_DATA_DIR"
    public static let memosURLEnvironmentKey = "CODING_REWIND_MEMOS_URL"
    public static let memosTokenEnvironmentKey = "CODING_REWIND_MEMOS_TOKEN"
    public static let qaEnvironmentKey = "CODING_REWIND_QA"
    public static let antigravityConfigEnvironmentKey = "CODING_REWIND_ANTIGRAVITY_CONFIG"
    public static let dshHomeEnvironmentKey = "CODING_REWIND_DSH_HOME"
    public static let aiAccessEnvironmentKey = "CODING_REWIND_AI_ACCESS"

    public let dataDirectoryURL: URL
    public let antigravityConfigDirectoryURL: URL
    public let dshHomeDirectoryURL: URL

    public var configFileURL: URL { dataDirectoryURL.appendingPathComponent("config.json", isDirectory: false) }
    public var outboxFileURL: URL { dataDirectoryURL.appendingPathComponent("outbox.jsonl", isDirectory: false) }
    public var outboxDeadLetterFileURL: URL { dataDirectoryURL.appendingPathComponent("outbox_dead_letter.jsonl", isDirectory: false) }
    public var hotCacheFileURL: URL { dataDirectoryURL.appendingPathComponent("hot_cache.json", isDirectory: false) }
    public var libraryCacheFileURL: URL { dataDirectoryURL.appendingPathComponent("library_cache.json", isDirectory: false) }
    public var credentialGenerationFileURL: URL { dataDirectoryURL.appendingPathComponent("credential.gen", isDirectory: false) }
    public var localNotesFileURL: URL { dataDirectoryURL.appendingPathComponent("local_notes.json", isDirectory: false) }
    public var placesCacheFileURL: URL { dataDirectoryURL.appendingPathComponent("places_cache.json", isDirectory: false) }
    public var deleteConfirmTokensFileURL: URL {
        dataDirectoryURL.appendingPathComponent("delete-confirm-tokens.json", isDirectory: false)
    }
    public var sleepBatchesFileURL: URL {
        dataDirectoryURL.appendingPathComponent("sleep_batches.json", isDirectory: false)
    }
    public var binDirectoryURL: URL { dataDirectoryURL.appendingPathComponent("bin", isDirectory: true) }
    public var developerCredentialsFileURL: URL { dataDirectoryURL.appendingPathComponent("DeveloperCredentials.plist", isDirectory: false) }
    public var updatesDirectoryURL: URL { dataDirectoryURL.appendingPathComponent("updates", isDirectory: true) }
    public var dshPluginStagingDirectoryURL: URL {
        dataDirectoryURL
            .appendingPathComponent("dsh-plugin", isDirectory: true)
            .appendingPathComponent("coding-rewind-dsh", isDirectory: true)
    }
    public var dshActiveSessionFileURL: URL {
        dataDirectoryURL.appendingPathComponent("dsh-active-session.json", isDirectory: false)
    }

    public init(
        dataDirectoryURL: URL,
        antigravityConfigDirectoryURL: URL? = nil,
        dshHomeDirectoryURL: URL? = nil
    ) throws {
        let fm = FileManager.default
        let resolvedData = dataDirectoryURL.standardizedFileURL
        let defaultGemini = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("config", isDirectory: true)
        let defaultDSH = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".dsh", isDirectory: true)
        let resolvedConfig = (antigravityConfigDirectoryURL ?? defaultGemini).standardizedFileURL
        let resolvedDSHHome = (dshHomeDirectoryURL ?? defaultDSH).standardizedFileURL
        try fm.createDirectory(at: resolvedData, withIntermediateDirectories: true)
        self.dataDirectoryURL = resolvedData
        self.antigravityConfigDirectoryURL = resolvedConfig
        self.dshHomeDirectoryURL = resolvedDSHHome
    }

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> StoragePaths {
        let fm = FileManager.default
        let dataURL: URL
        if let raw = environment[dataDirEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            dataURL = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let appSupport = try fm.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            dataURL = appSupport.appendingPathComponent("CodingRewind", isDirectory: true)
        }

        let agConfigURL: URL?
        if let rawConfig = environment[antigravityConfigEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawConfig.isEmpty {
            agConfigURL = URL(fileURLWithPath: (rawConfig as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            agConfigURL = nil
        }

        let dshHomeURL: URL?
        if let rawDSH = environment[dshHomeEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDSH.isEmpty {
            dshHomeURL = URL(fileURLWithPath: (rawDSH as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            dshHomeURL = nil
        }

        return try StoragePaths(
            dataDirectoryURL: dataURL,
            antigravityConfigDirectoryURL: agConfigURL,
            dshHomeDirectoryURL: dshHomeURL
        )
    }

    private struct DiskConfig: Codable {
        var memos_url: String?
        var ai_access_mode: String?
    }

    private struct MCPServerEntryDTO: Encodable {
        let command: String
        let args: [String]
    }

    private struct MCPClientConfigurationDTO: Encodable {
        let mcpServers: [String: MCPServerEntryDTO]
    }

    private func readDiskConfig() -> (config: DiskConfig, forceReadOnlyOnInvalidConfig: Bool) {
        let fd = open(configFileURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT {
                return (DiskConfig(memos_url: nil, ai_access_mode: nil), false)
            }
            return (DiskConfig(memos_url: nil, ai_access_mode: AIAccessMode.readOnly.rawValue), true)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              let data = Self.readRegularFileDescriptor(fd, maxBytes: 1024 * 1024),
              let rawObject = try? JSONSerialization.jsonObject(with: data),
              let dict = rawObject as? [String: Any] else {
            return (DiskConfig(memos_url: nil, ai_access_mode: AIAccessMode.readOnly.rawValue), true)
        }
        let memosURL = dict["memos_url"] as? String
        if let rawAccess = dict["ai_access_mode"], !(rawAccess is NSNull) {
            guard let accessStr = rawAccess as? String,
                  let parsedMode = Self.parseAIAccessMode(accessStr) else {
                return (DiskConfig(memos_url: memosURL, ai_access_mode: AIAccessMode.readOnly.rawValue), true)
            }
            return (DiskConfig(memos_url: memosURL, ai_access_mode: parsedMode.rawValue), false)
        }
        return (DiskConfig(memos_url: memosURL, ai_access_mode: nil), false)
    }

    fileprivate static func readRegularFileDescriptor(_ fd: Int32, maxBytes: Int) -> Data? {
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

    private func updateDiskConfig(_ mutate: (inout DiskConfig) -> Void) throws {
        try SidecarFileLock.withFileLock(at: configFileURL) {
            var disk = readDiskConfig().config
            mutate(&disk)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(disk)
            try AtomicFile.writeData(data, to: configFileURL, permissions: 0o600)
        }
    }

    public func readConfiguredMemosURLString(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let envURL = environment[Self.memosURLEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envURL.isEmpty {
            return MemosWireFormat.normalizeBaseURLString(envURL)
        }
        guard let raw = readDiskConfig().config.memos_url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return MemosWireFormat.normalizeBaseURLString(raw)
    }

    public func resolveMemosBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        guard let raw = readConfiguredMemosURLString(environment: environment),
              let url = URL(string: raw),
              MemosWireFormat.isAllowedMemosBaseURL(url) else {
            return nil
        }
        return url
    }

    /// Returns the normalized https (or loopback http) base URL for typed input, or nil when it is not a usable address.
    public static func normalizedMemosBaseURL(from rawURL: String) -> URL? {
        let trimmedInput = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let initialURL = URL(string: trimmedInput),
              MemosWireFormat.isAllowedMemosBaseURL(initialURL),
              let normalizedURL = URL(string: MemosWireFormat.normalizeBaseURLString(trimmedInput)),
              MemosWireFormat.isAllowedMemosBaseURL(normalizedURL) else {
            return nil
        }
        return normalizedURL
    }

    public func saveMemosURLString(_ rawURL: String) throws {
        let trimmedInput = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String
        if trimmedInput.isEmpty {
            normalized = ""
        } else {
            guard Self.normalizedMemosBaseURL(from: trimmedInput) != nil else {
                throw RewindError.invalidMemosURL(rawURL)
            }
            normalized = MemosWireFormat.normalizeBaseURLString(trimmedInput)
        }
        try updateDiskConfig { disk in
            disk.memos_url = normalized.isEmpty ? nil : normalized
        }
    }

    public static func parseAIAccessMode(_ raw: String) -> AIAccessMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "read_only", "readonly", "read-only":
            return .readOnly
        case "read_write", "readwrite", "read-write":
            return .readWrite
        default:
            return nil
        }
    }

    public func isAIAccessManagedByEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !(environment[Self.aiAccessEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public func resolveAIAccessMode(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AIAccessMode {
        if let envRaw = environment[Self.aiAccessEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envRaw.isEmpty {
            return Self.parseAIAccessMode(envRaw) ?? .readOnly
        }
        let (disk, forceReadOnly) = readDiskConfig()
        if forceReadOnly {
            return .readOnly
        }
        if let diskRaw = disk.ai_access_mode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !diskRaw.isEmpty {
            return Self.parseAIAccessMode(diskRaw) ?? .readOnly
        }
        return .readWrite
    }

    public func saveAIAccessMode(_ mode: AIAccessMode) throws {
        try updateDiskConfig { disk in
            disk.ai_access_mode = mode.rawValue
        }
    }

    public static func standardMCPConfigurationJSON(
        executablePath: String = "${HOME}/Library/Application Support/CodingRewind/bin/coding-rewind"
    ) -> String {
        let payload = MCPClientConfigurationDTO(
            mcpServers: [
                "coding-rewind": MCPServerEntryDTO(command: executablePath, args: ["mcp"])
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

public struct ConnectionSettingsState: Equatable, Sendable {
    public let memosURL: String
    public let isURLManaged: Bool
    public let isTokenManaged: Bool
    /// True when an access token exists, from the environment or the Keychain. The token itself is never read.
    public let hasSavedToken: Bool

    public init(paths: StoragePaths, environment: [String: String]) {
        memosURL = paths.readConfiguredMemosURLString(environment: environment) ?? ""
        isURLManaged = Self.hasValue(StoragePaths.memosURLEnvironmentKey, in: environment)
        isTokenManaged = Self.hasValue(StoragePaths.memosTokenEnvironmentKey, in: environment)
        hasSavedToken = KeychainTokenStore.hasToken(environment: environment)
    }

    private static func hasValue(_ key: String, in environment: [String: String]) -> Bool {
        !(environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

public enum KeychainTokenStore {
    public static let defaultService = "com.codingrewind.memos"
    public static let qaService = "com.codingrewind.memos.qa"
    public static let disableKeychainFallbackEnvironmentKey = "CODING_REWIND_DISABLE_KEYCHAIN_FALLBACK"

    public static func serviceName(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if environment[StoragePaths.qaEnvironmentKey] == "1" {
            return qaService
        }
        if let custom = environment["CODING_REWIND_KEYCHAIN_SERVICE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return defaultService
    }

    public static func resolveToken(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let envToken = environment[StoragePaths.memosTokenEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            return envToken
        }
        if environment[disableKeychainFallbackEnvironmentKey] == "1" {
            return nil
        }
        let service = serviceName(environment: environment)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    /// Checks that a token exists without reading its data, so the system never asks for Keychain access.
    public static func hasToken(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let envToken = environment[StoragePaths.memosTokenEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            return true
        }
        if environment[disableKeychainFallbackEnvironmentKey] == "1" {
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(environment: environment),
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public static func bumpCredentialGeneration(at url: URL) throws {
        try AtomicFile.writeUTF8(UUID().uuidString + "\n", to: url, permissions: 0o600)
    }

    public static func readCredentialGeneration(at url: URL) -> String? {
        guard let data = try? SidecarFile.read(at: url, maxBytes: 256), !data.isEmpty else {
            return nil
        }
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func bumpCredentialGenerationIfScoped(environment: [String: String]) {
        let explicitDataDir = environment[StoragePaths.dataDirEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isQA = environment[StoragePaths.qaEnvironmentKey] == "1"
        let customService = environment["CODING_REWIND_KEYCHAIN_SERVICE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Never touch the default personal Application Support directory from QA/custom-service calls without CODING_REWIND_DATA_DIR.
        if explicitDataDir.isEmpty && (isQA || !customService.isEmpty) {
            return
        }
        if let paths = try? StoragePaths.resolve(environment: environment) {
            try? bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        }
    }

    public static func saveToken(
        _ rawToken: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let service = serviceName(environment: environment)
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        if trimmed.isEmpty {
            let status = SecItemDelete(baseQuery as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw RewindError.keychainError(status)
            }
            bumpCredentialGenerationIfScoped(environment: environment)
            return
        }
        let tokenData = Data(trimmed.utf8)
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: tokenData] as CFDictionary
        )
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecAttrAccount as String] = "memos"
            addQuery[kSecValueData as String] = tokenData
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw RewindError.keychainError(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw RewindError.keychainError(updateStatus)
        }
        bumpCredentialGenerationIfScoped(environment: environment)
    }

    public static func deleteToken(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        try saveToken("", environment: environment)
    }
}

public struct OutboxEntry: Codable, Equatable, Sendable {
    public let clientClipId: String
    public let memoContent: String
    public let commentContent: String?
    public let createdAt: Date
    public let original: ClipOriginal?
    public private(set) var originalUploadAttempted: Bool?
    public private(set) var remoteMemoID: String?

    public var remoteMemoCreated: Bool { remoteMemoID != nil }

    public init(
        clientClipId: String, memoContent: String, commentContent: String?,
        createdAt: Date = Date(), original: ClipOriginal? = nil
    ) {
        self.clientClipId = clientClipId
        self.memoContent = memoContent
        self.commentContent = commentContent
        self.createdAt = createdAt
        self.original = original
    }

    func markingOriginalUploadAttempt() -> Self {
        var entry = self
        entry.originalUploadAttempted = true
        return entry
    }

    func markingRemoteMemoCreated(id: String) -> Self {
        var entry = self
        entry.remoteMemoID = id
        return entry
    }

    fileprivate func matchesExcludingConcurrentDeliveryFlags(_ expected: Self) -> Bool {
        clientClipId == expected.clientClipId &&
        createdAt == expected.createdAt &&
        original == expected.original &&
        memoContent.utf8.elementsEqual(expected.memoContent.utf8) &&
        commentContent.map { Data($0.utf8) } == expected.commentContent.map { Data($0.utf8) } &&
        (originalUploadAttempted == expected.originalUploadAttempted
            || (expected.original != nil && expected.originalUploadAttempted == nil && originalUploadAttempted == true)) &&
        (remoteMemoID == expected.remoteMemoID || (expected.remoteMemoID == nil && remoteMemoID != nil))
    }

    fileprivate var persistedSnapshot: Self {
        var entry = Self(
            clientClipId: clientClipId, memoContent: memoContent, commentContent: commentContent,
            createdAt: Date(timeIntervalSince1970: floor(createdAt.timeIntervalSince1970)), original: original
        )
        entry.originalUploadAttempted = originalUploadAttempted
        entry.remoteMemoID = remoteMemoID
        return entry
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.clientClipId == rhs.clientClipId &&
        lhs.createdAt == rhs.createdAt &&
        lhs.original == rhs.original &&
        lhs.originalUploadAttempted == rhs.originalUploadAttempted &&
        lhs.remoteMemoID == rhs.remoteMemoID &&
        lhs.memoContent.utf8.elementsEqual(rhs.memoContent.utf8) &&
        lhs.commentContent.map { Data($0.utf8) } == rhs.commentContent.map { Data($0.utf8) }
    }
}

final class OriginalOperationLease: Sendable {
    private let fdLock: OSAllocatedUnfairLock<Int32>
    let clipID: String

    init(fd: Int32, clipID: String) {
        self.fdLock = OSAllocatedUnfairLock(initialState: fd)
        self.clipID = clipID
    }

    func release() {
        fdLock.withLock { fd in
            guard fd >= 0 else { return }
            let descriptor = fd
            fd = -1
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    deinit {
        release()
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
              let data = StoragePaths.readRegularFileDescriptor(fd, maxBytes: maxBytes) else {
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

struct PendingRemoteDeleteStore: Sendable {
    private let fileURL: URL

    init(paths: StoragePaths) {
        fileURL = paths.dataDirectoryURL.appendingPathComponent("pending-remote-deletes.json")
    }

    func load() throws -> Set<String> {
        try SidecarFileLock.withFileLock(at: fileURL) { try readLocked() }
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

public struct OutboxDeadLetterEntry: Codable, Equatable, Sendable {
    public let entry: OutboxEntry
    public let statusCode: Int?
    public let reason: String
    public let quarantinedAt: Date

    public init(
        entry: OutboxEntry,
        statusCode: Int?,
        reason: String,
        quarantinedAt: Date = Date()
    ) {
        self.entry = entry
        self.statusCode = statusCode
        self.reason = reason
        self.quarantinedAt = quarantinedAt
    }
}

public struct OfflineOutbox: Sendable {
    public let fileURL: URL

    public var deadLetterFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("outbox_dead_letter.jsonl", isDirectory: false)
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func loadDeadLetterEntries() -> [OutboxDeadLetterEntry] {
        (try? readDeadLetterEntries()) ?? []
    }

    private func readDeadLetterEntries() throws -> [OutboxDeadLetterEntry] {
        guard let data = try SidecarFile.read(at: deadLetterFileURL), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                try? decoder.decode(OutboxDeadLetterEntry.self, from: Data(line.utf8))
            }
    }

    public func quarantine(
        _ entry: OutboxEntry,
        statusCode: Int?,
        reason: String,
        now: Date = Date()
    ) throws {
        try appendDeadLetters([
            OutboxDeadLetterEntry(
                entry: entry,
                statusCode: statusCode,
                reason: reason,
                quarantinedAt: now
            )
        ])
    }

    private func appendDeadLetters(_ newEntries: [OutboxDeadLetterEntry]) throws {
        guard !newEntries.isEmpty else { return }
        try SidecarFileLock.withFileLock(at: deadLetterFileURL) {
            var existing = try readDeadLetterEntries()
            existing.append(contentsOf: newEntries)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let lines = try existing.map { record -> String in
                let lineData = try encoder.encode(record)
                return String(decoding: lineData, as: UTF8.self)
            }
            try SidecarFile.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: deadLetterFileURL)
        }
    }

    /// Returns deterministic non-retryable failure metadata for poison-pill outbox entries,
    /// or nil when the error is transient (network, 5xx, 401, 403, 408, 409, ordinary 429 rate-limit) and should retry.
    public static func nonRetryableFailure(for error: any Error) -> (statusCode: Int?, reason: String)? {
        if let rewindError = error as? RewindError {
            switch rewindError {
            case .httpError(let statusCode, let body):
                guard (400..<500).contains(statusCode) else {
                    return nil
                }
                if statusCode == 401 || statusCode == 403 || statusCode == 408 || statusCode == 409 {
                    return nil
                }
                if statusCode == 429 {
                    guard isDeterministic429Body(body) else {
                        return nil
                    }
                    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (statusCode: 429, reason: trimmed.isEmpty ? "HTTP 429 RESOURCE_EXHAUSTED" : trimmed)
                }
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                return (statusCode: statusCode, reason: trimmed.isEmpty ? "HTTP \(statusCode)" : trimmed)
            case .invalidClipID(let clipID):
                return (statusCode: nil, reason: "Invalid clip ID: \(clipID)")
            case .invalidOriginal:
                return (statusCode: nil, reason: "Invalid original attachment")
            default:
                return nil
            }
        }
        return nil
    }

    private static func isDeterministic429Body(_ body: String) -> Bool {
        let lower = body.lowercased()
        let directSignals = [
            "resource_exhausted",
            "content length",
            "content_length",
            "content too long",
            "too large",
            "exceeds maximum",
            "exceeds the maximum",
            "exceeds limit",
            "length limit",
            "max length",
            "maximum length",
            "character limit",
            "byte limit",
            "max_length",
            "payload too large"
        ]
        if directSignals.contains(where: { lower.contains($0) }) {
            return true
        }
        let hasGRPCResourceExhaustedCode = lower.contains("\"code\":8") || lower.contains("\"code\": 8")
        if hasGRPCResourceExhaustedCode {
            let sizeHints = ["content", "length", "limit", "exceed", "too long", "too large", "bytes", "characters"]
            return sizeHints.contains(where: { lower.contains($0) })
        }
        return false
    }

    public func loadEntries() -> [OutboxEntry] {
        (try? readEntries()) ?? []
    }

    private func readEntries() throws -> [OutboxEntry] {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                try? decoder.decode(OutboxEntry.self, from: Data(line.utf8))
            }
    }

    public func enqueue(_ entry: OutboxEntry) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            var existing = try readEntries()
            if let idx = existing.firstIndex(where: { $0.clientClipId == entry.clientClipId }) {
                let previous = existing[idx]
                var merged = previous.originalUploadAttempted == true && previous.original == entry.original
                    ? entry.markingOriginalUploadAttempt()
                    : entry
                if merged.remoteMemoID == nil, let prevRemoteID = previous.remoteMemoID {
                    merged = merged.markingRemoteMemoCreated(id: prevRemoteID)
                }
                existing[idx] = merged
            } else {
                existing.append(entry)
            }
            guard existing.reduce(0, { $0 + ($1.original?.data.count ?? 0) }) <= 64 * 1024 * 1024 else {
                throw RewindError.ioError("Originals waiting to sync exceed 64 MiB.")
            }
            try writeEntries(existing)
        }
    }

    @discardableResult
    public func removeEntry(clientClipId: String) throws -> Bool {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let current = try readEntries()
            let remaining = current.filter { $0.clientClipId != clientClipId }
            let removed = remaining.count != current.count
            if removed {
                try writeEntries(remaining)
            }
            return removed
        }
    }

    func replaceEntry(_ original: OutboxEntry, with updated: OutboxEntry) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            var entries = try readEntries()
            guard let index = entries.firstIndex(where: {
                $0 == original || $0.matchesExcludingConcurrentDeliveryFlags(original)
            }) else {
                throw RewindError.snippetNotFound(original.clientClipId)
            }
            var merged = entries[index].originalUploadAttempted == true
                ? updated.markingOriginalUploadAttempt() : updated
            if let remoteID = entries[index].remoteMemoID ?? updated.remoteMemoID {
                merged = merged.markingRemoteMemoCreated(id: remoteID)
            }
            entries[index] = merged
            try writeEntries(entries)
        }
    }

    func removeEntry(matching entry: OutboxEntry) throws {
        let snapshot = entry.persistedSnapshot
        try SidecarFileLock.withFileLock(at: fileURL) {
            let current = try readEntries()
            let remaining = current.filter {
                !($0 == snapshot
                    || $0.matchesExcludingConcurrentDeliveryFlags(snapshot)
                    || snapshot.matchesExcludingConcurrentDeliveryFlags($0))
            }
            if remaining.count != current.count {
                try writeEntries(remaining)
            }
        }
    }

    func beginOriginalOperation(clipID: String) throws -> OriginalOperationLease {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bucket = ClipOriginal.attachmentID(for: clipID).suffix(2)
        let lockURL = directory.appendingPathComponent("original-\(bucket).lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RewindError.ioError("open original operation lease errno=\(errno)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(fd)
            if error == EWOULDBLOCK { throw RewindError.originalBusy }
            throw RewindError.ioError("flock original operation lease errno=\(error)")
        }
        return OriginalOperationLease(fd: fd, clipID: clipID)
    }

    private func markRemoteMemoCreated(matching entry: OutboxEntry, remoteMemoID: String) throws {
        let snapshot = entry.persistedSnapshot
        let marked = snapshot.markingRemoteMemoCreated(id: remoteMemoID)
        guard snapshot != marked else { return }
        try SidecarFileLock.withFileLock(at: fileURL) {
            var current = try readEntries()
            guard let index = current.firstIndex(where: { $0 == snapshot }) else { return }
            current[index] = marked
            try writeEntries(current)
        }
    }

    func deliver(
        _ entry: OutboxEntry, using client: MemosClient, baseURL: URL, token: String,
        originalLease: OriginalOperationLease? = nil,
        onRemoteMemoCreated: (@Sendable (String) -> Void)? = nil
    ) async throws -> (entry: OutboxEntry, card: RewindCard) {
        let ownedLease = (entry.original != nil && originalLease?.clipID != entry.clientClipId)
            ? try beginOriginalOperation(clipID: entry.clientClipId)
            : nil
        defer { ownedLease?.release() }
        let (sending, originalUploadAlreadyAttempted): (OutboxEntry, Bool) = if entry.original != nil {
            try SidecarFileLock.withFileLock(at: fileURL) {
                var current = try readEntries()
                let marked = entry.markingOriginalUploadAttempt()
                guard let index = current.firstIndex(where: { $0 == entry || $0 == marked }) else {
                    throw RewindError.snippetNotFound(entry.clientClipId)
                }
                let alreadyAttempted = current[index].originalUploadAttempted == true
                if current[index] != marked {
                    current[index] = marked
                    try writeEntries(current)
                }
                return (marked, alreadyAttempted)
            }
        } else {
            (entry, false)
        }
        let createdRemoteIDBox = OSAllocatedUnfairLock<String?>(initialState: sending.remoteMemoID)
        let card = try await client.createClip(
            clientClipId: sending.clientClipId,
            content: sending.memoContent,
            contextComment: sending.commentContent,
            baseURL: baseURL,
            token: token,
            fallbackCreatedAt: sending.createdAt,
            original: sending.original,
            originalUploadAlreadyAttempted: originalUploadAlreadyAttempted,
            onRemoteMemoCreated: { serverID in
                createdRemoteIDBox.withLock { $0 = serverID }
                onRemoteMemoCreated?(serverID)
                _ = try? self.markRemoteMemoCreated(matching: sending, remoteMemoID: serverID)
            }
        )
        let finalEntry = createdRemoteIDBox.withLock { $0 }.map { sending.markingRemoteMemoCreated(id: $0) } ?? sending
        return (finalEntry, card)
    }

    @discardableResult
    public func flush(
        using client: MemosClient,
        baseURL: URL,
        token: String
    ) async throws -> (flushed: [(clientClipId: String, card: RewindCard)], remaining: [OutboxEntry]) {
        let result = try await flushDetailed(using: client, baseURL: baseURL, token: token)
        return (result.flushed, result.remaining)
    }

    func flushDetailed(
        using client: MemosClient,
        baseURL: URL,
        token: String,
        now: Date = Date()
    ) async throws -> (
        flushed: [(clientClipId: String, card: RewindCard)],
        remaining: [OutboxEntry],
        quarantined: [OutboxDeadLetterEntry]
    ) {
        let entries = try readEntries()
        guard !entries.isEmpty else { return ([], [], []) }

        var flushed: [(clientClipId: String, card: RewindCard)] = []
        var sentEntries: [String: OutboxEntry] = [:]
        var deadLetterCandidates: [String: (entry: OutboxEntry, statusCode: Int?, reason: String)] = [:]

        for entry in entries {
            do {
                let delivered = try await deliver(entry, using: client, baseURL: baseURL, token: token)
                flushed.append((clientClipId: entry.clientClipId, card: delivered.card))
                sentEntries[entry.clientClipId] = delivered.entry
            } catch {
                if let failure = Self.nonRetryableFailure(for: error) {
                    deadLetterCandidates[entry.clientClipId] = (entry, failure.statusCode, failure.reason)
                }
                continue
            }
        }

        let (remaining, quarantined) = try SidecarFileLock.withFileLock(at: fileURL) {
            let current = try readEntries()
            var nextRemaining: [OutboxEntry] = []
            var toQuarantine: [OutboxDeadLetterEntry] = []
            nextRemaining.reserveCapacity(current.count)

            for entry in current {
                if let sent = sentEntries[entry.clientClipId]?.persistedSnapshot,
                   entry == sent
                    || entry.matchesExcludingConcurrentDeliveryFlags(sent)
                    || sent.matchesExcludingConcurrentDeliveryFlags(entry) {
                    continue
                }
                if let candidate = deadLetterCandidates[entry.clientClipId] {
                    let snapshot = candidate.entry.persistedSnapshot
                    if entry == snapshot
                        || entry.matchesExcludingConcurrentDeliveryFlags(snapshot)
                        || snapshot.matchesExcludingConcurrentDeliveryFlags(entry) {
                        toQuarantine.append(
                            OutboxDeadLetterEntry(
                                entry: entry,
                                statusCode: candidate.statusCode,
                                reason: candidate.reason,
                                quarantinedAt: now
                            )
                        )
                        continue
                    }
                }
                nextRemaining.append(entry)
            }

            if !toQuarantine.isEmpty {
                try appendDeadLetters(toQuarantine)
            }
            if nextRemaining.count != current.count {
                try writeEntries(nextRemaining)
            }
            return (nextRemaining, toQuarantine)
        }
        return (flushed, remaining, quarantined)
    }

    private func writeEntries(_ entries: [OutboxEntry]) throws {
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let lines = try entries.map { entry -> String in
            let lineData = try encoder.encode(entry)
            return String(decoding: lineData, as: UTF8.self)
        }
        try SidecarFile.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: fileURL)
    }
}

public struct HotCache: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let rawData: Data?
        public let cards: [RewindCard]

        public init(rawData: Data?, cards: [RewindCard]) {
            self.rawData = rawData
            self.cards = cards
        }
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func loadCards(now: Date = Date()) -> [RewindCard] {
        hotCards((try? readCards()) ?? [], now: now)
    }

    public func loadSnapshot(now: Date = Date()) -> Snapshot {
        let data = try? SidecarFile.read(at: fileURL)
        return Snapshot(rawData: data, cards: hotCards(decodeCards(from: data), now: now))
    }

    public func saveCards(_ cards: [RewindCard], now: Date = Date()) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writeCards(hotCards(cards, now: now))
        }
    }

    @discardableResult
    public func mergeSnapshot(
        _ incomingCards: [RewindCard],
        replacing previous: Snapshot,
        removing removedIDs: Set<String> = [],
        preferIncomingOnConflict: Bool = false,
        now: Date = Date()
    ) throws -> [RewindCard] {
        try commitMergedSnapshot(
            incomingCards, baselineCards: previous.cards, fastPathBaselineData: .some(previous.rawData),
            removing: removedIDs, preferIncomingOnConflict: preferIncomingOnConflict, now: now
        )
    }

    @discardableResult
    public func mergeSnapshot(
        _ incomingCards: [RewindCard],
        replacingCards previousCards: [RewindCard],
        removing removedIDs: Set<String> = [],
        preferIncomingOnConflict: Bool = true,
        now: Date = Date()
    ) throws -> [RewindCard] {
        try commitMergedSnapshot(
            incomingCards, baselineCards: previousCards,
            removing: removedIDs, preferIncomingOnConflict: preferIncomingOnConflict, now: now
        )
    }

    private func commitMergedSnapshot(
        _ incomingCards: [RewindCard],
        baselineCards: [RewindCard],
        fastPathBaselineData: Data?? = nil,
        removing removedIDs: Set<String>,
        preferIncomingOnConflict: Bool,
        now: Date
    ) throws -> [RewindCard] {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let currentData = try SidecarFile.read(at: fileURL)
            let nextCards: [RewindCard]
            if let expectedData = fastPathBaselineData, currentData == expectedData {
                nextCards = incomingCards.filter { !removedIDs.contains($0.id) }
            } else {
                nextCards = Self.threeWayMerge(
                    incoming: incomingCards, disk: decodeCards(from: currentData), baseline: baselineCards,
                    removedIDs: removedIDs, preferIncomingOnConflict: preferIncomingOnConflict
                )
            }
            let result = hotCards(nextCards, now: now)
            try writeCards(result)
            return result
        }
    }

    public func upsertCard(_ card: RewindCard, now: Date = Date()) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let existing = try readCards().filter { $0.id != card.id }
            try writeCards(hotCards([card] + existing, now: now))
        }
    }

    @discardableResult
    public func removeCard(id: String) throws -> Bool {
        try SidecarFileLock.withFileLock(at: fileURL) {
            let cards = try readCards()
            let remaining = cards.filter { $0.id != id }
            guard remaining.count != cards.count else { return false }
            try writeCards(remaining)
            return true
        }
    }

    private static func cardsEquivalentIgnoringSubsecondDate(_ lhs: RewindCard, _ rhs: RewindCard) -> Bool {
        lhs.id == rhs.id
            && lhs.isOfflinePending == rhs.isOfflinePending
            && lhs.status == rhs.status
            && lhs.title == rhs.title
            && lhs.rawContent.utf8.elementsEqual(rhs.rawContent.utf8)
            && lhs.verbatimText.utf8.elementsEqual(rhs.verbatimText.utf8)
            && abs(lhs.createdAt.timeIntervalSince(rhs.createdAt)) < 1.0
    }

    private static func threeWayMerge(
        incoming: [RewindCard],
        disk: [RewindCard],
        baseline: [RewindCard],
        removedIDs: Set<String>,
        preferIncomingOnConflict: Bool
    ) -> [RewindCard] {
        let baseByID = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let diskByID = Dictionary(disk.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let incomingByID = Dictionary(
            incoming.filter { !removedIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var merged: [RewindCard] = []
        let allIDs = Set(diskByID.keys).union(incomingByID.keys)
        merged.reserveCapacity(allIDs.count)

        for id in allIDs {
            if removedIDs.contains(id) { continue }
            let base = baseByID[id]
            let onDisk = diskByID[id]
            let next = incomingByID[id]

            switch (base, onDisk, next) {
            case (nil, let d?, nil):
                merged.append(d)
            case (nil, nil, let i?):
                merged.append(i)
            case (nil, let d?, let i?):
                if d.isOfflinePending && !i.isOfflinePending {
                    merged.append(i)
                } else {
                    merged.append(preferIncomingOnConflict ? i : d)
                }
            case (let b?, let d?, nil):
                if !cardsEquivalentIgnoringSubsecondDate(d, b) && !preferIncomingOnConflict {
                    merged.append(d)
                }
            case (let b?, nil, let i?):
                if preferIncomingOnConflict && !cardsEquivalentIgnoringSubsecondDate(i, b) {
                    merged.append(i)
                }
            case (let b?, let d?, let i?):
                if cardsEquivalentIgnoringSubsecondDate(d, b) {
                    merged.append(i)
                } else if cardsEquivalentIgnoringSubsecondDate(i, b) {
                    merged.append(d)
                } else if d.isOfflinePending && !i.isOfflinePending {
                    merged.append(i)
                } else {
                    merged.append(preferIncomingOnConflict ? i : d)
                }
            case (_, nil, nil):
                break
            }
        }
        return merged
    }

    private func decodeCards(from data: Data?) -> [RewindCard] {
        guard let data, !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RewindCard].self, from: data)) ?? []
    }

    private func readCards() throws -> [RewindCard] {
        decodeCards(from: try SidecarFile.read(at: fileURL))
    }

    private func writeCards(_ cards: [RewindCard]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        try SidecarFile.write(encoder.encode(cards), to: fileURL)
    }

    private func hotCards(_ cards: [RewindCard], now: Date) -> [RewindCard] {
        cards.compactMap { card in
            MemosWireFormat.parseMemo(
                id: card.id,
                rawContent: card.rawContent,
                createdAt: card.createdAt,
                now: now,
                isOfflinePending: card.isOfflinePending
            )
        }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
    }
}

public struct PlacesCache: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func load() -> [PlaceRecord] {
        (try? readPlaces()) ?? []
    }

    private func readPlaces() throws -> [PlaceRecord] {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return []
        }
        return (try? JSONDecoder().decode([PlaceRecord].self, from: data)) ?? []
    }

    public func save(_ places: [PlaceRecord]) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writePlaces(places)
        }
    }

    func saveSnapshot(_ places: [PlaceRecord], replacing previous: Data?) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            guard (try SidecarFile.read(at: fileURL)) == previous else { return }
            try writePlaces(places)
        }
    }

    public func upsert(_ place: PlaceRecord) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writePlaces(readPlaces().filter { $0.ref != place.ref } + [place])
        }
    }

    private func writePlaces(_ places: [PlaceRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(places.sorted { $0.ref < $1.ref })
        try SidecarFile.write(data, to: fileURL)
    }
}

public struct LibraryCache: Sendable {
    public static let currentVersion = 1
    public static let defaultFreshTTL: TimeInterval = 300

    public struct Entry: Codable, Equatable, Sendable {
        public let version: Int
        public let memosBaseURL: String
        public let credentialDigest: String
        public let syncedAt: Date
        public let isStale: Bool
        public let snippets: [SnippetRecord]
        public let places: [PlaceRecord]

        public init(
            version: Int = LibraryCache.currentVersion,
            memosBaseURL: String,
            credentialDigest: String,
            syncedAt: Date,
            isStale: Bool = false,
            snippets: [SnippetRecord],
            places: [PlaceRecord]
        ) {
            self.version = version
            self.memosBaseURL = memosBaseURL
            self.credentialDigest = credentialDigest
            self.syncedAt = syncedAt
            self.isStale = isStale
            self.snippets = snippets
            self.places = places
        }
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public static func credentialDigest(for token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func load() -> Entry? {
        try? readEntry()
    }

    public func loadFresh(
        baseURL: URL,
        token: String,
        ttl: TimeInterval = LibraryCache.defaultFreshTTL,
        now: Date = Date()
    ) -> Entry? {
        guard let entry = loadOfflineFallback(baseURL: baseURL, token: token),
              !entry.isStale else {
            return nil
        }
        let age = now.timeIntervalSince(entry.syncedAt)
        guard age >= -60, age <= ttl else {
            return nil
        }
        return entry
    }

    public func loadOfflineFallback(baseURL: URL, token: String) -> Entry? {
        guard let entry = load(),
              entry.version == Self.currentVersion else {
            return nil
        }
        let normalizedBase = MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString)
        guard entry.memosBaseURL == normalizedBase,
              entry.credentialDigest == Self.credentialDigest(for: token) else {
            return nil
        }
        return entry
    }

    public func save(
        snippets: [SnippetRecord],
        places: [PlaceRecord],
        baseURL: URL,
        token: String,
        syncedAt: Date = Date()
    ) throws {
        let entry = Entry(
            version: Self.currentVersion,
            memosBaseURL: MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString),
            credentialDigest: Self.credentialDigest(for: token),
            syncedAt: syncedAt,
            isStale: false,
            snippets: snippets,
            places: places.sorted { $0.ref < $1.ref }
        )
        try SidecarFileLock.withFileLock(at: fileURL) {
            try writeEntry(entry)
        }
    }

    func saveSnapshot(
        snippets: [SnippetRecord],
        places: [PlaceRecord],
        baseURL: URL,
        token: String,
        replacing previous: Data?,
        syncedAt: Date = Date()
    ) throws {
        let entry = Entry(
            version: Self.currentVersion,
            memosBaseURL: MemosWireFormat.normalizeBaseURLString(baseURL.absoluteString),
            credentialDigest: Self.credentialDigest(for: token),
            syncedAt: syncedAt,
            isStale: false,
            snippets: snippets,
            places: places.sorted { $0.ref < $1.ref }
        )
        try SidecarFileLock.withFileLock(at: fileURL) {
            guard (try SidecarFile.read(at: fileURL)) == previous else { return }
            try writeEntry(entry)
        }
    }

    public func markStale(
        removingSnippetIDs: Set<String> = [],
        upsertingPlace: PlaceRecord? = nil
    ) throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            guard let existing = try readEntry() else { return }
            let updatedSnippets = removingSnippetIDs.isEmpty
                ? existing.snippets
                : existing.snippets.filter { !removingSnippetIDs.contains($0.id) }
            let updatedPlaces: [PlaceRecord]
            if let upsertingPlace {
                updatedPlaces = (existing.places.filter { $0.ref != upsertingPlace.ref } + [upsertingPlace])
                    .sorted { $0.ref < $1.ref }
            } else {
                updatedPlaces = existing.places
            }
            let updated = Entry(
                version: existing.version,
                memosBaseURL: existing.memosBaseURL,
                credentialDigest: existing.credentialDigest,
                syncedAt: existing.syncedAt,
                isStale: true,
                snippets: updatedSnippets,
                places: updatedPlaces
            )
            try writeEntry(updated)
        }
    }

    public func clear() throws {
        try SidecarFileLock.withFileLock(at: fileURL) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private func readEntry() throws -> Entry? {
        guard let data = try SidecarFile.read(at: fileURL), !data.isEmpty else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Entry.self, from: data)
    }

    private func writeEntry(_ entry: Entry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(entry)
        try SidecarFile.write(data, to: fileURL)
    }
}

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
        return Self.sortAndDeduplicate(all[normalized] ?? [])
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
            all[normalized] = Self.sortAndDeduplicate(list)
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
            all[normalizedNew] = Self.sortAndDeduplicate(existingNew + oldNotes)
            try writeAll(all)
        }
    }

    public static func sortAndDeduplicate(_ notes: [SnippetNote]) -> [SnippetNote] {
        var byID: [String: SnippetNote] = [:]
        for note in notes {
            byID[note.id] = note
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }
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

public struct DeleteConfirmPreparation: Codable, Equatable, Sendable {
    public let id: String
    public let confirmToken: String
    public let expiresAt: Date
    public let ttlSeconds: Int

    public init(id: String, confirmToken: String, expiresAt: Date, ttlSeconds: Int = DeleteConfirmTokenStore.defaultTTLSeconds) {
        self.id = id
        self.confirmToken = confirmToken
        self.expiresAt = expiresAt
        self.ttlSeconds = ttlSeconds
    }
}

public struct DeleteConfirmTokenStore: Sendable {
    public static let defaultTTLSeconds = 60
    private static let maxStoredTokens = 128

    private struct StoredToken: Codable, Equatable {
        let id: String
        let token: String
        let expiresAtUnix: Double
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func issue(
        for snippetID: String,
        now: Date = Date(),
        ttlSeconds: Int = DeleteConfirmTokenStore.defaultTTLSeconds
    ) throws -> DeleteConfirmPreparation {
        let normalizedID = try MemosWireFormat.normalizeSnippetID(snippetID)
        let effectiveTTL = max(1, ttlSeconds)
        let token = try Self.generateRandomHexToken()
        let expiresAt = now.addingTimeInterval(TimeInterval(effectiveTTL))
        let nowUnix = now.timeIntervalSince1970

        try SidecarFileLock.withFileLock(at: fileURL) {
            var entries = try loadTokensLocked().filter { nowUnix < $0.expiresAtUnix }
            entries.append(StoredToken(id: normalizedID, token: token, expiresAtUnix: expiresAt.timeIntervalSince1970))
            if entries.count > Self.maxStoredTokens {
                entries.removeFirst(entries.count - Self.maxStoredTokens)
            }
            try writeTokensLocked(entries)
        }
        return DeleteConfirmPreparation(
            id: normalizedID,
            confirmToken: token,
            expiresAt: expiresAt,
            ttlSeconds: effectiveTTL
        )
    }

    public func consume(token rawToken: String, for snippetID: String, now: Date = Date()) throws -> Bool {
        let normalizedID = try MemosWireFormat.normalizeSnippetID(snippetID)
        let candidate = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return false }
        let nowUnix = now.timeIntervalSince1970

        return try SidecarFileLock.withFileLock(at: fileURL) {
            let loaded = try loadTokensLocked()
            var live = loaded.filter { nowUnix < $0.expiresAtUnix }
            let hadExpired = live.count != loaded.count

            var matchedIndex: Int?
            for (idx, entry) in live.enumerated() {
                if entry.id == normalizedID && Self.constantTimeEquals(entry.token, candidate) {
                    matchedIndex = idx
                    break
                }
            }
            if let matchedIndex {
                live.remove(at: matchedIndex)
                try writeTokensLocked(live)
                return true
            }
            if hadExpired {
                try writeTokensLocked(live)
            }
            return false
        }
    }

    private func loadTokensLocked() throws -> [StoredToken] {
        guard let data = try SidecarFile.read(at: fileURL, maxBytes: 512 * 1024), !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([StoredToken].self, from: data)) ?? []
    }

    private func writeTokensLocked(_ entries: [StoredToken]) throws {
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(entries)
        try AtomicFile.writeData(data, to: fileURL, permissions: 0o600)
    }

    private static func generateRandomHexToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw RewindError.ioError("SecRandomCopyBytes status=\(status)")
        }
        let hexDigits: [Character] = Array("0123456789abcdef")
        var chars: [Character] = []
        chars.reserveCapacity(32)
        for byte in bytes {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(chars)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }
}

public enum CLIPathInstallAction: String, Codable, Equatable, Sendable {
    case created
    case updated
    case unchanged
}

public struct CLIPathInstallStatus: Codable, Equatable, Sendable {
    public let installed: Bool
    public let symlinkPath: String
    public let targetPath: String?
    public let onPath: Bool
    public let conflict: Bool
    public let conflictReason: String?

    public init(
        installed: Bool,
        symlinkPath: String,
        targetPath: String?,
        onPath: Bool,
        conflict: Bool,
        conflictReason: String?
    ) {
        self.installed = installed
        self.symlinkPath = symlinkPath
        self.targetPath = targetPath
        self.onPath = onPath
        self.conflict = conflict
        self.conflictReason = conflictReason
    }
}

public struct CLIPathInstallResult: Codable, Equatable, Sendable {
    public let installed: Bool
    public let symlinkPath: String
    public let targetPath: String
    public let onPath: Bool
    public let action: CLIPathInstallAction

    public init(
        installed: Bool,
        symlinkPath: String,
        targetPath: String,
        onPath: Bool,
        action: CLIPathInstallAction
    ) {
        self.installed = installed
        self.symlinkPath = symlinkPath
        self.targetPath = targetPath
        self.onPath = onPath
        self.action = action
    }
}

public enum CLIPathInstallError: Error, LocalizedError, Equatable, Sendable {
    case conflict(path: String, reason: String)
    case missingSourceBinary(path: String)
    case invalidTargetDirectory(String)
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .conflict(let path, let reason):
            return "Refusing to overwrite \(path): \(reason)"
        case .missingSourceBinary(let path):
            return "Source coding-rewind binary is missing or not executable at \(path)."
        case .invalidTargetDirectory(let raw):
            return "Invalid target directory '\(raw)'."
        case .ioError(let detail):
            return "Failed to install coding-rewind symlink: \(detail)"
        }
    }
}

public enum CLIPathInstaller {
    public static let commandName = "coding-rewind"

    public static func defaultTargetDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(environment: environment)
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .standardizedFileURL
    }

    public static func resolveTargetDirectory(
        _ raw: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        guard let raw else {
            return defaultTargetDirectory(environment: environment)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.utf8.contains(0) else {
            throw CLIPathInstallError.invalidTargetDirectory(raw)
        }
        let expanded = expandHome(trimmed, environment: environment)
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    public static func isDirectoryOnPath(
        _ directoryURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let rawPath = environment["PATH"] ?? ""
        guard !rawPath.isEmpty else { return false }
        let stdTarget = directoryURL.standardizedFileURL.path
        let realTarget = directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        for rawEntry in rawPath.split(separator: ":") {
            let entry = String(rawEntry).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            let expanded = expandHome(entry, environment: environment)
            let entryURL = URL(fileURLWithPath: expanded, isDirectory: true)
            let stdEntry = entryURL.standardizedFileURL.path
            let realEntry = entryURL.resolvingSymlinksInPath().standardizedFileURL.path
            if stdEntry == stdTarget || realEntry == realTarget || stdEntry == realTarget || realEntry == stdTarget {
                return true
            }
        }
        return false
    }

    public static func status(
        targetDir: URL? = nil,
        allowedDataDirURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CLIPathInstallStatus {
        let dirURL = (targetDir ?? defaultTargetDirectory(environment: environment)).standardizedFileURL
        let symlinkURL = dirURL.appendingPathComponent(commandName, isDirectory: false)
        let onPath = isDirectoryOnPath(dirURL, environment: environment)

        var st = stat()
        if lstat(symlinkURL.path, &st) != 0 {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: nil,
                onPath: onPath,
                conflict: false,
                conflictReason: nil
            )
        }

        if (st.st_mode & S_IFMT) != S_IFLNK {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: nil,
                onPath: onPath,
                conflict: true,
                conflictReason: "Existing non-symlink entry occupies \(symlinkURL.path)."
            )
        }

        guard let rawDest = try? FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path) else {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: nil,
                onPath: onPath,
                conflict: true,
                conflictReason: "Unable to read symlink destination at \(symlinkURL.path)."
            )
        }
        let resolvedDest = resolveSymlinkDestination(rawDest, relativeTo: dirURL)
        let isRewindTarget = isCodingRewindBinaryPath(
            resolvedDest.path,
            expectedTargetPath: nil,
            allowedDataDirURL: allowedDataDirURL
        )
        if !isRewindTarget {
            return CLIPathInstallStatus(
                installed: false,
                symlinkPath: symlinkURL.path,
                targetPath: resolvedDest.path,
                onPath: onPath,
                conflict: true,
                conflictReason: "Existing symlink points to non-CodingRewind target '\(resolvedDest.path)'."
            )
        }
        let executable = FileManager.default.isExecutableFile(atPath: resolvedDest.path)
        return CLIPathInstallStatus(
            installed: executable,
            symlinkPath: symlinkURL.path,
            targetPath: resolvedDest.path,
            onPath: onPath,
            conflict: false,
            conflictReason: nil
        )
    }

    public static func install(
        targetDir: URL? = nil,
        sourceBinary: URL? = nil,
        allowedDataDirURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> CLIPathInstallResult {
        let dirURL = (targetDir ?? defaultTargetDirectory(environment: environment)).standardizedFileURL
        let symlinkURL = dirURL.appendingPathComponent(commandName, isDirectory: false)
        let targetURL = try resolveSourceBinary(
            explicit: sourceBinary,
            allowedDataDirURL: allowedDataDirURL,
            environment: environment
        )

        guard targetURL.standardizedFileURL.path != symlinkURL.standardizedFileURL.path,
              targetURL.resolvingSymlinksInPath().standardizedFileURL.path != symlinkURL.standardizedFileURL.path else {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "Source binary path is the same as the symlink path."
            )
        }

        var dirStat = stat()
        if lstat(dirURL.path, &dirStat) == 0 {
            let modeType = dirStat.st_mode & S_IFMT
            if modeType != S_IFDIR && modeType != S_IFLNK {
                throw CLIPathInstallError.conflict(
                    path: dirURL.path,
                    reason: "Target directory path exists as a non-directory file."
                )
            }
            if modeType == S_IFLNK {
                var resolvedDirStat = stat()
                if stat(dirURL.path, &resolvedDirStat) != 0 {
                    throw CLIPathInstallError.conflict(
                        path: dirURL.path,
                        reason: "Target directory symlink is dangling or unreadable."
                    )
                }
                if (resolvedDirStat.st_mode & S_IFMT) != S_IFDIR {
                    throw CLIPathInstallError.conflict(
                        path: dirURL.path,
                        reason: "Target directory symlink points to a non-directory file."
                    )
                }
            }
        }
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let onPath = isDirectoryOnPath(dirURL, environment: environment)
        let action: CLIPathInstallAction

        var st = stat()
        if lstat(symlinkURL.path, &st) != 0 {
            guard errno == ENOENT else {
                throw CLIPathInstallError.ioError("lstat(\(symlinkURL.path)) errno=\(errno)")
            }
            if symlink(targetURL.path, symlinkURL.path) == 0 {
                action = .created
            } else if errno == EEXIST {
                action = try replaceExistingSymlink(
                    symlinkURL: symlinkURL,
                    dirURL: dirURL,
                    targetURL: targetURL,
                    allowedDataDirURL: allowedDataDirURL
                )
            } else {
                throw CLIPathInstallError.ioError("symlink errno=\(errno)")
            }
        } else {
            action = try replaceExistingSymlink(
                symlinkURL: symlinkURL,
                dirURL: dirURL,
                targetURL: targetURL,
                allowedDataDirURL: allowedDataDirURL
            )
        }

        return CLIPathInstallResult(
            installed: true,
            symlinkPath: symlinkURL.path,
            targetPath: targetURL.path,
            onPath: onPath,
            action: action
        )
    }

    private static func replaceExistingSymlink(
        symlinkURL: URL,
        dirURL: URL,
        targetURL: URL,
        allowedDataDirURL: URL?
    ) throws -> CLIPathInstallAction {
        var st = stat()
        guard lstat(symlinkURL.path, &st) == 0 else {
            throw CLIPathInstallError.ioError("lstat(\(symlinkURL.path)) errno=\(errno)")
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "An existing regular file or directory is present at \(symlinkURL.path)."
            )
        }
        let rawDest: String
        do {
            rawDest = try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path)
        } catch {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "Unable to read existing symlink target."
            )
        }
        let resolvedExisting = resolveSymlinkDestination(rawDest, relativeTo: dirURL)
        if resolvedExisting.path == targetURL.path {
            return .unchanged
        }
        guard isCodingRewindBinaryPath(
            resolvedExisting.path,
            expectedTargetPath: targetURL.path,
            allowedDataDirURL: allowedDataDirURL
        ) else {
            throw CLIPathInstallError.conflict(
                path: symlinkURL.path,
                reason: "Existing symlink points to non-CodingRewind binary '\(resolvedExisting.path)'."
            )
        }
        let tempURL = dirURL.appendingPathComponent(".\(commandName).link-\(UUID().uuidString)", isDirectory: false)
        guard symlink(targetURL.path, tempURL.path) == 0 else {
            throw CLIPathInstallError.ioError("symlink temp errno=\(errno)")
        }
        if rename(tempURL.path, symlinkURL.path) != 0 {
            let code = errno
            unlink(tempURL.path)
            throw CLIPathInstallError.ioError("rename symlink errno=\(code)")
        }
        return .updated
    }

    private static func resolveSourceBinary(
        explicit: URL?,
        allowedDataDirURL: URL?,
        environment: [String: String]
    ) throws -> URL {
        if let explicit {
            let candidate = explicit.standardizedFileURL
            guard isExecutableRegularFile(candidate) else {
                throw CLIPathInstallError.missingSourceBinary(path: candidate.path)
            }
            return candidate
        }
        let stableBin: URL?
        if let allowedDataDirURL {
            stableBin = allowedDataDirURL
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent(commandName, isDirectory: false)
                .standardizedFileURL
        } else if let paths = try? StoragePaths.resolve(environment: environment) {
            stableBin = paths.binDirectoryURL
                .appendingPathComponent(commandName, isDirectory: false)
                .standardizedFileURL
        } else {
            stableBin = nil
        }
        if let stableBin, isExecutableRegularFile(stableBin) {
            return stableBin
        }
        if let running = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL {
            if running.lastPathComponent == commandName, isExecutableRegularFile(running) {
                return running
            }
            let parentDir = running.deletingLastPathComponent()
            let contentsDir = parentDir.deletingLastPathComponent()
            if parentDir.lastPathComponent == "MacOS", contentsDir.lastPathComponent == "Contents" {
                let bundledHelper = contentsDir
                    .appendingPathComponent("Helpers", isDirectory: true)
                    .appendingPathComponent(commandName, isDirectory: false)
                    .standardizedFileURL
                if isExecutableRegularFile(bundledHelper) {
                    return bundledHelper
                }
            }
        }
        throw CLIPathInstallError.missingSourceBinary(path: stableBin?.path ?? commandName)
    }

    private static func isExecutableRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard stat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func resolveSymlinkDestination(_ rawDest: String, relativeTo dirURL: URL) -> URL {
        if rawDest.hasPrefix("/") {
            return URL(fileURLWithPath: rawDest).standardizedFileURL
        }
        return dirURL.appendingPathComponent(rawDest).standardizedFileURL
    }

    private static func isCodingRewindBinaryPath(
        _ rawPath: String,
        expectedTargetPath: String?,
        allowedDataDirURL: URL?
    ) -> Bool {
        let normalized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        if let expectedTargetPath {
            let normalizedExpected = URL(fileURLWithPath: expectedTargetPath).standardizedFileURL.path
            if normalized == normalizedExpected {
                return true
            }
        }
        if let allowedDataDirURL {
            let dataBin = allowedDataDirURL
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent(commandName, isDirectory: false)
                .standardizedFileURL.path
            if normalized == dataBin {
                return true
            }
        }
        if normalized.hasSuffix("/CodingRewind/bin/\(commandName)")
            || normalized.hasSuffix("/CodingRewind.app/Contents/Helpers/\(commandName)") {
            return true
        }
        let components = URL(fileURLWithPath: normalized).pathComponents
        if components.last == commandName,
           components.contains(where: { $0 == "CodingRewind" || $0 == "CodingRewind.app" }) {
            return true
        }
        return false
    }

    private static func homeDirectory(environment: [String: String]) -> URL {
        if let rawHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHome.isEmpty,
           rawHome.hasPrefix("/") {
            return URL(fileURLWithPath: rawHome, isDirectory: true).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
    }

    private static func expandHome(_ raw: String, environment: [String: String]) -> String {
        if raw == "~" {
            return homeDirectory(environment: environment).path
        }
        if raw.hasPrefix("~/") {
            let rest = String(raw.dropFirst(2))
            return homeDirectory(environment: environment).appendingPathComponent(rest).path
        }
        return (raw as NSString).expandingTildeInPath
    }
}
