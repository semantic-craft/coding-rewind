// SPDX-License-Identifier: MIT

@testable import CodingRewindCLI
import CodingRewindCore
import Darwin
import Foundation
import os
import Testing

private func cliBenchElapsedMs(_ start: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: ContinuousClock.now)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
}

private func cliBenchPercentile(_ values: [Double], _ q: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let s = values.sorted()
    return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * q)))]
}

@Suite("PerfHotpathBenchmarks - CLI/MCP")
struct PerfHotpathCLIMCPBenchmarks {
    private var enabled: Bool {
        ProcessInfo.processInfo.environment["CODING_REWIND_BENCH"] == "1"
    }

    @Test("Bench Q5/Q6: MCPServer 100-call throughput & missing keychain storm (N=1000)")
    func benchMCPServerThroughput() async throws {
        guard enabled else { return }
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/bench-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let places: [PlaceRecord] = (0..<20).map { idx in
            PlaceRecord(ref: PlaceRef(kind: .project, slug: PlaceSlug("proj-\(idx)")!), title: "Project \(idx)")
        }
        let snippets: [SnippetRecord] = (0..<1_000).map { i in
            let id = String(format: "rw-mcp-%04d", i)
            let createdAt = now.addingTimeInterval(-Double(i) * 1800)
            let role: SnippetRole? = i % 4 == 0 ? .claim : (i % 4 == 1 ? .question : nil)
            let place = places[i % places.count].ref
            var tags = ["#rewind/ready", "#source/antigravity", "#\(place.tag)"]
            if let role { tags.append("#\(role.tag)") }
            return SnippetRecord(
                id: id,
                status: .ready,
                sourcePlatform: "antigravity",
                title: "MCP Snippet \(i) Swift Concurrency",
                sessionTopic: "MCP Performance Benchmarking",
                contextSummary: "Context summary \(i) covering stdio latency and cache lookup",
                keywords: ["swift", "mcp", "perf", "kw\(i % 20)"],
                sourceTitle: "Antigravity",
                sourceURL: "conversation://conv-\(i % 50)",
                verbatimText: "Verbatim body for item \(i) discussing swift concurrency, 架构 设计, and MCP stdio throughput.",
                createdAt: createdAt,
                dataOrigin: .remote,
                tags: tags,
                links: i > 0 && i % 15 == 0 ? [SnippetLink(kind: .contradicts, targetID: String(format: "rw-mcp-%04d", i - 1))] : []
            )
        }

        let dataDir = dir.appendingPathComponent("Data", isDirectory: true)
        let paths = try StoragePaths(dataDirectoryURL: dataDir)
        let baseURL = URL(string: "https://cache.invalid")!
        let token = "mcp-bench-token"
        try paths.saveMemosURLString(baseURL.absoluteString)
        try LibraryCache(fileURL: paths.libraryCacheFileURL).save(
            snippets: snippets,
            places: places,
            baseURL: baseURL,
            token: token,
            syncedAt: now
        )

        // Build 100 MCP requests: 50 list_snippets, 30 search_snippets, 20 list_knowledge_tensions
        var requests: [(kind: String, line: String)] = []
        requests.reserveCapacity(100)
        for i in 1...100 {
            let mod = i % 10
            if mod < 5 {
                requests.append((
                    "list",
                    #"{"jsonrpc":"2.0","id":\#(i),"method":"tools/call","params":{"name":"list_snippets","arguments":{"limit":25}}}"# + "\n"
                ))
            } else if mod < 8 {
                let q = i % 2 == 0 ? "swift concurrency" : "架构 设计"
                requests.append((
                    "search",
                    #"{"jsonrpc":"2.0","id":\#(i),"method":"tools/call","params":{"name":"search_snippets","arguments":{"query":"\#(q)","limit":25}}}"# + "\n"
                ))
            } else {
                requests.append((
                    "tensions",
                    #"{"jsonrpc":"2.0","id":\#(i),"method":"tools/call","params":{"name":"list_knowledge_tensions","arguments":{}}}"# + "\n"
                ))
            }
        }

        let mcpIn = Pipe()
        let mcpOut = Pipe()
        let runTask = Task {
            await CLIRunner.run(
                arguments: ["coding-rewind", "mcp", "--data-dir", dataDir.path],
                environment: [
                    StoragePaths.qaEnvironmentKey: "1",
                    StoragePaths.memosURLEnvironmentKey: baseURL.absoluteString,
                    StoragePaths.memosTokenEnvironmentKey: token
                ],
                now: { now },
                inputFD: mcpIn.fileHandleForReading.fileDescriptor,
                mcpOutputFD: mcpOut.fileHandleForWriting.fileDescriptor
            )
        }

        final class BufferedLineReader: @unchecked Sendable {
            private let fd: Int32
            private var stash = Data()
            private var eof = false
            init(fd: Int32) { self.fd = fd }
            func nextLine() async -> Data? {
                await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        var chunk = [UInt8](repeating: 0, count: 65_536)
                        while true {
                            if let nl = self.stash.firstIndex(of: 0x0A) {
                                let end = nl + 1
                                let line = self.stash.prefix(end)
                                self.stash.removeSubrange(self.stash.startIndex..<end)
                                cont.resume(returning: Data(line))
                                return
                            }
                            if self.eof {
                                let rem = self.stash.isEmpty ? nil : self.stash
                                self.stash.removeAll(keepingCapacity: true)
                                cont.resume(returning: rem)
                                return
                            }
                            let n = Darwin.read(self.fd, &chunk, chunk.count)
                            if n > 0 {
                                self.stash.append(contentsOf: chunk[0..<n])
                            } else if n < 0 && errno == EINTR {
                                continue
                            } else {
                                self.eof = true
                            }
                        }
                    }
                }
            }
        }
        let reader = BufferedLineReader(fd: mcpOut.fileHandleForReading.fileDescriptor)

        // Warmup 1 call to hydrate 5s LibrarySnapshotCache
        let warmReq = #"{"jsonrpc":"2.0","id":0,"method":"tools/call","params":{"name":"list_snippets","arguments":{"limit":10}}}"# + "\n"
        _ = CLIRunner.writeUTF8(warmReq, to: mcpIn.fileHandleForWriting.fileDescriptor)
        _ = await reader.nextLine()

        var listMs: [Double] = []
        var searchMs: [Double] = []
        var tensionMs: [Double] = []
        var totalBytes = 0
        let totalStart = ContinuousClock.now
        for req in requests {
            let t0 = ContinuousClock.now
            _ = CLIRunner.writeUTF8(req.line, to: mcpIn.fileHandleForWriting.fileDescriptor)
            let resp = try #require(await reader.nextLine())
            let dt = cliBenchElapsedMs(t0)
            totalBytes += resp.count
            switch req.kind {
            case "list": listMs.append(dt)
            case "search": searchMs.append(dt)
            default: tensionMs.append(dt)
            }
        }
        let totalMs = cliBenchElapsedMs(totalStart)
        try? mcpIn.fileHandleForWriting.close()
        let exitCode = await runTask.value
        try? mcpOut.fileHandleForWriting.close()
        try? mcpIn.fileHandleForReading.close()
        #expect(exitCode == 0)

        print(String(
            format: "BENCH %-42s total=%8.3fms | list_p50=%.3fms p95=%.3fms | search_p50=%.3fms p95=%.3fms | tensions_p50=%.3fms p95=%.3fms | outBytes=%d",
            ("Q5_MCP_100Calls_Warm_N1000" as NSString).utf8String!,
            totalMs,
            cliBenchPercentile(listMs, 0.50), cliBenchPercentile(listMs, 0.95),
            cliBenchPercentile(searchMs, 0.50), cliBenchPercentile(searchMs, 0.95),
            cliBenchPercentile(tensionMs, 0.50), cliBenchPercentile(tensionMs, 0.95),
            totalBytes
        ))

        // Q6: Missing Keychain negative cache probe (50 calls)
        let keychainReads = OSAllocatedUnfairLock(initialState: 0)
        let q6In = Pipe()
        let q6Out = Pipe()
        let q6Frames = (1...50).map { i in
            #"{"jsonrpc":"2.0","id":\#(i),"method":"tools/call","params":{"name":"list_snippets","arguments":{"limit":10}}}"#
        }.joined(separator: "\n") + "\n"
        try q6In.fileHandleForWriting.write(contentsOf: Data(q6Frames.utf8))
        try q6In.fileHandleForWriting.close()
        let q6Start = ContinuousClock.now
        let q6Exit = await CLIRunner.run(
            arguments: ["coding-rewind", "mcp", "--data-dir", dataDir.path],
            environment: [StoragePaths.qaEnvironmentKey: "1", "PATH": "/usr/bin:/bin"],
            now: { now },
            inputFD: q6In.fileHandleForReading.fileDescriptor,
            mcpOutputFD: q6Out.fileHandleForWriting.fileDescriptor,
            keychainTokenReader: { _ in
                keychainReads.withLock { $0 += 1 }
                return nil
            }
        )
        let q6Ms = cliBenchElapsedMs(q6Start)
        try? q6Out.fileHandleForWriting.close()
        _ = q6Out.fileHandleForReading.readDataToEndOfFile()
        #expect(q6Exit == 0)
        print(String(
            format: "BENCH %-42s total=%8.3fms | keychainReads=%d (50 calls)",
            ("Q6_MCP_MissingKeychain_50Calls" as NSString).utf8String!,
            q6Ms,
            keychainReads.withLock { $0 }
        ))
    }
}
