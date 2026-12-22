// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Darwin
import Foundation
import os
import Testing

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
            query: SnippetQuery(windowHours: 72, status: .active, searchText: "swift", fresh: true),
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

    // MARK: - Deliverable 6: Sidecar Event-Driven DispatchSource

    @Test("ConversationSidecar dispatches handoff request via DispatchSource immediately with non-replay semantics")
    func sidecarEventDrivenDispatchAndNonReplay() throws {
        let dir = try SnippetCLIFixtures.makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = try SnippetCLIFixtures.builtExecutableURL(named: "coding-rewind-sidecar")
        let staged = dir.appendingPathComponent("bin/coding-rewind-sidecar")
        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let fakeBinDir = dir.appendingPathComponent("fake-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)

        let expectedConvID = UUID().uuidString
        let invokeLog = dir.appendingPathComponent("invocations.log")
        let fakeAgentAPI = fakeBinDir.appendingPathComponent("agentapi")
        let script = """
        #!/usr/bin/python3
        import json, os, sys
        with open(os.environ['INVOKE_LOG'], 'a') as fh:
            fh.write(sys.argv[2] + '\\n')
        print(json.dumps({'response': {'newConversation': {'prompt': sys.argv[2], 'conversationId': '\(expectedConvID)'}}}))
        """
        try AtomicFile.writeUTF8(script + "\n", to: fakeAgentAPI, permissions: 0o755)
        try AtomicFile.writeData(try Data(contentsOf: source), to: staged, permissions: 0o755)

        let proc = Process()
        proc.executableURL = staged
        proc.arguments = ["--data-dir", dataDir.path]
        proc.environment = [
            "PATH": fakeBinDir.path + ":/usr/bin:/bin",
            "INVOKE_LOG": invokeLog.path
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning { _ = kill(proc.processIdentifier, SIGKILL) }
            proc.waitUntilExit()
        }

        // Wait until sidecar acquires worker.lock
        let readyDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("handoff/worker.lock").path),
              proc.isRunning, Date() < readyDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(proc.isRunning)

        let store = try ConversationHandoffStore(dataDirectoryURL: dataDir)
        let submitted = try store.submit(prompt: "Event-driven handoff check", cardIDs: ["rw-1"], markSynthesized: false)

        let receiptDeadline = Date().addingTimeInterval(2.5)
        var receipt: ConversationReceipt?
        while Date() < receiptDeadline {
            if let r = try store.receipt(for: submitted.requestId), r.state != .dispatching {
                receipt = r
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(receipt?.state == .succeeded)
        #expect(receipt?.conversationId == expectedConvID)
        #expect(try store.pendingRequests().isEmpty)

        // Confirm invoked exactly once (non-replay)
        let logContent = try String(contentsOf: invokeLog, encoding: .utf8)
        #expect(logContent.split(separator: "\n").count == 1)

        // Confirm atomic binary upgrade still causes prompt exit(0)
        try AtomicFile.writeData(try Data(contentsOf: source), to: staged, permissions: 0o755)
        let exitDeadline = Date().addingTimeInterval(2.0)
        while proc.isRunning && Date() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(!proc.isRunning)
        if !proc.isRunning {
            #expect(proc.terminationStatus == 0)
        }
    }
}
