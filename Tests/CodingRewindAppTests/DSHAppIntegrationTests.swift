// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Foundation
import Testing
import TestSynchronization
@testable import CodingRewindApp

private struct DSHAppUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

@Suite("DSH app capture watcher and source localization")
@MainActor
struct DSHAppIntegrationTests {
    private func makeTestDir(_ prefix: String) throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("DSHCaptureBridgeWatcher drains incoming pill captures into AppCoordinator and writes receipts")
    func watcherDrainsCaptureRequestsAndWritesReceipts() async throws {
        let root = try makeTestDir("dsh-watcher")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try StoragePaths(
            dataDirectoryURL: root.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: root.appendingPathComponent("Config", isDirectory: true)
        )
        let coord = try AppCoordinator(
            paths: paths,
            environment: [
                StoragePaths.qaEnvironmentKey: "1",
                KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
            ],
            capturer: DSHAppUnusedCapturer()
        )
        let store = try DSHCaptureBridgeStore(dataDirectoryURL: paths.dataDirectoryURL)
        var processedCount = 0
        let watcher = DSHCaptureBridgeWatcher(
            store: store,
            pollInterval: .milliseconds(30),
            handler: { request in
                await coord.captureExternalDSHRequest(request)
            },
            onProcessed: {
                processedCount += 1
            }
        )
        watcher.start()
        defer { watcher.stop() }

        let captureID = UUID().uuidString
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        try store.submit(DSHCaptureBridgeRequest(
            captureId: captureID,
            text: "Clip sent from DSH DOM selection pill",
            sessionId: "sess-pill-7",
            sessionTitle: "DSH Pill Thread",
            messages: [
                DSHSnapshotMessage(role: "user", text: "Prompt for pill test"),
                DSHSnapshotMessage(role: "assistant", text: "Clip sent from DSH DOM selection pill")
            ],
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 30_000
        ))

        try #require(try await waitForState(timeout: 1) { (try? store.receipt(for: captureID)) != nil })

        let receipt = try #require(try store.receipt(for: captureID))
        #expect(receipt.state == .queuedOffline)
        #expect(receipt.clipId != nil)
        #expect(processedCount >= 1)
        #expect(coord.cards.first?.sourcePlatform == "dsh")
        #expect(coord.cards.first?.sourceURL == "dsh-session://sess-pill-7")
        #expect(try store.pendingRequests().isEmpty)
    }

    @Test("DSH source locator strings and AppBundleID constants stay distinct from ChatGPT Desktop")
    func dshStringsAndBundleIdentifiers() {
        #expect(AppBundleID.dsh == "com.deepseek.dsh")
        #expect(AppBundleID.chatGPTDesktop == "com.openai.codex")
        #expect(AppStrings.sourceActionButton(for: .dshSession(sessionID: "s1"), in: .zhHans) == "打开原对话")
        #expect(AppStrings.sourceActionButton(for: .dshSession(sessionID: "s1"), in: .en) == "Open Chat")
        #expect(AppStrings.wakeDSHButton(in: .zhHans) == "唤醒 DSH")
        #expect(AppStrings.wakeDSHButton(in: .en) == "Wake DSH")
        #expect(L10n.menuAttentionTitle(issues: [.activeHostPlugin(.dsh)], in: .zhHans) == "需要处理：DSH 插件待安装或修复…")
        #expect(L10n.menuAttentionTitle(issues: [.activeHostPlugin(.dsh)], in: .en) == "Needs Attention: DSH Plugin…")
    }

    @Test("DSHCaptureBridgeWatcher does zero idle polling when DSH is not running while still draining via DispatchSource")
    func watcherZeroIdlePollingWhenDSHNotRunning() async throws {
        let root = try makeTestDir("dsh-watcher-idle")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try StoragePaths(
            dataDirectoryURL: root.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: root.appendingPathComponent("Config", isDirectory: true)
        )
        @MainActor final class WatcherState {
            var dshRunning = false
            var handledIDs: [String] = []
        }

        let store = try DSHCaptureBridgeStore(dataDirectoryURL: paths.dataDirectoryURL)
        let center = NotificationCenter()
        let state = WatcherState()
        let poll = ManualPoll()

        let watcher = DSHCaptureBridgeWatcher(
            store: store,
            pollInterval: .milliseconds(15),
            handler: { request in
                state.handledIDs.append(request.captureId)
                return DSHCaptureBridgeReceipt(
                    captureId: request.captureId,
                    state: .saved,
                    clipId: "clip-\(request.captureId.prefix(6))",
                    updatedAtMs: request.createdAtMs
                )
            },
            isDSHRunningProvider: { _ in state.dshRunning },
            workspaceNotificationCenter: center,
            waitForPoll: poll.wait
        )
        watcher.start()
        defer { watcher.stop() }

        // Wait for initial startup drain, then observe that NO polling ticks occur while DSH is closed.
        try #require(try await waitForState(timeout: 0.25) { watcher.drainPassCount != 0 })
        #expect(watcher.isDirectoryWatcherActive)
        #expect(!watcher.isFallbackPollingActive)
        let countAfterStartup = watcher.drainPassCount
        #expect(countAfterStartup == 1)

        #expect(poll.intervals.isEmpty)
        poll.advance()
        try await flushAppKitUpdates()
        #expect(watcher.drainPassCount == countAfterStartup)
        #expect(!watcher.isFallbackPollingActive)

        // Unrelated app launch must NOT start fallback polling.
        watcher.handleApplicationLaunch(bundleIdentifier: "com.apple.Safari")
        #expect(!watcher.isFallbackPollingActive)

        // Keep the old requests vnode alive. The parent rename must bind the new queue without a poll.
        try FileManager.default.moveItem(at: store.directory, to: root.appendingPathComponent("old"))
        _ = try DSHCaptureBridgeStore(dataDirectoryURL: paths.dataDirectoryURL)
        try #require(try await waitForState(timeout: 1) { watcher.drainPassCount > countAfterStartup })
        #expect(watcher.isDirectoryWatcherActive)

        // Even with DSH not running and zero polling, DispatchSource immediately drains a newly written request.
        let captureID = UUID().uuidString
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        try store.submit(DSHCaptureBridgeRequest(
            captureId: captureID,
            text: "Event-driven drain without polling",
            sessionId: "sess-ev-1",
            sessionTitle: "Event Driven",
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 30_000
        ))
        try #require(try await waitForState(timeout: 0.5) { (try? store.receipt(for: captureID)) != nil })
        #expect(state.handledIDs == [captureID])
        #expect((try? store.receipt(for: captureID))?.state == .saved)
        #expect(!watcher.isFallbackPollingActive)

        // Launching DSH turns on conditional fallback polling; terminating DSH stops it completely.
        state.dshRunning = true
        watcher.handleApplicationLaunch(bundleIdentifier: AppBundleID.dsh)
        #expect(watcher.isFallbackPollingActive)
        try #require(try await waitForState(timeout: 0.4) { !poll.intervals.isEmpty })
        #expect(poll.intervals == [.milliseconds(15)])
        let beforePollTicks = watcher.drainPassCount
        poll.advance()
        try #require(try await waitForState(timeout: 0.4) { watcher.drainPassCount > beforePollTicks && poll.intervals.count == 2 })
        #expect(watcher.drainPassCount > beforePollTicks)

        state.dshRunning = false
        watcher.handleApplicationTerminate(bundleIdentifier: AppBundleID.dsh, pid: 9001)
        #expect(!watcher.isFallbackPollingActive)
        try await flushAppKitUpdates()
        let countAfterTerminate = watcher.drainPassCount
        poll.advance()
        try await flushAppKitUpdates()
        #expect(poll.intervals.count == 2)
        #expect(watcher.drainPassCount == countAfterTerminate)
    }

    @Test func sidecarConsumesRequestsAfterHandoffReplacement() async throws {
        let root = try makeTestDir("sidecar-sweep")
        defer { try? FileManager.default.removeItem(at: root) }
        let candidates = Bundle.allBundles.map {
            $0.bundleURL.deletingLastPathComponent().appendingPathComponent("coding-rewind-sidecar")
        } + [URL(fileURLWithPath: ".build/debug/coding-rewind-sidecar")]
        let executable = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
        let store = try ConversationHandoffStore(dataDirectoryURL: root)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--data-dir", root.path]
        // No agentapi on PATH. A rejected receipt proves the worker dispatched before expiry.
        process.environment = ["CODING_REWIND_QA": "1", "PATH": ""]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        for pass in 0...1 {
            if pass == 1 {
                try FileManager.default.moveItem(at: store.directory, to: root.appendingPathComponent("old"))
                _ = try ConversationHandoffStore(dataDirectoryURL: root)
            }
            let request = try store.submit(prompt: "test", cardIDs: [], markSynthesized: false)
            let receipts = store.directory.appendingPathComponent("receipts")
            try #require(try await waitForFiles(in: [receipts], timeout: 8, process: process) {
                (try? store.receipt(for: request.requestId))?.state == .rejected
            })
            #expect(try ConversationSidecarWorker.acquireIfUnlocked(store: store) == nil)
        }
    }

    @Test func defaultPollingTracksDirectoryWatcherAndLiveRollback() async throws {
        let root = try makeTestDir("dsh-idle-interval")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try DSHCaptureBridgeStore(dataDirectoryURL: root)
        for enabled in [true, false] {
            let poll = ManualPoll()
            var rollback = false
            let watcher = DSHCaptureBridgeWatcher(
                store: store, handler: { request in
                    Issue.record("Unexpected request in an empty bridge")
                    return DSHCaptureBridgeReceipt(captureId: request.captureId, state: .saved,
                                                   clipId: "unused", updatedAtMs: request.createdAtMs)
                },
                isDSHRunningProvider: { _ in true }, workspaceNotificationCenter: NotificationCenter(),
                installDirectoryWatcherEnabled: enabled, usesLegacyWatchers: { rollback }, waitForPoll: poll.wait
            )
            watcher.start()
            defer { watcher.stop(); poll.advance() }
            #expect(watcher.isDirectoryWatcherActive == enabled)
            try #require(try await waitForState(timeout: 1) { poll.intervals.count == 1 })
            let expected = Duration.seconds(enabled ? 30 : 2)
            #expect(poll.intervals == [expected])
            rollback = true
            poll.advance()
            try #require(try await waitForState(timeout: 1) { poll.intervals.count == 2 })
            rollback = false
            poll.advance()
            try #require(try await waitForState(timeout: 1) { poll.intervals.count == 3 })
            #expect(poll.intervals == [expected, .seconds(2), expected])
        }
    }

    @Test("DSHCaptureBridgeWatcher fallback sweep drains requests while DSH is running even without directory watcher")
    func watcherFallbackSweepDrainsWhenDSHIsRunning() async throws {
        let root = try makeTestDir("dsh-watcher-fallback")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try StoragePaths(
            dataDirectoryURL: root.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: root.appendingPathComponent("Config", isDirectory: true)
        )
        let store = try DSHCaptureBridgeStore(dataDirectoryURL: paths.dataDirectoryURL)
        let center = NotificationCenter()

        let watcher = DSHCaptureBridgeWatcher(
            store: store,
            pollInterval: .milliseconds(20),
            handler: { request in
                DSHCaptureBridgeReceipt(
                    captureId: request.captureId,
                    state: .saved,
                    clipId: "clip-fallback",
                    updatedAtMs: request.createdAtMs
                )
            },
            isDSHRunningProvider: { _ in true },
            workspaceNotificationCenter: center,
            installDirectoryWatcherEnabled: false
        )
        watcher.start()
        defer { watcher.stop() }

        #expect(!watcher.isDirectoryWatcherActive)
        #expect(watcher.isFallbackPollingActive)

        let captureID = UUID().uuidString
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        try store.submit(DSHCaptureBridgeRequest(
            captureId: captureID,
            text: "Fallback sweep clip while DSH runs",
            sessionId: "sess-fb-1",
            sessionTitle: "Fallback",
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 30_000
        ))
        try #require(try await waitForState(timeout: 0.5) { (try? store.receipt(for: captureID)) != nil })
        #expect((try? store.receipt(for: captureID))?.state == .saved)
    }
}
