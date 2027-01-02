// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Darwin
import Foundation
import os
import Testing
import TestSynchronization

@Suite("CLI, MCP & Sidecar Perf Regression Suite")
struct CLIMCPPerfTests {
    // MARK: - Deliverable 1: --fresh CLI Flag & MCP fresh:true Param

    @Test("CLIParser accepts --fresh on list, search, place list, and tensions and rejects --fresh=value")
    func cliParserSupportsFreshFlag() throws {
        let listFresh = try CLIParser.parse(arguments: ["coding-rewind", "list", "--fresh", "--window", "all", "--json"])
        #expect(listFresh == .list(
            query: SnippetQuery(windowHours: nil, status: .active, fresh: true),
            dataDir: nil,
            json: true
        ))

        let searchFresh = try CLIParser.parse(arguments: ["coding-rewind", "search", "swift", "--fresh"])
        #expect(searchFresh == .search(
            query: SnippetQuery(windowHours: nil, status: .active, searchText: "swift", fresh: true),
            dataDir: nil,
            json: false
        ))

        let placeFresh = try CLIParser.parse(arguments: ["coding-rewind", "place", "list", "--all", "--fresh", "--json"])
        #expect(placeFresh == .placeList(includeArchived: true, fresh: true, dataDir: nil, json: true))

        let tensionsFresh = try CLIParser.parse(arguments: ["coding-rewind", "tensions", "--fresh", "--window", "all"])
        #expect(tensionsFresh == .tensions(place: nil, windowHours: nil, kinds: nil, fresh: true, dataDir: nil, json: false))

        for bad in [
            ["coding-rewind", "list", "--fresh=true"],
            ["coding-rewind", "search", "q", "--fresh=1"],
            ["coding-rewind", "place", "list", "--fresh=yes"],
            ["coding-rewind", "tensions", "--fresh=no"]
        ] {
            #expect(throws: CLIValidationError.self, "\(bad)") {
                _ = try CLIParser.parse(arguments: bad)
            }
        }
    }

    @Test("CLI list/search/place list/tensions serve from fresh library_cache.json with 0 WAN requests and refresh on --fresh")
    func cliReadCommandsServeFromDiskSnapshotAndHonorFresh() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC
        let oldDate = now.addingTimeInterval(-10 * 24 * 3600)
        let placeRef = try #require(PlaceRef(tag: "project/perf"))
        let serverVersion = OSAllocatedUnfairLock(initialState: 1)
        let scanCount = OSAllocatedUnfairLock(initialState: 0)

        let server = try LoopbackMemosHTTPServer { req in
            if req.method == "GET", req.target.hasPrefix("/api/memos?") {
                scanCount.withLock { $0 += 1 }
                let ver = serverVersion.withLock { $0 }
                let memos: [MemoWireDTO] = [
                    MemoWireDTO(
                        name: "memos/\(placeRef.memoID)",
                        content: MemosWireFormat.formatPlaceMemo(PlaceRecord(ref: placeRef, title: "Perf \(ver)")),
                        createTime: iso(oldDate)
                    ),
                    MemoWireDTO(
                        name: "memos/rw-old-claim",
                        content: "#rewind/ready #source/claude #project/perf #role/claim\n\n> **Title:** Claim v\(ver)\n> **Source:** [Claude](https://claude.ai/chat/p1) · \(iso(oldDate))\n\nSwift snapshot cache body v\(ver)",
                        createTime: iso(oldDate)
                    )
                ]
                return (200, try! JSONEncoder().encode(["memos": memos]))
            }
            return (404, Data())
        }
        defer { server.shutdown() }

        let env = [
            StoragePaths.memosURLEnvironmentKey: server.baseURLString,
            StoragePaths.memosTokenEnvironmentKey: "cli-perf-token",
            StoragePaths.qaEnvironmentKey: "1"
        ]
        func run(_ args: [String]) async -> (Int32, String, String) {
            let out = OutputCollector()
            let err = OutputCollector()
            let code = await CLIRunner.run(
                arguments: ["coding-rewind"] + args + ["--data-dir", dir.path],
                environment: env,
                now: { now },
                writeStdout: out.append,
                writeStderr: err.append
            )
            return (code, out.value(), err.value())
        }

        // Cold list -> 1 network scan, populates library_cache.json
        let (c1, o1, e1) = await run(["list", "--window", "all", "--status", "all", "--json"])
        #expect(c1 == 0, "\(e1)")
        #expect(o1.contains("Claim v1"))
        #expect(scanCount.withLock { $0 } == 1)

        // Server updates to v2 behind the scenes
        serverVersion.withLock { $0 = 2 }

        // Separate CLI invocations without --fresh MUST hit local snapshot (0 network scans!)
        let (c2, o2, _) = await run(["list", "--window", "all", "--status", "all", "--json"])
        #expect(c2 == 0 && o2.contains("Claim v1"))
        let (c3, o3, _) = await run(["search", "snapshot", "--window", "all", "--json"])
        #expect(c3 == 0 && o3.contains("Claim v1"))
        let (c4, o4, _) = await run(["place", "list", "--json"])
        #expect(c4 == 0 && o4.contains("Perf 1"))
        let (c5, o5, _) = await run(["tensions", "--json"])
        #expect(c5 == 0 && o5.contains("unsupported_claim"))
        #expect(scanCount.withLock { $0 } == 1)

        // --fresh forces remote sync and picks up v2!
        let (c6, o6, _) = await run(["list", "--window", "all", "--status", "all", "--fresh", "--json"])
        #expect(c6 == 0 && o6.contains("Claim v2"))
        #expect(scanCount.withLock { $0 } == 2)

        // Subsequent place list without --fresh sees newly cached v2 with 0 extra scans!
        let (c7, o7, _) = await run(["place", "list", "--json"])
        #expect(c7 == 0 && o7.contains("Perf 2"))
        #expect(scanCount.withLock { $0 } == 2)
    }

    @Test("MCP tools accept fresh: true on list_snippets, search_snippets, list_places, and list_knowledge_tensions")
    func mcpFreshParamForcesRemoteSync() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let iso = MemosWireFormat.formatISO8601UTC(now)
        let scanCount = OSAllocatedUnfairLock(initialState: 0)
        let server = try LoopbackMemosHTTPServer { req in
            if req.method == "GET", req.target.hasPrefix("/api/memos?") {
                let n = scanCount.withLock { $0 += 1; return $0 }
                let memo = MemoWireDTO(
                    name: "memos/rw-mcp-fresh",
                    content: "#rewind/ready #source/macos #role/claim\n\n> **Title:** Scan \(n)\n> **Source:** [Mac](https://example.com) · \(iso)\n\nBody \(n)",
                    createTime: iso
                )
                return (200, try! JSONEncoder().encode(["memos": [memo]]))
            }
            return (404, Data())
        }
        defer { server.shutdown() }

        let frames = [
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_snippets","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_snippets","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_snippets","arguments":{"fresh":true}}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"search_snippets","arguments":{"query":"Body","fresh":true}}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_places","arguments":{"fresh":true}}}"#,
            #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"list_knowledge_tensions","arguments":{"fresh":true}}}"#
        ].joined(separator: "\n") + "\n"

        let inPipe = Pipe()
        let outPipe = Pipe()
        try inPipe.fileHandleForWriting.write(contentsOf: Data(frames.utf8))
        try inPipe.fileHandleForWriting.close()

        let exitCode = await CLIRunner.run(
            arguments: ["coding-rewind", "mcp", "--data-dir", dir.path],
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                StoragePaths.memosURLEnvironmentKey: server.baseURLString,
                StoragePaths.memosTokenEnvironmentKey: "mcp-fresh-tok"
            ],
            inputFD: inPipe.fileHandleForReading.fileDescriptor,
            mcpOutputFD: outPipe.fileHandleForWriting.fileDescriptor
        )
        try outPipe.fileHandleForWriting.close()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        #expect(exitCode == 0)
        // Call 1 (cold) = scan 1; Call 2 (cached) = 0 scans; Calls 3,4,5,6 (fresh:true) = scans 2,3,4,5.
        #expect(scanCount.withLock { $0 } == 5)
        let lines = String(decoding: outData, as: UTF8.self).split(separator: "\n")
        #expect(lines.count == 6)
        #expect(lines[1].contains("Scan 1"))
        #expect(lines[2].contains("Scan 2"))
        #expect(lines[3].contains("Scan 3"))
    }

    @Test("MCP quotes the full control range and multibyte text byte-for-byte")
    func jsonLiteralParity() throws {
        let text = String((0...31).map { Character(UnicodeScalar($0)!) }) + "\"\\/中文👩🏽‍💻\u{2028}\u{2029}"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let expected = try encoder.encode(text)
        let actual = try MCPServer.encodeJSONStringLiteral(Data(text.utf8))
        #expect(actual == expected)
        #expect(try JSONDecoder().decode(String.self, from: actual) == text)
    }

    @Test("MCP budget includes both equivalent payloads and the newline")
    func quotedPayloadBudget() async throws {
        let now = SnippetCLIFixtures.fixedNow
        let body = String(repeating: "a\"/\\\n中文🧑🏽‍💻", count: 4000)
        let records = (0..<12).map { index in
            SnippetRecord(id: "rw-\(index)", status: .ready, sourcePlatform: "web", sourceTitle: "Test",
                          verbatimText: body, createdAt: now, dataOrigin: .remote)
        }
        let backend = FakeSnippetBackend(records: records)
        let server = MCPServer(repositoryProvider: { backend }, now: { now })
        let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_snippets","arguments":{}}}"#
        let frame = try #require(await server.handleLine(Data(line.utf8)))
        #expect(frame.count + 1 < MCPServer.softResponseCapBytes)
        guard case .object(let root) = try JSONValue.decode(from: frame),
              case .object(let result) = root["result"], case .array(let content) = result["content"],
              case .object(let first) = content.first, case .string(let quoted) = first["text"],
              case .object(let structured) = result["structuredContent"] else {
            Issue.record("Missing MCP payload")
            return
        }
        #expect(structured["responseTruncated"] == .bool(true))
        #expect(try JSONValue.decode(from: Data(quoted.utf8)) == .object(structured))
    }

    @Test("MCP caches only confirmed misses for a fixed 30s and drops them on generation change or rollback")
    func missingCredentialCache() async throws {
        let key = "CODING_REWIND_NO_QUERY_FASTPATH"
        let previous = ProcessInfo.processInfo.environment[key]
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        unsetenv(key)
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".test-data/mcp-miss-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir)
        try paths.saveMemosURLString("https://missing.invalid")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let reads = OSAllocatedUnfairLock(initialState: [Int]())
        let input = Pipe(), output = Pipe()
        let frames = (1...58).map { id in
            #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"list_places","arguments":{}}}"#
        }.joined(separator: "\n") + "\n"
        try input.fileHandleForWriting.write(contentsOf: Data(frames.utf8))
        try input.fileHandleForWriting.close()
        let exit = await CLIRunner.run(
            arguments: ["coding-rewind", "mcp", "--data-dir", dir.path],
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            now: {
                // list_places consults the injected clock once per tool request.
                let index = calls.withLock { $0 += 1; return $0 }
                if index == 52 { try? KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL) }
                if index == 54 { setenv(key, "1", 1) }
                if index == 56 { unsetenv(key) }
                return Date(timeIntervalSince1970: index == 1 ? 1000 : (index <= 50 ? 1029 : 1030))
            },
            inputFD: input.fileHandleForReading.fileDescriptor, mcpOutputFD: output.fileHandleForWriting.fileDescriptor,
            keychainTokenReader: { _ in
                Issue.record("Repeated Keychain read inside credential provider")
                return nil
            },
            keychainStatusReader: { _ in
                let index = calls.withLock { $0 }
                reads.withLock { $0.append(index) }
                return index >= 56 ? .unavailable : .confirmedMissing
            }
        )
        try output.fileHandleForWriting.close()
        let responses = output.fileHandleForReading.readDataToEndOfFile().split(separator: 10)
        #expect(exit == 0)
        #expect(responses.count == 58)
        #expect(responses.allSatisfy { String(decoding: $0, as: UTF8.self).contains(#""isError":true"#) })
        #expect(reads.withLock { $0 } == [1, 51, 52, 54, 55, 56, 57, 58])
    }

    // MARK: - Deliverable 3: Safe 30s Keychain Caching + credential.gen + 401 Invalidation

    @Test("MCP caches Keychain token up to 30s TTL and invalidates immediately on credential.gen bump, 401, or TTL expiry")
    func mcpKeychainTokenCachingTTLGenAnd401Invalidation() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let keychainToken = OSAllocatedUnfairLock<String?>(initialState: "kc-tok-1")
        let keychainReads = OSAllocatedUnfairLock(initialState: 0)
        let rejectToken1 = OSAllocatedUnfairLock(initialState: false)
        let seenAuth = OSAllocatedUnfairLock<[String]>(initialState: [])

        let iso = MemosWireFormat.formatISO8601UTC(clock.withLock { $0 })
        let server = try LoopbackMemosHTTPServer { req in
            let auth = req.authorization ?? ""
            seenAuth.withLock { $0.append(auth) }
            if auth == "Bearer kc-tok-1", rejectToken1.withLock({ $0 }) {
                return (401, Data(#"{"message":"revoked"}"#.utf8))
            }
            if req.method == "GET", req.target.hasPrefix("/api/memos?") {
                let memo = MemoWireDTO(
                    name: "memos/rw-kc",
                    content: "#rewind/ready #source/macos\n\n> **Title:** \(auth)\n> **Source:** [Mac](https://example.com) · \(iso)\n\nBody",
                    createTime: iso
                )
                return (200, try! JSONEncoder().encode(["memos": [memo]]))
            }
            return (404, Data())
        }
        defer { server.shutdown() }

        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let paths = try StoragePaths(dataDirectoryURL: dataDir)
        try paths.saveMemosURLString(server.baseURLString)

        let mcpIn = Pipe()
        let mcpOut = Pipe()
        let runTask = Task {
            await CLIRunner.run(
                arguments: ["coding-rewind", "mcp", "--data-dir", dataDir.path],
                environment: ["PATH": "/usr/bin:/bin", StoragePaths.qaEnvironmentKey: "1"],
                now: { clock.withLock { $0 } },
                inputFD: mcpIn.fileHandleForReading.fileDescriptor,
                mcpOutputFD: mcpOut.fileHandleForWriting.fileDescriptor,
                keychainTokenReader: { _ in
                    keychainReads.withLock { $0 += 1 }
                    return keychainToken.withLock { $0 }
                }
            )
        }

        func readLine(from fd: Int32) async -> Data? {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buffer = Data()
                    var byte: UInt8 = 0
                    while true {
                        let count = Darwin.read(fd, &byte, 1)
                        if count == 1 {
                            buffer.append(byte)
                            if byte == 0x0A { break }
                        } else if count < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                    continuation.resume(returning: buffer.isEmpty ? nil : buffer)
                }
            }
        }

        func callList(id: Int, fresh: Bool = false) async throws -> String {
            let args = fresh ? #"{"fresh":true}"# : "{}"
            let line = #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"list_snippets","arguments":\#(args)}}"# + "\n"
            _ = CLIRunner.writeUTF8(line, to: mcpIn.fileHandleForWriting.fileDescriptor)
            let data = try #require(await readLine(from: mcpOut.fileHandleForReading.fileDescriptor))
            return String(decoding: data, as: UTF8.self)
        }

        // 1) Initial call reads Keychain once (count == 1).
        let r1 = try await callList(id: 1, fresh: true)
        #expect(r1.contains("Bearer kc-tok-1"))
        #expect(keychainReads.withLock { $0 } == 1)

        // 2) Second call +15s later MUST reuse cached Keychain token (count STILL == 1!) without sliding TTL!
        clock.withLock { $0 = $0.addingTimeInterval(15) }
        let r2 = try await callList(id: 2, fresh: true)
        #expect(r2.contains("Bearer kc-tok-1"))
        #expect(keychainReads.withLock { $0 } == 1)

        // 3) Advancing another +16s (+31s since initial fetch, only +16s since cache hit) MUST expire the
        //    fixed 30s TTL and re-read Keychain (count == 2), proving TTL is non-sliding!
        keychainToken.withLock { $0 = "kc-tok-2" }
        clock.withLock { $0 = $0.addingTimeInterval(16) }
        let r2b = try await callList(id: 20, fresh: true)
        #expect(r2b.contains("Bearer kc-tok-2"))
        #expect(keychainReads.withLock { $0 } == 2)

        // 4) Bumping credential.gen immediately invalidates cached Keychain token (count == 3) & switches account!
        keychainToken.withLock { $0 = "kc-tok-1" }
        try KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        let r3 = try await callList(id: 3)
        #expect(r3.contains("Bearer kc-tok-1"))
        #expect(keychainReads.withLock { $0 } == 3)

        // 5) Advancing clock past 30s TTL forces Keychain re-read (count == 4) and picks up external rotation!
        keychainToken.withLock { $0 = "kc-tok-2" }
        clock.withLock { $0 = $0.addingTimeInterval(31) }
        let r4 = try await callList(id: 4)
        #expect(r4.contains("Bearer kc-tok-2"))
        #expect(keychainReads.withLock { $0 } == 4)

        // 6) Rotate back to kc-tok-1 and verify HTTP 401 immediately invalidates cached Keychain token AND clears library_cache.json!
        keychainToken.withLock { $0 = "kc-tok-1" }
        try KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        let r4b = try await callList(id: 40)
        #expect(r4b.contains("Bearer kc-tok-1"))
        #expect(keychainReads.withLock { $0 } == 5)

        rejectToken1.withLock { $0 = true }
        keychainToken.withLock { $0 = "kc-tok-3" }
        let r5 = try await callList(id: 5, fresh: true)
        #expect(r5.contains("offlineFallback"))
        #expect(!FileManager.default.fileExists(atPath: paths.libraryCacheFileURL.path))
        // Next call immediately re-reads Keychain (count == 6) and succeeds with kc-tok-3!
        let r6 = try await callList(id: 6)
        #expect(r6.contains("Bearer kc-tok-3"))
        #expect(keychainReads.withLock { $0 } == 6)

        try? mcpIn.fileHandleForWriting.close()
        let exitCode = await runTask.value
        try? mcpOut.fileHandleForWriting.close()
        try? mcpIn.fileHandleForReading.close()
        #expect(exitCode == 0)
    }

    @Test("Concurrent interactive MCPServer.run sessions never starve the Swift cooperative thread pool")
    func mcpServerConcurrentInteractiveSessionsNeverStarveCooperativePool() async throws {
        // Exceed the host's active processor count so blocking Darwin.read inside async MCPServer.run
        // would deterministically deadlock every thread in the Swift cooperative pool.
        let sessionCount = max(ProcessInfo.processInfo.activeProcessorCount + 6, 12)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        func readLine(from fd: Int32) async -> Data? {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buffer = Data()
                    var byte: UInt8 = 0
                    while true {
                        let count = Darwin.read(fd, &byte, 1)
                        if count == 1 {
                            buffer.append(byte)
                            if byte == 0x0A { break }
                        } else if count < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                    continuation.resume(returning: buffer.isEmpty ? nil : buffer)
                }
            }
        }

        // Hold every connection open after the first ping. The second
        // round cannot start until every server has serviced its input pipe.
        let firstRound = DispatchGroup()
        for _ in 0..<sessionCount { firstRound.enter() }
        try await withThrowingTaskGroup(of: Int32.self) { group in
            for sessionIndex in 0..<sessionCount {
                group.addTask {
                    let backend = FakeSnippetBackend(records: [])
                    let server = MCPServer(repositoryProvider: { backend }, now: { now })
                    let inPipe = Pipe()
                    let outPipe = Pipe()
                    let serverTask = Task {
                        await server.run(
                            inputFD: inPipe.fileHandleForReading.fileDescriptor,
                            outputFD: outPipe.fileHandleForWriting.fileDescriptor
                        )
                    }

                    for round in 1...2 {
                        if round == 2 {
                            await withCheckedContinuation { continuation in
                                firstRound.notify(queue: .global()) { continuation.resume() }
                            }
                        }
                        let reqID = sessionIndex * 10 + round
                        let frame = #"{"jsonrpc":"2.0","id":\#(reqID),"method":"ping"}"# + "\n"
                        #expect(CLIRunner.writeUTF8(frame, to: inPipe.fileHandleForWriting.fileDescriptor))
                        let response = await readLine(from: outPipe.fileHandleForReading.fileDescriptor)
                        if round == 1 { firstRound.leave() }
                        let line = try #require(response)
                        let text = String(decoding: line, as: UTF8.self)
                        #expect(text.contains(#""id":\#(reqID)"#))
                    }

                    try? inPipe.fileHandleForWriting.close()
                    let code = await serverTask.value
                    try? outPipe.fileHandleForWriting.close()
                    try? inPipe.fileHandleForReading.close()
                    return code
                }
            }

            var completed = 0
            for try await code in group {
                #expect(code == 0)
                completed += 1
            }
            #expect(completed == sessionCount)
        }

        // Also verify AsyncFDReader fallback path for regular files and /dev/null.
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("requests.jsonl")
        try AtomicFile.writeUTF8(#"{"jsonrpc":"2.0","id":77,"method":"ping"}"# + "\n", to: fileURL)
        let fileIn = try FileHandle(forReadingFrom: fileURL)
        defer { try? fileIn.close() }
        let fileOut = Pipe()
        let fileServer = MCPServer(repositoryProvider: { FakeSnippetBackend(records: []) }, now: { now })
        let fileExit = await fileServer.run(
            inputFD: fileIn.fileDescriptor,
            outputFD: fileOut.fileHandleForWriting.fileDescriptor
        )
        try? fileOut.fileHandleForWriting.close()
        let fileResp = String(decoding: fileOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(fileExit == 0)
        #expect(fileResp.contains(#""id":77"#))

        let devNull = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
        defer { try? devNull.close() }
        let nullOut = Pipe()
        let nullExit = await fileServer.run(
            inputFD: devNull.fileDescriptor,
            outputFD: nullOut.fileHandleForWriting.fileDescriptor
        )
        try? nullOut.fileHandleForWriting.close()
        #expect(nullExit == 0)
        #expect(nullOut.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    // MARK: - Deliverable 6: Sidecar Event-Driven DispatchSource

    @Test("ConversationSidecar dispatches handoff request via DispatchSource immediately with non-replay semantics")
    func sidecarEventDrivenDispatchAndNonReplay() async throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = try SnippetCLIFixtures.builtExecutableURL(named: "coding-rewind-sidecar")
        let staged = dir.appendingPathComponent("bin/coding-rewind-sidecar")
        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let fakeBinDir = dir.appendingPathComponent("fake-bin", isDirectory: true)
        let stderrLog = dir.appendingPathComponent("sidecar.stderr.log")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stderrLog.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrLog)
        defer { try? stderrHandle.close() }

        let expectedConvID = UUID().uuidString
        let invokeLog = dir.appendingPathComponent("invocations.log")
        let fakeAgentAPI = fakeBinDir.appendingPathComponent("agentapi")
        // Use /bin/sh rather than /usr/bin/python3 to avoid multi-second cold xcrun/Python startup on CI
        // while preserving exact argv logging and structured JSON response verification.
        let script = """
        #!/bin/sh
        printf '%s\\n' "$2" >> "$INVOKE_LOG"
        printf '{"response":{"newConversation":{"conversationId":"\(expectedConvID)"}}}\\n'
        """
        try AtomicFile.writeUTF8(script + "\n", to: fakeAgentAPI, permissions: 0o755)
        try AtomicFile.writeData(try Data(contentsOf: source), to: staged, permissions: 0o755)

        let store = try ConversationHandoffStore(dataDirectoryURL: dataDir)
        let proc = Process()
        proc.executableURL = staged
        proc.arguments = ["--data-dir", dataDir.path]
        proc.environment = [
            "PATH": fakeBinDir.path + ":/usr/bin:/bin",
            "INVOKE_LOG": invokeLog.path
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrHandle
        let exited = TestSignal()
        proc.terminationHandler = { _ in exited.signal() }
        try proc.run()
        defer {
            if proc.isRunning { _ = kill(proc.processIdentifier, SIGKILL) }
            proc.waitUntilExit()
        }

        // Wait until sidecar acquires worker.lock (generous budget for cold Mach-O launch on CI).
        let workerLockPath = dataDir.appendingPathComponent("handoff/worker.lock").path
        let ready = try await waitForFiles(in: [store.directory], timeout: 10, process: proc) {
            FileManager.default.fileExists(atPath: workerLockPath)
        }
        #expect(ready)
        let startupStderr = (try? String(contentsOf: stderrLog, encoding: .utf8)) ?? ""
        #expect(proc.isRunning, "sidecar exited early: \(startupStderr)")
        #expect(FileManager.default.fileExists(atPath: workerLockPath), "sidecar did not create worker.lock within 10s: \(startupStderr)")

        func awaitTerminalReceipt(for requestId: UUID, timeout: TimeInterval) async throws -> (terminal: ConversationReceipt?, lastSeen: ConversationReceipt?) {
            let requests = store.directory.appendingPathComponent("requests")
            let receipts = store.directory.appendingPathComponent("receipts")
            var lastSeen: ConversationReceipt?
            let completed = try await waitForFiles(in: [receipts, requests], timeout: timeout, process: proc) {
                lastSeen = try store.receipt(for: requestId)
                guard let receipt = lastSeen, receipt.state != .dispatching else { return false }
                // Wait for the worker itself to remove the request. Calling
                // pendingRequests() earlier could remove it on the worker's behalf.
                return !FileManager.default.fileExists(atPath: requests.appendingPathComponent(requestId.uuidString + ".json").path)
            }
            return (completed ? lastSeen : nil, lastSeen)
        }

        // Request 1: submitted immediately after worker.lock (proves zero startup race).
        // Timeout 3.5s is strictly below the 5.0s fallback sweep timer so dispatch must be immediate/event-driven.
        let submitted1 = try store.submit(prompt: "Event-driven handoff check 1", cardIDs: ["rw-1"], markSynthesized: false)
        let (receipt1, lastSeen1) = try await awaitTerminalReceipt(for: submitted1.requestId, timeout: 3.5)
        let stderr1 = (try? String(contentsOf: stderrLog, encoding: .utf8)) ?? ""
        #expect(receipt1?.state == .succeeded, "lastSeen=\(String(describing: lastSeen1?.state)), running=\(proc.isRunning), stderr=\(stderr1)")
        #expect(receipt1?.conversationId == expectedConvID)
        #expect(try store.pendingRequests().isEmpty)

        // Request 2: submitted after clearing current while sidecar is idle (proves DispatchSource wakeup
        // strictly under the 5.0s sweep interval and non-replay of Request 1).
        try store.clearCurrent(requestId: submitted1.requestId)
        let submitted2 = try store.submit(prompt: "Event-driven handoff check 2", cardIDs: ["rw-2"], markSynthesized: false)
        let (receipt2, lastSeen2) = try await awaitTerminalReceipt(for: submitted2.requestId, timeout: 3.5)
        let stderr2 = (try? String(contentsOf: stderrLog, encoding: .utf8)) ?? ""
        #expect(receipt2?.state == .succeeded, "lastSeen=\(String(describing: lastSeen2?.state)), running=\(proc.isRunning), stderr=\(stderr2)")
        #expect(receipt2?.conversationId == expectedConvID)
        #expect(try store.pendingRequests().isEmpty)

        // Confirm each request was invoked exactly once (strict non-replay).
        let logContent = try String(contentsOf: invokeLog, encoding: .utf8)
        #expect(logContent.split(separator: "\n").map(String.init) == [
            "Event-driven handoff check 1",
            "Event-driven handoff check 2"
        ])

        // Confirm atomic binary upgrade causes prompt exit(0) via upgradeWatcher (< 5.0s sweep timer).
        try AtomicFile.writeData(try Data(contentsOf: source), to: staged, permissions: 0o755)
        #expect(await exited.wait(timeout: 3.5))
        #expect(!proc.isRunning)
        if !proc.isRunning {
            #expect(proc.terminationStatus == 0)
        }
    }
}
