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
        let expectedCommand = AntigravityIntegration.resolveNodeRuntime()?.executableURL.path ?? "node"
        #expect(paneSidecar["command"] as? String == expectedCommand)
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

    @Test("AntigravityCaptureContext extracts step_index, turnIndex, and role while rejecting booleans, floats, and negative values")
    @MainActor
    func antigravityCaptureExtractsAndPropagatesMessageAnchor() async throws {
        let root = try makeTestDir("ag-capture-anchor")
        defer { try? FileManager.default.removeItem(at: root) }

        let conversationUUID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let webAreaURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(conversationUUID)"))
        let conversationID = try #require(AntigravityConversationID(webAreaURL: webAreaURL))
        let transcriptURL = root
            .appendingPathComponent(".gemini/antigravity/brain/\(conversationUUID)/.system_generated/logs/transcript.jsonl")
        let jsonLines = [
            #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":0,"content":"Round zero user prompt"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Round zero assistant reply"}"#,
            #"{"type":"USER_INPUT","source":"USER","step_index":true,"content":"Boolean step index user turn"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":-4,"content":"Negative step index reply"}"#,
            #"{"type":"USER_INPUT","source":"USER","step_index":3.5,"content":"Float step index user turn"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":12,"content":"Exact target excerpt with `code` and   spaces"}"#
        ]
        try AtomicFile.writeUTF8(jsonLines.joined(separator: "\n") + "\n", to: transcriptURL)

        let parsedMessages = try AntigravityCaptureContext.readMessages(from: transcriptURL)
        #expect(parsedMessages.count == 6)
        #expect(parsedMessages[0].stepIndex == 0)
        #expect(parsedMessages[1].stepIndex == 1)
        #expect(parsedMessages[2].stepIndex == nil)
        #expect(parsedMessages[3].stepIndex == nil)
        #expect(parsedMessages[4].stepIndex == nil)
        #expect(parsedMessages[5].stepIndex == 12)

        let resolver = AntigravityCaptureContext(homeDirectory: root)
        let assistantContext = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Exact target excerpt with `code` and   spaces",
                sessionTitle: "Anchor Chat"
            )
        )
        #expect(assistantContext.messageAnchor == MessageAnchor(stepIndex: 12, turnIndex: 2, role: .assistant))

        let userContext = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Round zero user prompt",
                sessionTitle: "Anchor Chat"
            )
        )
        #expect(userContext.messageAnchor == MessageAnchor(stepIndex: 0, turnIndex: 0, role: .user))

        let negativeStepContext = try #require(
            await resolver.resolve(
                conversationID: conversationID,
                selectedText: "Negative step index reply",
                sessionTitle: "Anchor Chat"
            )
        )
        #expect(negativeStepContext.messageAnchor == MessageAnchor(stepIndex: nil, turnIndex: 1, role: .assistant))

        let paths = try StoragePaths(
            dataDirectoryURL: root.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: root.appendingPathComponent("Config", isDirectory: true)
        )
        let exactBody = "Exact target excerpt with `code` and   spaces"
        struct FixedSelectionCapturer: SelectionCapturing {
            let selection: CapturedSelection
            func captureFrontmostSelection() async throws -> CapturedSelection { selection }
        }
        let selection = CapturedSelection(
            text: exactBody,
            bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity",
            windowTitle: "Anchor Chat",
            antigravityConversationID: conversationID
        )
        let recordedRequests = OSAllocatedUnfairLock<[AntigravityActionRequest]>(initialState: [])
        let coord = try AppCoordinator(
            paths: paths,
            environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: FixedSelectionCapturer(selection: selection),
            antigravityContext: resolver,
            language: .en,
            antigravityActionRunner: { req in
                recordedRequests.withLock { $0.append(req) }
                return .succeeded
            }
        )
        _ = await coord.captureSelection()

        let entry = try #require(coord.outbox.loadEntries().first)
        #expect(entry.memoContent.contains("<!-- rewind-anchor:step=12;turn=2;role=assistant -->"))
        #expect(entry.memoContent.hasSuffix("\n\n\(exactBody)"))
        let card = try #require(coord.cards.first)
        #expect(card.sourceURL == "conversation://\(conversationUUID)")
        #expect(card.verbatimText == exactBody)
        #expect(card.messageAnchor == MessageAnchor(stepIndex: 12, turnIndex: 2, role: .assistant))

        #expect(await coord.openSource(for: card))
        let jumpReq = try #require(recordedRequests.withLock { $0.last })
        #expect(jumpReq.action == .jumpToSnippet)
        #expect(jumpReq.sessionId == conversationUUID)
        #expect(jumpReq.stepIndex == 12)
        #expect(jumpReq.turnIndex == 2)
        #expect(jumpReq.role == "assistant")
        #expect(jumpReq.fingerprint == "Exact target excerpt with `code` and spaces")
    }

    @Test("MemosWireFormat and ContextCommentWireFormat round-trip messageAnchor, preserve verbatim bytes, and remain backward-compatible")
    func wireFormatAnchorRoundTripAndBackwardCompatibility() throws {
        let now = Date(timeIntervalSince1970: 1_763_300_000)
        let fullAnchor = MessageAnchor(stepIndex: 12, turnIndex: 3, role: .assistant)
        let marker = try #require(MemosWireFormat.formatAnchorMarker(fullAnchor))
        #expect(marker == "<!-- rewind-anchor:step=12;turn=3;role=assistant -->")

        #expect(MemosWireFormat.formatAnchorMarker(MessageAnchor()) == nil)
        #expect(MemosWireFormat.formatAnchorMarker(MessageAnchor(stepIndex: 0, turnIndex: nil, role: .user)) == "<!-- rewind-anchor:step=0;role=user -->")
        #expect(MessageAnchor(stepIndex: -5, turnIndex: -1, role: nil).isEmpty)

        let parsedValid = MemosWireFormat.parseAnchorMarker(from: "[Title](conversation://abc) · 2026-11-16T00:00:00Z \(marker)")
        #expect(parsedValid.cleaned == "[Title](conversation://abc) · 2026-11-16T00:00:00Z")
        #expect(parsedValid.anchor == fullAnchor)

        for malformed in [
            "prefix <!-- rewind-anchor: -->",
            "prefix <!-- rewind-anchor:step=-1;turn=2;role=assistant -->",
            "prefix <!-- rewind-anchor:step=12;turn=abc -->",
            "prefix <!-- rewind-anchor:step=+2 -->",
            "prefix <!-- rewind-anchor:role=system -->",
            "prefix <!-- rewind-anchor:step=1;step=2 -->",
            "prefix <!-- rewind-anchor:step=1;extra=9 -->"
        ] {
            let parsedBad = MemosWireFormat.parseAnchorMarker(from: malformed)
            #expect(parsedBad.cleaned == "prefix")
            #expect(parsedBad.anchor == nil)
        }

        let verbatim = "\r\n  > quoted line with $x^2$ and `inline`\r\n\r\n```swift\nlet keep = 42  \n```\n"
        let sessionURL = "conversation://6eb720d3-188b-4783-a0c6-9592c554f3fc"
        let rawMemo = try MemosWireFormat.formatRawMemoContent(
            verbatimText: verbatim,
            sourcePlatform: "antigravity",
            sourceTitle: "Anchor Session",
            sourceURL: sessionURL,
            capturedAt: now,
            hasContext: true,
            messageAnchor: fullAnchor
        )
        let sourceHeaderLine = try #require(rawMemo.split(separator: "\n").first { $0.hasPrefix("> **Source:**") })
        let sourceValue = String(sourceHeaderLine.dropFirst("> **Source:** ".count))
        let sourceMeta = MemosWireFormat.parseSourceLineMetadata(sourceValue)
        #expect(sourceMeta.title == "Anchor Session")
        #expect(sourceMeta.url == sessionURL)
        #expect(sourceMeta.anchor == fullAnchor)
        let compatSource = MemosWireFormat.parseSourceLine(sourceValue)
        #expect(compatSource.title == "Anchor Session")
        #expect(compatSource.url == sessionURL)

        let card = try #require(MemosWireFormat.parseMemo(id: "rw-anchor-1", rawContent: rawMemo, createdAt: now, now: now))
        #expect(card.sourceURL == sessionURL)
        #expect(card.messageAnchor == fullAnchor)
        #expect(Data(card.verbatimText.utf8) == Data(verbatim.utf8))

        let updatedRaw = MemosWireFormat.updatingSnippetMetadata(
            rawContent: rawMemo,
            title: "Edited Title",
            contextSummary: "Edited summary",
            addTags: ["project/demo"]
        )
        let updatedRecord = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: "rw-anchor-1",
                rawContent: updatedRaw,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(updatedRecord.title == "Edited Title")
        #expect(updatedRecord.sourceURL == sessionURL)
        #expect(updatedRecord.messageAnchor == fullAnchor)
        #expect(Data(updatedRecord.verbatimText.utf8) == Data(verbatim.utf8))

        let archivedRaw = MemosWireFormat.replacingWithSynthesizedTag(updatedRaw)
        let archivedRecord = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: "rw-anchor-1",
                rawContent: archivedRaw,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(archivedRecord.status == .synthesized)
        #expect(archivedRecord.messageAnchor == fullAnchor)
        #expect(Data(archivedRecord.verbatimText.utf8) == Data(verbatim.utf8))

        let fallbackAnchor = MessageAnchor(stepIndex: 9, turnIndex: 4, role: .user)
        let contextWithAnchor = CaptureContext(
            sessionTitle: "Anchor Session",
            sessionID: "6eb720d3-188b-4783-a0c6-9592c554f3fc",
            prompt: "Line 1\nStep Index: 999\nTurn Index: 888\nMessage Role: assistant\nLine 2",
            recentTurns: [ConversationTurn(role: "User", text: "Hello")],
            messageAnchor: fallbackAnchor
        )
        let commentWire = MemosWireFormat.formatContextComment(contextWithAnchor)
        #expect(commentWire.contains("Step Index: 9\nTurn Index: 4\nMessage Role: user\nPrompt: Line 1"))
        let reparsedContext = try #require(MemosWireFormat.parseContextComment(commentWire))
        #expect(reparsedContext == contextWithAnchor)
        #expect(reparsedContext.messageAnchor == fallbackAnchor)

        let rawWithoutSourceAnchor = try MemosWireFormat.formatRawMemoContent(
            verbatimText: "Plain body",
            sourcePlatform: "antigravity",
            sourceTitle: "Legacy Clip",
            sourceURL: sessionURL,
            capturedAt: now,
            hasContext: true
        )
        let baseNoAnchor = try #require(
            MemosWireFormat.parseSnippetRecord(
                id: "rw-legacy-1",
                rawContent: rawWithoutSourceAnchor,
                createdAt: now,
                dataOrigin: .remote
            )
        )
        #expect(baseNoAnchor.messageAnchor == nil)
        let attached = baseNoAnchor.withAttachments(conversationContext: reparsedContext, notes: [])
        #expect(attached.messageAnchor == fallbackAnchor)
        let sourceWins = updatedRecord.withAttachments(conversationContext: reparsedContext, notes: [])
        #expect(sourceWins.messageAnchor == fullAnchor)

        let legacyContextJSON = #"{"sessionTitle":"Old","prompt":"Question","recentTurns":[]}"#
        let decodedLegacyCtx = try JSONDecoder().decode(CaptureContext.self, from: Data(legacyContextJSON.utf8))
        #expect(decodedLegacyCtx.messageAnchor == nil)
        #expect(!CaptureContext(sessionTitle: "", prompt: "", messageAnchor: fullAnchor).isEmpty)

        let legacyCardJSON = """
        {"id":"rw-old","rawContent":"#rewind/ready #source/web\\n\\nBody","status":"ready","sourcePlatform":"web","keywords":[],"sourceTitle":"Web","verbatimText":"Body","createdAt":0,"isOfflinePending":false}
        """
        let decodedLegacyCard = try JSONDecoder().decode(RewindCard.self, from: Data(legacyCardJSON.utf8))
        #expect(decodedLegacyCard.messageAnchor == nil)

        let storeRoot = try makeTestDir("ag-role-validation")
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = try AntigravityActionStore(dataDirectoryURL: storeRoot.appendingPathComponent("Data", isDirectory: true))
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let badRoleReq = AntigravityActionRequest(
            action: .jumpToSnippet,
            sessionId: "sess-1",
            role: "system",
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 5_000
        )
        #expect(throws: RewindError.self) {
            try store.submit(badRoleReq)
        }
        let validRoleReq = AntigravityActionRequest.jumpToSnippet(
            sessionId: "sess-1",
            stepIndex: 2,
            turnIndex: 1,
            role: "user",
            now: now
        )
        try store.submit(validRoleReq)
        let loadedRoleReq = try #require(try store.request(for: validRoleReq.requestId))
        #expect(loadedRoleReq.role == "user")
    }

    @Test("AntigravityIntegration validates Node >= 22.13, falls back to agy-node, inspects CDP diagnostics, guards nested paths, rolls back corrupt swaps, and uninstalls cleanly")
    func runtimeDiagnosticsNestedGuardRollbackAndUninstall() throws {
        #expect(AntigravityIntegration.isSupportedNodeVersion("v22.13.0"))
        #expect(AntigravityIntegration.isSupportedNodeVersion("22.13.0"))
        #expect(AntigravityIntegration.isSupportedNodeVersion("v22.14.1\n"))
        #expect(AntigravityIntegration.isSupportedNodeVersion("v23.0.0"))
        #expect(AntigravityIntegration.isSupportedNodeVersion("v24.22.3"))
        #expect(!AntigravityIntegration.isSupportedNodeVersion("v22.12.9"))
        #expect(!AntigravityIntegration.isSupportedNodeVersion("v20.19.0"))
        #expect(!AntigravityIntegration.isSupportedNodeVersion("v18.20.4"))
        #expect(!AntigravityIntegration.isSupportedNodeVersion("v22"))
        #expect(!AntigravityIntegration.isSupportedNodeVersion(""))
        #expect(!AntigravityIntegration.isSupportedNodeVersion("not-a-version"))

        let root = try makeTestDir("ag-runtime-hardening")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
        let fakePathDir = root.appendingPathComponent("Bin", isDirectory: true)
        let fakeSystemNode = fakePathDir.appendingPathComponent("node", isDirectory: false)
        let fakeAgyNode = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/bin/agy-node", isDirectory: false)
        try AtomicFile.writeUTF8("#!/bin/sh\necho v20.11.0\n", to: fakeSystemNode, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\necho v22.14.0\n", to: fakeAgyNode, permissions: 0o755)

        let fallbackRuntime = try #require(
            AntigravityIntegration.resolveNodeRuntime(
                environment: ["PATH": fakePathDir.path],
                homeDirectoryURL: fakeHome,
                versionRunner: { url in
                    url.lastPathComponent == "agy-node" ? "v22.14.0" : "v20.11.0"
                }
            )
        )
        #expect(fallbackRuntime.source == .antigravityBundledAgyNode)
        #expect(fallbackRuntime.executableURL == fakeAgyNode.standardizedFileURL)
        #expect(fallbackRuntime.version == "v22.14.0")

        let preferredSystem = try #require(
            AntigravityIntegration.resolveNodeRuntime(
                environment: ["PATH": fakePathDir.path],
                homeDirectoryURL: fakeHome,
                versionRunner: { url in
                    url == fakeSystemNode.standardizedFileURL ? "v22.15.0" : "v22.14.0"
                }
            )
        )
        #expect(preferredSystem.source == .systemNode)
        #expect(preferredSystem.executableURL == fakeSystemNode.standardizedFileURL)

        let unsupportedDiag = AntigravityIntegration.inspectRuntimeDiagnostics(
            environment: ["PATH": fakePathDir.path],
            homeDirectoryURL: fakeHome,
            versionRunner: { _ in "v20.11.0" }
        )
        #expect(!unsupportedDiag.nodeRequirementSatisfied)
        #expect(unsupportedDiag.nodeRuntime?.version == "v20.11.0")
        #expect(!unsupportedDiag.devToolsPortDetected)
        #expect(unsupportedDiag.manualLaunchCommand == "open -a Antigravity --args --remote-debugging-port=0")

        let defaultPortFile = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/DevToolsActivePort")
        try AtomicFile.writeUTF8("54321\n/devtools/browser/abc\n", to: defaultPortFile, permissions: 0o644)
        let readyDiag = AntigravityIntegration.inspectRuntimeDiagnostics(
            environment: ["PATH": fakePathDir.path],
            homeDirectoryURL: fakeHome,
            versionRunner: { url in
                url.lastPathComponent == "agy-node" ? "v22.14.0" : nil
            }
        )
        #expect(readyDiag.nodeRequirementSatisfied)
        #expect(readyDiag.nodeRuntime?.source == .antigravityBundledAgyNode)
        #expect(readyDiag.devToolsPortDetected)
        #expect(readyDiag.devToolsPortFileURL == defaultPortFile.standardizedFileURL)

        let customPortFile = root.appendingPathComponent("CustomPort")
        try AtomicFile.writeUTF8("not-a-port\n", to: customPortFile, permissions: 0o644)
        let invalidPortDiag = AntigravityIntegration.inspectRuntimeDiagnostics(
            environment: ["ANTIGRAVITY_CDP_PORT_FILE": customPortFile.path, "PATH": fakePathDir.path],
            homeDirectoryURL: fakeHome,
            versionRunner: { _ in "v22.14.0" }
        )
        #expect(!invalidPortDiag.devToolsPortDetected)
        #expect(invalidPortDiag.devToolsPortFileURL == customPortFile.standardizedFileURL)

        let agyEnvPortFile = root.appendingPathComponent("AgyPort")
        try AtomicFile.writeUTF8("9222\n/devtools/browser/xyz\n", to: agyEnvPortFile, permissions: 0o644)
        let agyEnvDiag = AntigravityIntegration.inspectRuntimeDiagnostics(
            environment: ["AGY_BROWSER_ACTIVE_PORT_FILE": agyEnvPortFile.path, "PATH": fakePathDir.path],
            homeDirectoryURL: fakeHome,
            versionRunner: { _ in "v22.14.0" }
        )
        #expect(agyEnvDiag.devToolsPortDetected)
        #expect(agyEnvDiag.devToolsPortFileURL == agyEnvPortFile.standardizedFileURL)

        let nestedData = root.appendingPathComponent("NestedData", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedData, withIntermediateDirectories: true)
        try AtomicFile.writeUTF8("export default {};\n", to: nestedData.appendingPathComponent("main.mjs"), permissions: 0o644)
        #expect(throws: RewindError.self) {
            try AntigravityIntegration.stagePaneDirectory(sourcePaneDirectoryURL: nestedData, in: nestedData)
        }
        let childSource = AntigravityIntegration.stablePaneDirectoryURL(in: nestedData).appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: childSource, withIntermediateDirectories: true)
        try AtomicFile.writeUTF8("export default {};\n", to: childSource.appendingPathComponent("main.mjs"), permissions: 0o644)
        #expect(throws: RewindError.self) {
            try AntigravityIntegration.stagePaneDirectory(sourcePaneDirectoryURL: childSource, in: nestedData)
        }

        let rollbackData = root.appendingPathComponent("RollbackData", isDirectory: true)
        let v1Source = root.appendingPathComponent("PaneV1", isDirectory: true)
        let v2Source = root.appendingPathComponent("PaneV2", isDirectory: true)
        try AtomicFile.writeUTF8("export const version = 1;\n", to: v1Source.appendingPathComponent("main.mjs"), permissions: 0o644)
        try AtomicFile.writeUTF8("export const version = 2;\n", to: v2Source.appendingPathComponent("main.mjs"), permissions: 0o644)
        try AntigravityIntegration.stagePaneDirectory(sourcePaneDirectoryURL: v1Source, in: rollbackData)

        let stagedPane = AntigravityIntegration.stablePaneDirectoryURL(in: rollbackData)
        var swapAttempt = 0
        #expect(throws: RewindError.self) {
            try AntigravityIntegration.stagePaneDirectory(sourcePaneDirectoryURL: v2Source, in: rollbackData) { from, to in
                swapAttempt += 1
                if swapAttempt == 1 {
                    return rename(from.path, to.path) == 0 ? 0 : errno
                }
                try? FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
                try? AtomicFile.writeUTF8("corrupt partial", to: to.appendingPathComponent("broken.tmp"), permissions: 0o644)
                return EIO
            }
        }
        #expect(swapAttempt == 2)
        #expect(try String(contentsOf: stagedPane.appendingPathComponent("main.mjs"), encoding: .utf8) == "export const version = 1;\n")
        #expect(!FileManager.default.fileExists(atPath: stagedPane.appendingPathComponent("broken.tmp").path))
        let leftovers = try FileManager.default.contentsOfDirectory(at: rollbackData, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix(".antigravity-pane-") }
        #expect(leftovers.isEmpty)

        let uninstallData = root.appendingPathComponent("UninstallData", isDirectory: true)
        let uninstallConfig = root.appendingPathComponent("UninstallConfig", isDirectory: true)
        let fakeCLI = root.appendingPathComponent("cli-bin")
        let fakeSidecar = root.appendingPathComponent("sidecar-bin")
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeCLI, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeSidecar, permissions: 0o755)

        let existingConfigObj: [String: Any] = [
            "theme": "dark",
            "sidecars": [
                "agy-powertools/sidecar": ["enabled": true]
            ]
        ]
        try AtomicFile.writeData(
            JSONSerialization.data(withJSONObject: existingConfigObj, options: [.prettyPrinted, .sortedKeys]),
            to: uninstallConfig.appendingPathComponent("config.json")
        )

        let installedDir = try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: uninstallData,
            configDirectoryURL: uninstallConfig,
            sourceCLIBinaryURL: fakeCLI,
            sourceSidecarBinaryURL: fakeSidecar,
            sourcePaneDirectoryURL: v1Source,
            language: .en,
            nodeCommandOverride: fakeAgyNode.path
        )
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: uninstallData, configDirectoryURL: uninstallConfig).isEmpty)
        #expect(AntigravityIntegration.hasInstalledArtifacts(dataDirectoryURL: uninstallData, configDirectoryURL: uninstallConfig))

        let userConfigURL = uninstallData.appendingPathComponent("config.json")
        let hotCacheURL = uninstallData.appendingPathComponent("hot_cache.json")
        let outboxURL = uninstallData.appendingPathComponent("outbox.jsonl")
        let localNotesURL = uninstallData.appendingPathComponent("local_notes.json")
        try AtomicFile.writeUTF8("{\"memos_url\":\"https://memos.example.com\"}\n", to: userConfigURL)
        try AtomicFile.writeUTF8("[]\n", to: hotCacheURL)
        try AtomicFile.writeUTF8("{\"id\":\"1\"}\n", to: outboxURL)
        try AtomicFile.writeUTF8("{}\n", to: localNotesURL)

        try AntigravityIntegration.uninstall(dataDirectoryURL: uninstallData, configDirectoryURL: uninstallConfig)
        #expect(!FileManager.default.fileExists(atPath: installedDir.path))
        #expect(!FileManager.default.fileExists(atPath: AntigravityIntegration.stableSidecarBinaryURL(in: uninstallData).path))
        #expect(!FileManager.default.fileExists(atPath: AntigravityIntegration.stablePaneDirectoryURL(in: uninstallData).path))
        #expect(!FileManager.default.fileExists(atPath: uninstallData.appendingPathComponent("handoff").path))
        #expect(!FileManager.default.fileExists(atPath: uninstallData.appendingPathComponent("antigravity-actions").path))
        #expect(!AntigravityIntegration.hasInstalledArtifacts(dataDirectoryURL: uninstallData, configDirectoryURL: uninstallConfig))

        #expect(FileManager.default.fileExists(atPath: AntigravityIntegration.stableCLIBinaryURL(in: uninstallData).path))
        #expect(FileManager.default.fileExists(atPath: userConfigURL.path))
        #expect(FileManager.default.fileExists(atPath: hotCacheURL.path))
        #expect(FileManager.default.fileExists(atPath: outboxURL.path))
        #expect(FileManager.default.fileExists(atPath: localNotesURL.path))

        let postConfig = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: uninstallConfig.appendingPathComponent("config.json"))) as? [String: Any]
        )
        #expect(postConfig["theme"] as? String == "dark")
        let postSidecars = try #require(postConfig["sidecars"] as? [String: Any])
        #expect(postSidecars["coding-rewind/launcher"] == nil)
        #expect(postSidecars["coding-rewind/pane"] == nil)
        #expect((postSidecars["agy-powertools/sidecar"] as? [String: Bool]) == ["enabled": true])

        try AntigravityIntegration.uninstall(dataDirectoryURL: uninstallData, configDirectoryURL: uninstallConfig, purgeData: true)
        #expect(!FileManager.default.fileExists(atPath: userConfigURL.path))
        #expect(!FileManager.default.fileExists(atPath: hotCacheURL.path))
        #expect(!FileManager.default.fileExists(atPath: outboxURL.path))
        #expect(!FileManager.default.fileExists(atPath: localNotesURL.path))
    }
}
