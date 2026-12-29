// SPDX-License-Identifier: MIT

import CodingRewindCore
import Foundation
import Testing
import TestSynchronization

@Suite("CodingRewindCLI Subprocess Suite")
struct CodingRewindCLITests {
    private func makeIsolatedDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-data", isDirectory: true)
            .appendingPathComponent("coding-rewind-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func builtExecutableURL(named binaryName: String) throws -> URL {
        for bundle in Bundle.allBundles {
            let candidate = bundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent(binaryName, isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let fallbackDebug = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/\(binaryName)", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: fallbackDebug.path) {
            return fallbackDebug
        }
        throw NSError(domain: "CodingRewindCLITests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Could not locate built executable \(binaryName)"
        ])
    }

    @Test("A staged sidecar exits after its executable is atomically upgraded")
    func sidecarUpgradeLifecycle() async throws {
        let dir = try makeIsolatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try builtExecutableURL(named: "coding-rewind-sidecar")
        let staged = dir.appendingPathComponent("bin/coding-rewind-sidecar")
        let data = dir.appendingPathComponent("Data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let binary = try Data(contentsOf: source)
        try AtomicFile.writeData(binary, to: staged, permissions: 0o755)
        // An expired request is safe to stage without invoking any host. Its
        // receipt proves the initial cycle ran after both watchers were installed.
        let store = try ConversationHandoffStore(dataDirectoryURL: data)
        let probe = try store.submit(prompt: "expired", cardIDs: [], markSynthesized: false,
                                     now: Date(timeIntervalSince1970: 1_700_000_000))
        let process = Process()
        process.executableURL = staged
        process.arguments = ["--data-dir", data.path]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = TestSignal()
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        let workerLockPath = data.appendingPathComponent("handoff/worker.lock").path
        let ready = try await waitForFiles(in: [store.directory.appendingPathComponent("receipts")],
                                           timeout: 10, process: process) {
            try store.receipt(for: probe.requestId)?.state == .expired
        }
        try #require(ready)
        #expect(FileManager.default.fileExists(atPath: workerLockPath))
        #expect(process.isRunning)
        try AtomicFile.writeData(binary, to: staged, permissions: 0o755)
        #expect(await exited.wait(timeout: 4))
        #expect(!process.isRunning)
        if !process.isRunning { #expect(process.terminationStatus == 0) }
    }

}
