// SPDX-License-Identifier: MIT

import CodingRewindCore
import Darwin
import Foundation

private typealias RepositoryContext = (paths: StoragePaths, environment: [String: String], bundledCredentialsURL: URL?)

private final class MCPSessionTokenBox: @unchecked Sendable {
    struct Key: Equatable, Sendable {
        let normalizedBaseURL: String
        let credentialFingerprint: String
    }

    private let lock = NSLock()
    private var fixedDirectory: RepositoryContext?
    private var key: Key?
    private var token: String?
    private var tokenExpiresAt: Date?
    private var missingRequest: MemosCredentialContext?
    private var lastTokenDigest: String?
    private var snapshots = LibrarySnapshotCache(initialState: nil)

    // Reuse only the explicit --data-dir paths. The endpoint, access mode
    // and credential generation are still read from disk on demand.
    func directoryContext(resolve: () throws -> RepositoryContext) rethrows -> RepositoryContext {
        try lock.withLock {
            if let fixedDirectory { return fixedDirectory }
            let context = try resolve()
            fixedDirectory = context
            return context
        }
    }

    func get(
        for key: Key?, now: Date, allowMissing: Bool = false
    ) -> (token: String?, confirmedMissing: MemosCredentialContext?, snapshots: LibrarySnapshotCache?) {
        lock.withLock {
            if self.key != key {
                self.key = key
                token = nil
                tokenExpiresAt = nil
                lastTokenDigest = nil
                snapshots = LibrarySnapshotCache(initialState: nil)
            } else if let expires = tokenExpiresAt, now >= expires {
                token = nil
                tokenExpiresAt = nil
            }
            // A deadline without a token represents only a confirmed Keychain miss.
            if !allowMissing, token == nil { tokenExpiresAt = nil }
            if tokenExpiresAt == nil { missingRequest = nil }
            return (token, missingRequest, key == nil ? nil : snapshots)
        }
    }

    func recordResolution(
        _ request: MemosCredentialContext,
        for key: Key,
        ttl: TimeInterval?,
        confirmedMissing: Bool = false,
        now: Date
    ) {
        lock.withLock {
            guard self.key == key else { return }
            missingRequest = nil
            switch request.resolution {
            case .resolved(let resolvedToken):
                let digest = LibraryCache.credentialDigest(for: resolvedToken)
                if let previousDigest = lastTokenDigest, previousDigest != digest {
                    snapshots.withLock { $0 = nil }
                }
                token = resolvedToken
                lastTokenDigest = digest
                tokenExpiresAt = ttl.map { now.addingTimeInterval($0) }
            case .missing, .developerCredentialsFailed:
                token = nil
                if confirmedMissing, request.resolution == .missing { missingRequest = request }
                tokenExpiresAt = missingRequest == nil ? nil : ttl.map { now.addingTimeInterval($0) }
                if lastTokenDigest != nil {
                    snapshots.withLock { $0 = nil }
                }
                lastTokenDigest = nil
            }
        }
    }

    func invalidate(_ token: String, for key: Key) {
        lock.withLock {
            if self.key == key, self.token == nil || self.token == token {
                self.token = nil
                self.tokenExpiresAt = nil
                self.missingRequest = nil
                self.lastTokenDigest = nil
                snapshots.withLock { $0 = nil }
            }
        }
    }

    func invalidateSnapshot() {
        lock.withLock { snapshots.withLock { $0 = nil } }
    }
}

public enum CLIRunner {
    package static let defaultKeychainCacheTTL: TimeInterval = 30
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
        await run(
            arguments: arguments,
            environment: environment,
            now: now,
            inputFD: inputFD,
            writeStdout: writeStdout,
            writeStderr: writeStderr,
            mcpOutputFD: mcpOutputFD,
            repositoryFactory: repositoryFactory,
            executableValidator: executableValidator,
            keychainTokenReader: KeychainTokenStore.resolveToken,
            keychainStatusReader: KeychainTokenStore.lookup
        )
    }

    package static func run(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping @Sendable () -> Date = Date.init,
        inputFD: Int32 = STDIN_FILENO,
        writeStdout: (String) -> Void = { _ = writeUTF8($0, to: STDOUT_FILENO) },
        writeStderr: (String) -> Void = { _ = writeUTF8($0, to: STDERR_FILENO) },
        mcpOutputFD: Int32 = STDOUT_FILENO,
        repositoryFactory: (@Sendable (StoragePaths, [String: String], URL?) -> any SnippetQuerying)? = nil,
        executableValidator: @escaping DeveloperCredentialsResolver.ExecutableValidator = DeveloperCredentialsResolver.isTrustedOnePasswordCLI,
        keychainTokenReader: @escaping MemosCredentialProvider.KeychainTokenReader,
        keychainStatusReader: (@Sendable ([String: String]) -> KeychainTokenStore.Lookup)? = nil
    ) async -> Int32 {
        let redactedSecrets: [String] = [
            environment[StoragePaths.memosTokenEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        ].compactMap { $0 }.filter { !$0.isEmpty }

        let command: CLICommand
        do {
            command = try CLIParser.parse(arguments: arguments)
        } catch {
            return emitError(
                error,
                json: CLIParser.requestedJSONOutput(arguments: arguments),
                redactedSecrets: redactedSecrets,
                writeStderr: writeStderr
            )
        }

        let factory: @Sendable (StoragePaths, [String: String], URL?) -> any SnippetQuerying =
            repositoryFactory ?? { paths, env, bundledURL in
                SnippetRepository(provider: MemosCredentialProvider(
                    paths: paths, environment: env, bundledURL: bundledURL,
                    executableValidator: executableValidator, keychainTokenReader: keychainTokenReader
                ))
            }

        let executablePath = arguments.first
        // Check before resolving Git objects, reading stdin or issuing/consuming delete tokens.
        if let request = command.repositoryAccess {
            do {
                try request.access.check {
                    let context = try resolveRepositoryContext(
                        dataDirOverride: request.dataDir, environment: environment, executablePath: executablePath
                    )
                    return context.paths.resolveAIAccessMode(environment: context.environment)
                }
            } catch {
                return emitError(error, json: request.json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }
        }

        switch command {
        case .help(let subcommand):
            writeStdout(CLIParser.helpText(for: subcommand) + "\n")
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

        case .list(let query, let maxExcerptChars, let dataDir, let json),
             .search(let query, let maxExcerptChars, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.listSnippets(query, now: now())
                if json {
                    if let maxExcerptChars, maxExcerptChars > 0 {
                        let budgeted = SnippetFormatter.formatQueryResultPayload(
                            result,
                            maxExcerptChars: maxExcerptChars,
                            includeDataTrust: false
                        )
                        writeStdout(try SnippetFormatter.encodePrettyJSON(budgeted) + "\n")
                    } else {
                        writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                    }
                } else {
                    writeStdout(SnippetFormatter.formatQueryResultMarkdown(result, maxExcerptChars: maxExcerptChars) + "\n")
                }
                return 0
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .create(let textSource, var input, let gitSource, let dataDir, let json):
            let resolvedText: String
            do {
                if let gitSource {
                    let source = try gitSource.resolve()
                    input.sourceTitle = source.title
                    input.sourceURL = source.url.absoluteString
                }
                resolvedText = try await resolveTextSource(textSource, inputFD: inputFD, fieldName: "snippet text")
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }
            input.text = resolvedText
            input = await resolveAntigravityCreateContext(
                input,
                homeDirectory: resolveAntigravityHomeDirectory(environment: environment)
            )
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .update(let id, let patch, let dataDir, let json):
            do {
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .note(let id, let textSource, let author, let dataDir, let json):
            let resolvedNote: String
            do {
                resolvedNote = try await resolveTextSource(textSource, inputFD: inputFD, fieldName: "note text")
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .archive(let id, let dataDir, let json):
            do {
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .delete(let id, let confirmation, let dataDir, let json):
            do {
                let context = try resolveRepositoryContext(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath
                )
                let tokenStore = DeleteConfirmTokenStore(fileURL: context.paths.deleteConfirmTokensFileURL)
                switch confirmation {
                case .none:
                    throw CLIConfirmationError(
                        "Deletion requires explicit confirmation. Run 'coding-rewind delete \(id) --prepare' to issue a 60s confirm token, then 'coding-rewind delete \(id) --confirm-token <token>' (or pass '--yes')."
                    )
                case .prepare:
                    let prepared = try tokenStore.issue(for: id, now: now())
                    if json {
                        writeStdout(try SnippetFormatter.encodePrettyJSON(prepared) + "\n")
                    } else {
                        writeStdout(SnippetFormatter.formatDeletePreparedMarkdown(prepared) + "\n")
                    }
                    return 0
                case .confirmToken(let token):
                    let consumed = try tokenStore.consume(token: token, for: id, now: now())
                    guard consumed else {
                        throw CLIConfirmationError(
                            "Invalid, expired, or mismatched confirm token for snippet '\(id)'. Run 'coding-rewind delete \(id) --prepare' to obtain a new 60s token."
                        )
                    }
                case .yes:
                    break
                }
                let repo = factory(context.paths, context.environment, context.bundledCredentialsURL)
                let result = try await repo.deleteSnippet(id: id)
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatDeletedMarkdown(result) + "\n")
                }
                return 0
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .placeList(let includeArchived, let fresh, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                let result = try await repo.listPlaces(includeArchived: includeArchived, fresh: fresh)
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatPlaceListMarkdown(result) + "\n")
                }
                return 0
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .placeAdd(let place, let dataDir, let json):
            do {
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .linkAdd(let sourceID, let kind, let targetID, let rationale, let dataDir, let json):
            do {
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .linkRemove(let sourceID, let kind, let targetID, let dataDir, let json):
            do {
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
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .tensions(let place, let windowHours, let kinds, let fresh, let dataDir, let json):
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
                    fresh: fresh,
                    now: now()
                )
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatTensionsMarkdown(result) + "\n")
                }
                return 0
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .sleep(let action, let dataDir, let json):
            do {
                let repo = try makeRepository(
                    dataDirOverride: dataDir,
                    environment: environment,
                    executablePath: executablePath,
                    factory: factory
                )
                switch action {
                case .triage(let config, apply: false):
                    let report = try await repo.triageDuplicates(config, now: now())
                    if json {
                        writeStdout(try SnippetFormatter.encodePrettyJSON(Self.withoutDataTrust(report)) + "\n")
                    } else {
                        writeStdout(SnippetFormatter.formatSleepReportMarkdown(report) + "\n")
                    }
                case .triage(let config, apply: true):
                    let result = try await repo.applyDuplicateTriage(config, now: now())
                    if json {
                        let sanitized = MemorySleepApplyResult(
                            batchID: result.batchID,
                            archivedMemoNames: result.archivedMemoNames,
                            failed: result.failed,
                            report: Self.withoutDataTrust(result.report)
                        )
                        writeStdout(try SnippetFormatter.encodePrettyJSON(sanitized) + "\n")
                    } else {
                        writeStdout(SnippetFormatter.formatSleepApplyMarkdown(result) + "\n")
                    }
                case .undo(let batchID):
                    let result = try await repo.undoDuplicateTriage(batchID: batchID, now: now())
                    if json {
                        writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                    } else {
                        writeStdout(SnippetFormatter.formatSleepUndoMarkdown(result) + "\n")
                    }
                case .batches:
                    let batches = try repo.listSleepBatches(now: now())
                    if json {
                        writeStdout(try SnippetFormatter.encodePrettyJSON(batches) + "\n")
                    } else {
                        writeStdout(SnippetFormatter.formatSleepBatchesMarkdown(batches) + "\n")
                    }
                }
                return 0
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .installPath(let targetDir, let dataDir, let json):
            do {
                let targetDirURL = try CLIPathInstaller.resolveTargetDirectory(targetDir, environment: environment)
                let resolvedDataDir: URL?
                if dataDir != nil {
                    resolvedDataDir = try resolveRepositoryContext(
                        dataDirOverride: dataDir,
                        environment: environment,
                        executablePath: executablePath
                    ).paths.dataDirectoryURL
                } else {
                    resolvedDataDir = try? resolveRepositoryContext(
                        dataDirOverride: nil,
                        environment: environment,
                        executablePath: executablePath
                    ).paths.dataDirectoryURL
                }
                let sourceBinary = resolveInstallPathSourceBinary(
                    dataDirectoryURL: resolvedDataDir,
                    executablePath: executablePath
                )
                let result = try CLIPathInstaller.install(
                    targetDir: targetDirURL,
                    sourceBinary: sourceBinary,
                    allowedDataDirURL: resolvedDataDir,
                    environment: environment
                )
                if json {
                    writeStdout(try SnippetFormatter.encodePrettyJSON(result) + "\n")
                } else {
                    writeStdout(SnippetFormatter.formatPathInstallMarkdown(result) + "\n")
                }
                return 0
            } catch {
                return emitError(error, json: json, redactedSecrets: redactedSecrets, writeStderr: writeStderr)
            }

        case .mcp(let dataDir):
            let sessionTokenBox = MCPSessionTokenBox()
            @Sendable func sessionContext() throws -> RepositoryContext {
                try resolveRepositoryContext(dataDirOverride: dataDir, environment: environment, executablePath: executablePath)
            }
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
                    let context = try dataDir != nil && SnippetRepository.queryFastPath(environment)
                        ? sessionTokenBox.directoryContext(resolve: sessionContext)
                        : sessionContext()
                    let provider = MemosCredentialProvider(
                        paths: context.paths, environment: context.environment,
                        bundledURL: context.bundledCredentialsURL,
                        executableValidator: executableValidator,
                        keychainTokenReader: keychainTokenReader
                    )
                    let baseURL = provider.baseURL
                    let key: MCPSessionTokenBox.Key?
                    let snapshots: LibrarySnapshotCache?
                    let request: MemosCredentialContext?
                    let currentNow = now()
                    if let baseURL {
                        if provider.usesKeychain {
                            let generation = KeychainTokenStore.readCredentialGeneration(
                                at: context.paths.credentialGenerationFileURL
                            ) ?? "none"
                            let keychainKey = MCPSessionTokenBox.Key(
                                normalizedBaseURL: baseURL.absoluteString,
                                credentialFingerprint: "\(provider.fingerprint):gen:\(generation)"
                            )
                            key = keychainKey
                            let fast = SnippetRepository.queryFastPath(context.environment)
                            let cached = sessionTokenBox.get(for: keychainKey, now: currentNow, allowMissing: fast)
                            snapshots = cached.snapshots
                            if let missing = cached.confirmedMissing {
                                return SnippetRepository(provider: provider.fixed(missing), snapshotCache: snapshots)
                            }
                            let lookup: KeychainTokenStore.Lookup
                            if let token = cached.token {
                                lookup = .resolved(token)
                            } else if let keychainStatusReader {
                                lookup = keychainStatusReader(context.environment)
                            } else {
                                // The legacy injected reader models a token or a definite absence.
                                lookup = keychainTokenReader(context.environment).map(KeychainTokenStore.Lookup.resolved)
                                    ?? .confirmedMissing
                            }
                            let resolved = provider.request(for: baseURL, cachedToken: cached.token, keychainResult: lookup)
                            if cached.token == nil {
                                let missing: Bool
                                if case .confirmedMissing = lookup { missing = fast } else { missing = false }
                                sessionTokenBox.recordResolution(
                                    resolved,
                                    for: keychainKey,
                                    ttl: Self.defaultKeychainCacheTTL,
                                    confirmedMissing: missing,
                                    now: currentNow
                                )
                            }
                            request = resolved
                        } else {
                            let cachedKey = MCPSessionTokenBox.Key(
                                normalizedBaseURL: baseURL.absoluteString,
                                credentialFingerprint: provider.fingerprint
                            )
                            key = cachedKey
                            let cached = sessionTokenBox.get(for: cachedKey, now: currentNow)
                            snapshots = cached.snapshots
                            let resolved = provider.request(for: baseURL, cachedToken: cached.token)
                            if cached.token == nil {
                                sessionTokenBox.recordResolution(
                                    resolved,
                                    for: cachedKey,
                                    ttl: nil,
                                    now: currentNow
                                )
                            }
                            request = resolved
                        }
                    } else {
                        key = nil
                        snapshots = sessionTokenBox.get(for: nil, now: currentNow).snapshots
                        request = nil
                    }
                    var client = MemosClient()
                    if let key, case .resolved(let token) = request?.resolution {
                        let libraryCacheURL = context.paths.libraryCacheFileURL
                        client = MemosClient(onUnauthorized: {
                            sessionTokenBox.invalidate(token, for: key)
                            try? LibraryCache(fileURL: libraryCacheURL).clear()
                        })
                    }
                    return SnippetRepository(
                        provider: provider.fixed(request), client: client, snapshotCache: snapshots
                    )
                },
                accessModeProvider: {
                    guard let context = try? sessionContext() else {
                        return .readOnly
                    }
                    return context.paths.resolveAIAccessMode(environment: context.environment)
                },
                now: now,
                onMutation: { sessionTokenBox.invalidateSnapshot() },
                redactedSecrets: redactedSecrets,
                antigravityHomeDirectory: resolveAntigravityHomeDirectory(environment: environment)
            )
            return await server.run(inputFD: inputFD, outputFD: mcpOutputFD)
        }
    }

    private static func withoutDataTrust(_ report: MemorySleepReport) -> MemorySleepReport {
        MemorySleepReport(
            generatedAt: report.generatedAt,
            olderThanHours: report.olderThanHours,
            similarityThreshold: report.similarityThreshold,
            maxClusterSize: report.maxClusterSize,
            summary: report.summary,
            clusters: report.clusters,
            dataTrust: nil,
            readOnly: report.readOnly
        )
    }

    private static func resolveTextSource(
        _ source: CLITextSource,
        inputFD: Int32,
        fieldName: String
    ) async throws -> String {
        switch source {
        case .inline(let text):
            return text
        case .stdin:
            let reader = AsyncFDReader(fd: inputFD, maxBytes: 8192)
            let readOutcome: Result<Data, any Error>
            do {
                var buffer = Data()
                loop: while true {
                    switch await reader.nextChunk() {
                    case .error(let err):
                        throw RewindError.ioError("stdin read errno=\(err)")
                    case .eof:
                        break loop
                    case .chunk(let chunk, let bytesRead):
                        if buffer.count + bytesRead > MCPServer.maxLineBytes {
                            throw CLIValidationError("Standard input exceeds maximum size of \(MCPServer.maxLineBytes) bytes.")
                        }
                        buffer.append(contentsOf: chunk[0..<bytesRead])
                    }
                }
                readOutcome = .success(buffer)
            } catch {
                readOutcome = .failure(error)
            }
            await reader.close()
            let buffer = try readOutcome.get()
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
    ) throws -> RepositoryContext {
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

    private static func isExecutableRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard stat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func resolveInstallPathSourceBinary(
        dataDirectoryURL: URL?,
        executablePath: String?
    ) -> URL? {
        if let dataDirectoryURL {
            let installed = dataDirectoryURL
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent(CLIPathInstaller.commandName, isDirectory: false)
                .standardizedFileURL
            if isExecutableRegularFile(installed) {
                return installed
            }
        }
        if let executablePath, !executablePath.isEmpty, executablePath.contains("/") {
            let candidate = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL
            if isExecutableRegularFile(candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func emitError(
        _ error: Error,
        json: Bool,
        redactedSecrets: [String],
        writeStderr: (String) -> Void
    ) -> Int32 {
        let (exitCode, envelope) = CLIErrorClassifier.classify(error, redactedSecrets: redactedSecrets)
        if json {
            writeStderr(SnippetFormatter.encodeErrorEnvelopeJSON(envelope) + "\n")
        } else {
            writeStderr("Error: \(envelope.error.message)\n")
        }
        return exitCode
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
