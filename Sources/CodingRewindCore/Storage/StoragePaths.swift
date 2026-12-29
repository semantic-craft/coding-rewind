// SPDX-License-Identifier: MIT

import Darwin
import Foundation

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
              let data = SidecarFile.readRegularFileDescriptor(fd, maxBytes: 1024 * 1024),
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
