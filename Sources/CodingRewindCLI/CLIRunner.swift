// SPDX-License-Identifier: MIT

import CodingRewindCore
import CryptoKit
import Darwin
import Foundation

private final class MCPSessionTokenBox: @unchecked Sendable {
    struct Key: Equatable, Sendable {
        let normalizedBaseURL: String
        let credentialFingerprint: String
    }

    private let lock = NSLock()
    private var key: Key?
    private var token: String?
    private var snapshots = LibrarySnapshotCache(initialState: nil)

    func get(for key: Key?) -> (token: String?, snapshots: LibrarySnapshotCache?) {
        lock.withLock {
            if self.key != key {
                self.key = key
                token = nil
                snapshots = LibrarySnapshotCache(initialState: nil)
            }
            return (token, key == nil ? nil : snapshots)
        }
    }

    func set(_ token: String, for key: Key) {
        lock.withLock {
            if self.key == key { self.token = token }
        }
    }

    func invalidate(_ token: String, for key: Key) {
        lock.withLock {
            if self.key == key, self.token == token {
                self.token = nil
                snapshots.withLock { $0 = nil }
            }
        }
    }

    func invalidateSnapshot() {
        lock.withLock { snapshots.withLock { $0 = nil } }
    }

    static func fingerprint(paths: StoragePaths, bundledURL: URL?, isQAMode: Bool, envToken: String) -> String {
        if !envToken.isEmpty { return SHA256.hash(data: Data(envToken.utf8)).description }
        if isQAMode { return "qa:keychain" }
        let url = bundledURL ?? paths.developerCredentialsFileURL
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { return "keychain" }
        return "\(url.path):\(metadata.st_mtimespec.tv_sec):\(metadata.st_mtimespec.tv_nsec):\(metadata.st_size):\(metadata.st_ctimespec.tv_sec):\(metadata.st_ctimespec.tv_nsec)"
    }
}

public enum CLIRunner {
    private struct VersionPayload: Codable, Equatable, Sendable {
        let name: String
        let version: String
    }

    public static func run(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping @Sendable () -> Date = Date.init,
        inputFD: Int32 = STDIN_FILENO,
        writeStdout: (String) -> Void = { _ = writeUTF8($0, to: STDOUT_FILENO) },
        writeStderr: (String) -> Void = { _ = writeUTF8($0, to: STDERR_FILENO) },
        mcpOutputFD: Int32 = STDOUT_FILENO,
        repositoryFactory: (@Sendable (StoragePaths, [String: String], URL?) -> any SnippetQuerying)? = nil,
        executableValidator: @escaping DeveloperCredentialsResolver.ExecutableValidator = DeveloperCredentialsResolver.isTrustedOnePasswordCLI
    ) async -> Int32 {
        let command: CLICommand
        do {
            command = try CLIParser.parse(arguments: arguments)
        } catch {
            writeStderr("Error: \(describeError(error))\n")
            return 64
        }

        let factory: @Sendable (StoragePaths, [String: String], URL?) -> any SnippetQuerying =
            repositoryFactory ?? { paths, env, bundledURL in
                SnippetRepository(
                    paths: paths,
                    environment: env,
                    bundledDeveloperCredentialsURL: bundledURL,
                    executableValidator: executableValidator
                )
            }

        let executablePath = arguments.first
        switch command {
        case .help:
            writeStdout(CLIParser.usageText + "\n")
            return 0

        case .version(let json):
            if json {
                if let text = try? SnippetFormatter.encodePrettyJSON(
                    VersionPayload(name: "coding-rewind", version: CLIParser.versionString)
                ) {
                    writeStdout(text + "\n")
                    return 0
                }
            }
            writeStdout("coding-rewind \(CLIParser.versionString)\n")
            return 0

        case .list(let query, let dataDir, let json),
             .search(let query, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.listSnippets(query, now: now())
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatQueryResultMarkdown(result) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .get(let id, let includeContext, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let record = try await repo.getSnippet(id: id, includeContext: includeContext, now: now())
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(record) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatSnippetDetailMarkdown(record) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .create(let textSource, var input, let gitSource, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }
            let resolvedText: String
            do {
                if let gitSource {
                    let source = try gitSource.resolve()
                    input.sourceTitle = source.title
                    input.sourceURL = source.url.absoluteString
                }
                resolvedText = try resolveTextSource(textSource, inputFD: inputFD, fieldName: "snippet text")
            } catch let error where error is CLIValidationError || error is GitSourceRequest.ValidationError {
                writeStderr("Error: \(describeError(error))\n")
                return 64
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }
            input.text = resolvedText
            if input.sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "antigravity",
               input.conversationContext == nil,
               let sourceURL = input.sourceURL,
               let convID = AntigravityConversationID(sourceURL: sourceURL),
               let homeDirectory = resolveAntigravityHomeDirectory(environment: environment) {
                let preferredRole: ConversationContextSlicer.Role? = input.messageAnchor?.role.map {
                    $0 == .user ? .user : .assistant
                }
                input.conversationContext = await AntigravityCaptureContext(homeDirectory: homeDirectory).resolve(
                    conversationID: convID,
                    selectedText: resolvedText,
                    sessionTitle: input.sourceTitle ?? "Antigravity",
                    preferredStepIndex: input.messageAnchor?.stepIndex,
                    preferredRole: preferredRole
                )
            }
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let record = try await repo.createSnippet(input, now: now())
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(record) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatCreatedMarkdown(record) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .update(let id, let patch, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let record = try await repo.updateSnippetMetadata(id: id, patch: patch, now: now())
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(record) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatUpdatedMarkdown(record) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .note(let id, let textSource, let author, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }
            let resolvedNote: String
            do {
                resolvedNote = try resolveTextSource(textSource, inputFD: inputFD, fieldName: "note text")
            } catch let error as CLIValidationError {
                writeStderr("Error: \(describeError(error))\n")
                return 64
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let record = try await repo.appendSnippetNote(
                    id: id,
                    input: SnippetNoteInput(note: resolvedNote, author: author),
                    now: now()
                )
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(record) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatNotedMarkdown(record) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .archive(let id, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let record = try await repo.archiveSnippet(id: id)
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(record) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatArchivedMarkdown(record) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .delete(let id, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.deleteSnippet(id: id)
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatDeletedMarkdown(result) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .placeList(let includeArchived, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.listPlaces(includeArchived: includeArchived)
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatPlaceListMarkdown(result) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .placeAdd(let place, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let saved = try await repo.upsertPlace(place)
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(saved) + "\n")
                } else {
                    writeStdout("Saved place #\(saved.ref.tag)\n\n" + SnippetFormatter.formatPlaceLine(saved) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .linkAdd(let sourceID, let kind, let targetID, let rationale, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.applyKnowledgeGraph(
                    KnowledgeGraphApplyInput(
                        addLinks: [KnowledgeLinkAddition(sourceID: sourceID, targetID: targetID, kind: kind, rationale: rationale)]
                    ),
                    now: now()
                )
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatKnowledgeGraphApplyMarkdown(result) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .linkRemove(let sourceID, let kind, let targetID, let dataDir, let json):
            do {
                try ensureCLIWriteAccessAllowed(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.applyKnowledgeGraph(
                    KnowledgeGraphApplyInput(
                        removeLinks: [KnowledgeLinkRemoval(sourceID: sourceID, targetID: targetID, kind: kind)]
                    ),
                    now: now()
                )
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatKnowledgeGraphApplyMarkdown(result) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .tensions(let place, let windowHours, let kinds, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.listKnowledgeTensions(
                    place: place,
                    windowHours: windowHours,
                    kinds: kinds,
                    now: now()
                )
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatTensionsMarkdown(result) + "\n")
                }
                return 0
            } catch {
                writeStderr("Error: \(describeError(error))\n")
                return 1
            }

        case .mcp(let dataDir):
            let sessionTokenBox = MCPSessionTokenBox()
            let server = MCPServer(
                repositoryProvider: {
                    if let repositoryFactory {
                        return try makeRepository(
                            dataDirOverride: dataDir,
                            environment: environment,
                            executablePath: executablePath,
                            factory: repositoryFactory
                        )
                    }
                    let context = try resolveRepositoryContext(
                        dataDirOverride: dataDir,
                        environment: environment,
                        executablePath: executablePath
                    )
                    let sessionEnv = context.environment
                    let baseURL = context.paths.resolveMemosBaseURL(environment: sessionEnv)
                    let envToken = sessionEnv[StoragePaths.memosTokenEnvironmentKey]?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let key = baseURL.map {
                        MCPSessionTokenBox.Key(
                            normalizedBaseURL: $0.absoluteString,
                            credentialFingerprint: MCPSessionTokenBox.fingerprint(
                                paths: context.paths,
                                bundledURL: context.bundledCredentialsURL,
                                isQAMode: sessionEnv[StoragePaths.qaEnvironmentKey] == "1",
                                envToken: envToken
                            )
                        )
                    }
                    let cached = sessionTokenBox.get(for: key)
                    let resolution = key.map { _ in
                        cached.token.map(DeveloperCredentialsResolver.TokenResolution.resolved)
                            ?? DeveloperCredentialsResolver.resolveToken(
                                paths: context.paths,
                                environment: sessionEnv,
                                bundledDeveloperCredentialsURL: context.bundledCredentialsURL,
                                executableValidator: executableValidator
                            )
                    }
                    var client = MemosClient()
                    if let key, case .resolved(let token) = resolution {
                        sessionTokenBox.set(token, for: key)
                        client = MemosClient(onUnauthorized: { sessionTokenBox.invalidate(token, for: key) })
                    }
                    return SnippetRepository(
                        paths: context.paths,
                        environment: sessionEnv,
                        bundledDeveloperCredentialsURL: context.bundledCredentialsURL,
                        client: client,
                        preResolvedBaseURL: baseURL,
                        preResolvedToken: resolution,
                        snapshotCache: cached.snapshots,
                        executableValidator: executableValidator
                    )
                },
                accessModeProvider: {
                    guard let context = try? resolveRepositoryContext(
                        dataDirOverride: dataDir,
                        environment: environment,
                        executablePath: executablePath
                    ) else {
                        return .readOnly
                    }
                    return context.paths.resolveAIAccessMode(environment: context.environment)
                },
                now: now,
                onMutation: { sessionTokenBox.invalidateSnapshot() }
            )
            return await server.run(inputFD: inputFD, outputFD: mcpOutputFD)
        }
    }

    private static func resolveTextSource(
        _ source: CLITextSource,
        inputFD: Int32,
        fieldName: String
    ) throws -> String {
        switch source {
        case .inline(let text):
            return text
        case .stdin:
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let bytesRead = Darwin.read(inputFD, &chunk, chunk.count)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw RewindError.ioError("stdin read errno=\(errno)")
                }
                if bytesRead == 0 {
                    break
                }
                if buffer.count + bytesRead > MCPServer.maxLineBytes {
                    throw CLIValidationError("Standard input exceeds maximum size of \(MCPServer.maxLineBytes) bytes.")
                }
                buffer.append(contentsOf: chunk[0..<bytesRead])
            }
            let text = String(decoding: buffer, as: UTF8.self)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIValidationError("Standard input did not contain any \(fieldName).")
            }
            return text
        }
    }

    private static func resolveRepositoryContext(
        dataDirOverride: String?,
        environment: [String: String],
        executablePath: String?
    ) throws -> (paths: StoragePaths, environment: [String: String], bundledCredentialsURL: URL?) {
        var resolvedEnv = environment
        let hasCustomDataDir: Bool
        if let dataDirOverride {
            let expanded = (dataDirOverride as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            resolvedEnv[StoragePaths.dataDirEnvironmentKey] = url.path
            hasCustomDataDir = true
        } else {
            let envDataDir = environment[StoragePaths.dataDirEnvironmentKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            hasCustomDataDir = !envDataDir.isEmpty
        }

        let paths = try StoragePaths.resolve(environment: resolvedEnv)
        let bundledCredentialsURL = resolveBundledCredentialsURL(
            executablePath: executablePath,
            hasCustomDataDir: hasCustomDataDir,
            environment: resolvedEnv
        )
        return (paths, resolvedEnv, bundledCredentialsURL)
    }

    package static func resolveAntigravityHomeDirectory(
        environment: [String: String],
        fallbackHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        if let rawHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHome.isEmpty,
           rawHome.hasPrefix("/") {
            return URL(fileURLWithPath: rawHome, isDirectory: true)
        }
        if environment[StoragePaths.qaEnvironmentKey] == "1" {
            return nil
        }
        return fallbackHomeDirectory
    }

    package static func resolveBundledCredentialsURL(
        executablePath: String?,
        hasCustomDataDir: Bool,
        environment: [String: String],
        fallbackExecutableURL: URL? = Bundle.main.executableURL
    ) -> URL? {
        guard !hasCustomDataDir,
              environment[StoragePaths.qaEnvironmentKey] != "1" else {
            return nil
        }
        let execURL: URL?
        if let executablePath, !executablePath.isEmpty, executablePath.contains("/") {
            execURL = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        } else {
            execURL = fallbackExecutableURL?.resolvingSymlinksInPath()
        }
        guard let execURL else { return nil }
        let helpersDir = execURL.deletingLastPathComponent()
        let contentsDir = helpersDir.deletingLastPathComponent()
        guard helpersDir.lastPathComponent == "Helpers",
              contentsDir.lastPathComponent == "Contents" else {
            return nil
        }
        let candidate = contentsDir
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("DeveloperCredentials.plist", isDirectory: false)
        return FileManager.default.isReadableFile(atPath: candidate.path) ? candidate : nil
    }

    private static func ensureCLIWriteAccessAllowed(
        dataDirOverride: String?,
        environment: [String: String],
        executablePath: String?
    ) throws {
        let context = try resolveRepositoryContext(
            dataDirOverride: dataDirOverride,
            environment: environment,
            executablePath: executablePath
        )
        guard context.paths.resolveAIAccessMode(environment: context.environment) == .readWrite else {
            throw RewindError.aiWriteDisabled
        }
    }

    private static func makeRepository(
        dataDirOverride: String?,
        environment: [String: String],
        executablePath: String?,
        factory: @Sendable (StoragePaths, [String: String], URL?) -> any SnippetQuerying
    ) throws -> any SnippetQuerying {
        let context = try resolveRepositoryContext(
            dataDirOverride: dataDirOverride,
            environment: environment,
            executablePath: executablePath
        )
        return factory(context.paths, context.environment, context.bundledCredentialsURL)
    }

    private static func describeError(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            return desc
        }
        return String(describing: error)
    }

    @discardableResult
    public static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 {
                    return false
                }
                remaining -= written
                offset += written
            }
            return true
        }
    }

    @discardableResult
    public static func writeUTF8(_ string: String, to fd: Int32) -> Bool {
        writeAll(Data(string.utf8), to: fd)
    }
}
