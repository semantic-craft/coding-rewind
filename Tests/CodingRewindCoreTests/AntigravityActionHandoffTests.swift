// SPDX-License-Identifier: MIT

import CodingRewindCore
import Darwin
import Foundation
import os
import Testing

private struct ActionTestSelectionCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

@Suite("Antigravity action handoff, pane staging, and AppCoordinator jump/insert")
struct AntigravityActionHandoffTests {
    private func makeTestDir(_ prefix: String) throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".test-data/\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("AntigravityActionRequest.normalizedFingerprint collapses whitespace, trims, and prefixes 120 chars")
    func normalizedFingerprintBehavior() {
        let raw = "  alpha\n\tbeta   gamma\r\ndelta  "
        #expect(AntigravityActionRequest.normalizedFingerprint(raw) == "alpha beta gamma delta")

        let longPrefix = String(repeating: "x", count: 118)
        let longText = "  \(longPrefix)  tail words beyond limit  "
        let fp = AntigravityActionRequest.normalizedFingerprint(longText)
        #expect(fp == longPrefix + " t")
        #expect(fp.count == 120)

        let boundarySpace = String(repeating: "a", count: 119) + "   bbb"
        #expect(AntigravityActionRequest.normalizedFingerprint(boundarySpace) == String(repeating: "a", count: 119))
    }

    @Test("AntigravityActionStore & AntigravityActionClient handle round-trip, expiry, timeout, and private file security")
    func actionStoreAndClientLifecycle() async throws {
        let root = try makeTestDir("ag-action-queue")
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("Data", isDirectory: true)
        let store = try AntigravityActionStore(dataDirectoryURL: dataDir)

        var dirInfo = stat()
        #expect(lstat(store.directory.path, &dirInfo) == 0)
        #expect((dirInfo.st_mode & 0o077) == 0)
        #expect(lstat(store.requestsDirectory.path, &dirInfo) == 0)
        #expect((dirInfo.st_mode & 0o077) == 0)
        #expect(lstat(store.receiptsDirectory.path, &dirInfo) == 0)
        #expect((dirInfo.st_mode & 0o077) == 0)

        let client = AntigravityActionClient(dataDirectoryURL: dataDir)
        let req = AntigravityActionRequest.jumpToSnippet(
            sessionId: "sess-ag-100",
            fingerprint: "line one   line two",
            stepIndex: 4,
            turnIndex: 2,
            lifetime: 5
        )
        let responder = Task.detached {
            for _ in 0..<50 {
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: store.requestsDirectory,
                    includingPropertiesForKeys: nil
                )) ?? []
                if let fileURL = files.first(where: { $0.pathExtension == "json" }),
                   let data = try? Data(contentsOf: fileURL),
                   let decoded = try? JSONDecoder().decode(AntigravityActionRequest.self, from: data) {
                    var reqInfo = stat()
                    #expect(lstat(fileURL.path, &reqInfo) == 0)
                    #expect((reqInfo.st_mode & 0o077) == 0)
                    #expect(decoded.version == 1)
                    #expect(decoded.action == .jumpToSnippet)
                    #expect(decoded.sessionId == "sess-ag-100")
                    #expect(decoded.fingerprint == "line one line two")
                    #expect(decoded.stepIndex == 4)
                    #expect(decoded.turnIndex == 2)
                    try? store.saveReceipt(AntigravityActionReceipt(
                        requestId: decoded.requestId,
                        state: .succeeded,
                        strategy: "fingerprint",
                        updatedAtMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
                    ))
                    return
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        let result = await client.perform(req, timeout: 2.0, pollInterval: .milliseconds(20))
        await responder.value
        #expect(result == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: store.requestURL(for: req.requestId).path))

        let timeoutReq = AntigravityActionRequest.jumpToSnippet(
            sessionId: "sess-ag-timeout",
            fingerprint: "missing sidecar",
            lifetime: 5
        )
        let timedOut = await client.perform(timeoutReq, timeout: 0.12, pollInterval: .milliseconds(20))
        #expect(timedOut == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: store.requestURL(for: timeoutReq.requestId).path))

        let now = Date()
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let staleReq = AntigravityActionRequest(
            action: .insertQuote,
            text: "expired quote",
            createdAtMs: nowMs - 10_000,
            expiresAtMs: nowMs - 1_000
        )
        try store.submit(staleReq)
        try store.cleanupExpiredRequests(now: now)
        #expect(!FileManager.default.fileExists(atPath: store.requestURL(for: staleReq.requestId).path))
        let expiredReceipt = try #require(try store.receipt(for: staleReq.requestId))
        #expect(expiredReceipt.state == .expired)

        let directExpired = await client.perform(staleReq, timeout: 0.5, pollInterval: .milliseconds(20))
        #expect(directExpired == .expired)

        let symlinkRoot = root.appendingPathComponent("SymlinkData", isDirectory: true)
        let realTarget = root.appendingPathComponent("RealTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: realTarget)
        #expect(throws: RewindError.self) {
            _ = try AntigravityActionStore(dataDirectoryURL: symlinkRoot)
        }
        let symlinkClient = AntigravityActionClient(dataDirectoryURL: symlinkRoot)
        #expect(await symlinkClient.perform(req, timeout: 0.1) == .unavailable)
    }

    @Test("AppCoordinator.openSource and insertIntoAntigravity handle succeeded actions and graceful clipboard fallback")
    @MainActor
    func coordinatorJumpAndInsertWithFallback() async throws {
        let root = try makeTestDir("ag-coordinator")
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try StoragePaths(
            dataDirectoryURL: root.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: root.appendingPathComponent("Config", isDirectory: true),
            dshHomeDirectoryURL: root.appendingPathComponent("DSHHome", isDirectory: true)
        )

        let runnerState = OSAllocatedUnfairLock<(state: AntigravityActionReceipt.State, activateResult: Bool, requests: [AntigravityActionRequest])>(
            initialState: (.succeeded, true, [])
        )
        var activatedHosts: [ConversationHost] = []
        var wokenHosts: [ConversationHost] = []
        var copiedTexts: [String] = []

        let coord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: ActionTestSelectionCapturer(),
            language: .en,
            antigravityActionRunner: { request in
                runnerState.withLock { s in
                    s.requests.append(request)
                    return s.state
                }
            }
        )
        coord.onActivateHostApp = { host in
            activatedHosts.append(host)
            return runnerState.withLock { $0.activateResult }
        }
        coord.onWakeHost = { wokenHosts.append($0) }
        coord.onCopyText = { copiedTexts.append($0) }

        let sessionID = "6eb720d3-188b-4783-a0c6-9592c554f3fc"
        let card = RewindCard(
            id: "rw-ag-1",
            rawContent: "#rewind/ready #source/antigravity\n\n> **Source:** [Antigravity](conversation://\(sessionID))\n\nFirst   line\nSecond line",
            status: .ready,
            sourcePlatform: "antigravity",
            title: "Concurrency Rule",
            sourceTitle: "Antigravity",
            sourceURL: "conversation://\(sessionID)",
            verbatimText: "First   line\nSecond line",
            createdAt: Date()
        )

        #expect(await coord.openSource(for: card))
        let sentJump = try #require(runnerState.withLock { $0.requests.last })
        #expect(sentJump.action == .jumpToSnippet)
        #expect(sentJump.sessionId == sessionID)
        #expect(sentJump.fingerprint == "First line Second line")
        #expect(activatedHosts == [.antigravity])
        #expect(wokenHosts.isEmpty)
        #expect(copiedTexts.isEmpty)
        #expect(coord.bannerMessage == L10n.banner(.jumpedToAntigravityConversation, in: .en))
        #expect(!coord.isErrorBanner)

        runnerState.withLock { $0.activateResult = false }
        #expect(await coord.openSource(for: card))
        #expect(wokenHosts == [.antigravity])

        for fallbackState in [AntigravityActionReceipt.State.unavailable, .failed, .expired] {
            copiedTexts.removeAll()
            activatedHosts.removeAll()
            wokenHosts.removeAll()
            runnerState.withLock { $0.state = fallbackState }

            #expect(await coord.openSource(for: card))
            #expect(copiedTexts == [sessionID])
            #expect(activatedHosts.isEmpty)
            #expect(wokenHosts.isEmpty)
            #expect(coord.bannerMessage == L10n.banner(.copiedSessionID(sessionID), in: .en))
            #expect(!coord.isErrorBanner)
        }

        #expect(await coord.insertIntoAntigravity(cards: []) == false)
        #expect(coord.isErrorBanner)

        activatedHosts.removeAll()
        copiedTexts.removeAll()
        runnerState.withLock {
            $0.activateResult = true
            $0.state = .succeeded
        }

        #expect(await coord.insertIntoAntigravity(cards: [card]))
        let sentInsert = try #require(runnerState.withLock { $0.requests.last })
        #expect(sentInsert.action == .insertQuote)
        #expect(sentInsert.text?.contains("> First   line\n> Second line") == true)
        #expect(sentInsert.text?.contains("conversation://\(sessionID)") == true)
        #expect(activatedHosts == [.antigravity])
        #expect(copiedTexts.isEmpty)
        #expect(coord.bannerMessage == L10n.banner(.insertedIntoAntigravityInput(count: 1), in: .en))
        #expect(!coord.isErrorBanner)

        activatedHosts.removeAll()
        copiedTexts.removeAll()
        runnerState.withLock { $0.state = .unavailable }
        #expect(await coord.insertIntoAntigravity(cards: [card]) == false)
        #expect(activatedHosts.isEmpty)
        #expect(copiedTexts == [sentInsert.text!])
        #expect(coord.bannerMessage == L10n.banner(.copiedAntigravityQuoteFallback, in: .en))
        #expect(!coord.isErrorBanner)
    }

    @Test("AntigravityIntegration.installOrRepair stages antigravity-pane, writes sidecars/pane/sidecar.json, enables config.json, and validates repairReasons")
    func paneStagingAndSidecarConfig() throws {
        let root = try makeTestDir("ag-pane-install")
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("Data", isDirectory: true)
        let configDir = root.appendingPathComponent("Config", isDirectory: true)
        let fakeCLI = root.appendingPathComponent("coding-rewind")
        let fakeSidecar = root.appendingPathComponent("coding-rewind-sidecar")
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeCLI, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeSidecar, permissions: 0o755)

        let sourcePane = root.appendingPathComponent("source-pane", isDirectory: true)
        try FileManager.default.createDirectory(at: sourcePane.appendingPathComponent("lib", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourcePane.appendingPathComponent("test", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourcePane.appendingPathComponent("node_modules/pkg", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourcePane.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try AtomicFile.writeUTF8("export default {};\n", to: sourcePane.appendingPathComponent("main.mjs"), permissions: 0o644)
        try AtomicFile.writeUTF8("export const ok = true;\n", to: sourcePane.appendingPathComponent("lib/helper.mjs"), permissions: 0o644)
        try AtomicFile.writeUTF8("throw new Error('test excluded');\n", to: sourcePane.appendingPathComponent("test/pane.test.mjs"), permissions: 0o644)
        try AtomicFile.writeUTF8("ignored", to: sourcePane.appendingPathComponent("node_modules/pkg/index.js"), permissions: 0o644)
        try AtomicFile.writeUTF8("ignored", to: sourcePane.appendingPathComponent(".git/HEAD"), permissions: 0o644)

        let buildDisallowedData = root.appendingPathComponent(".build/BadData", isDirectory: true)
        #expect(throws: RewindError.self) {
            try AntigravityIntegration.stagePaneDirectory(sourcePaneDirectoryURL: sourcePane, in: buildDisallowedData)
        }

        let pluginDir = try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: dataDir,
            configDirectoryURL: configDir,
            sourceCLIBinaryURL: fakeCLI,
            sourceSidecarBinaryURL: fakeSidecar,
            sourcePaneDirectoryURL: sourcePane,
            language: .en
        )

        let stagedPane = AntigravityIntegration.stablePaneDirectoryURL(in: dataDir)
        #expect(FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("main.mjs").path))
        #expect(FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("lib/helper.mjs").path))
        #expect(!FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("test").path))
        #expect(!FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("node_modules").path))
        #expect(!FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent(".git").path))

        let paneSidecarURL = pluginDir.appendingPathComponent("sidecars/pane/sidecar.json")
        let paneSidecar = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: paneSidecarURL)) as? [String: Any]
        )
        #expect(paneSidecar["command"] as? String == "node")
        #expect(paneSidecar["args"] as? [String] == [
            stagedPane.appendingPathComponent("main.mjs").path,
            "--data-dir",
            dataDir.path,
            "--cli-bin",
            AntigravityIntegration.stableCLIBinaryURL(in: dataDir).path
        ])
        #expect(paneSidecar["restart_policy"] as? String == "always")
        #expect(paneSidecar["display_name"] as? String == "Coding Rewind")
        #expect(paneSidecar["has_web_ui"] as? Bool == true)
        let perms = try #require(paneSidecar["agent_permissions"] as? [String: Any])
        #expect(perms["allows_user_interactions"] as? Bool == false)
        let uiConfig = try #require(paneSidecar["ui_config"] as? [String: Any])
        #expect(uiConfig["display_name"] as? String == "Coding Rewind")
        let views = try #require(uiConfig["views"] as? [[String: Any]])
        #expect(views.count == 1)
        #expect(views[0]["path"] as? String == "/")
        #expect(views[0]["entrypoint"] as? String == "SIDECAR_UI_ENTRYPOINT_AUX_PANE")
        #expect(views[0]["title"] as? String == "Coding Rewind")

        let configURL = configDir.appendingPathComponent("config.json")
        let configObj = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        )
        let sidecars = try #require(configObj["sidecars"] as? [String: Any])
        #expect((sidecars["coding-rewind/launcher"] as? [String: Bool]) == ["enabled": true])
        #expect((sidecars["coding-rewind/pane"] as? [String: Bool]) == ["enabled": true])

        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir).isEmpty)

        var disabledConfig = configObj
        var disabledSidecars = sidecars
        disabledSidecars["coding-rewind/pane"] = ["enabled": false]
        disabledConfig["sidecars"] = disabledSidecars
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: disabledConfig), to: configURL)
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir) == [.sidecarPaneDisabled])

        try FileManager.default.removeItem(at: paneSidecarURL)
        #expect(Set(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir)) == [.invalidPaneSidecarConfig, .sidecarPaneDisabled])

        try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: dataDir,
            configDirectoryURL: configDir,
            language: .en
        )
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir).isEmpty)

        try FileManager.default.removeItem(at: sourcePane.appendingPathComponent("lib/helper.mjs"))
        try AtomicFile.writeUTF8("export const v2 = true;\n", to: sourcePane.appendingPathComponent("lib/v2.mjs"), permissions: 0o644)
        try AntigravityIntegration.refreshPaneDirectoryIfInstalled(
            sourcePaneDirectoryURL: sourcePane,
            in: dataDir,
            configDirectoryURL: configDir
        )
        #expect(!FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("lib/helper.mjs").path))
        #expect(FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("lib/v2.mjs").path))
    }
}
