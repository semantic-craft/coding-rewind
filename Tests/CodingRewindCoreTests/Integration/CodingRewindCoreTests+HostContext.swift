// SPDX-License-Identifier: MIT

@testable import CodingRewindCore
import Darwin
import Foundation
import Testing

extension CodingRewindCoreTests {
    @Test("An Antigravity selection without verified ownership never borrows another conversation")
    @MainActor
    func unverifiedAntigravitySelectionDoesNotBorrowContext() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir, antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let selection = CapturedSelection(
            text: "Reply from conversation A",
            bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity",
            documentURL: "http://127.0.0.1:49807/c/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        )
        let coordinator = try AppCoordinator(paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"], capturer: StubCapturer(selection: selection))
        try AtomicFile.writeUTF8(
            """
            {"conversationId":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","lastUserInput":"Question from conversation B","observedAt":"\(Date().ISO8601Format())","recentTurns":[]}
            """,
            to: dir.appendingPathComponent("active_turn.json")
        )

        await coordinator.captureSelection()

        let entry = try #require(coordinator.outbox.loadEntries().first)
        #expect(entry.commentContent == nil)
        let card = try #require(coordinator.cards.first)
        #expect(card.sourceURL == nil)
        #expect(card.verbatimText == selection.text)
    }

    @Test("The context comment preserves all messages in four user-led rounds")
    func contextCommentPreservesFourRounds() {
        let messages = (1...4).flatMap { round in
            [
                ConversationTurn(role: "User", text: "Question \(round)"),
                ConversationTurn(role: "Assistant", text: "Answer \(round)"),
                ConversationTurn(role: "Assistant", text: "Follow-up \(round)")
            ]
        }
        let comment = CaptureContext(sessionTitle: "Antigravity", prompt: "Question 4", recentTurns: messages)
            .formattedCommentMarkdown()
        let expected = messages.map { "\($0.role): \($0.text)" }.joined(separator: "\n")
        #expect(comment.hasSuffix(expected))
    }

    @Test("Verified Antigravity capture anchors to the selected message and keeps four user-led rounds")
    @MainActor
    func verifiedAntigravityCaptureUsesSelectedConversation() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let url = try #require(URL(string: "http://127.0.0.1:49807/c/\(id)?project=fixture"))
        let conversation = try #require(AntigravityConversationID(webAreaURL: url))
        let otherID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        let selectionText = "selected code:\r\n  return value"
        let longAnswer = String(repeating: "x", count: 810) + "\nselected code:\n  return value"
        let messages: [(String, String)] = [
            ("USER_INPUT", "Question 1"),
            ("PLANNER_RESPONSE", "Answer 1"),
            ("USER_INPUT", "Question 2"),
            ("PLANNER_RESPONSE", "Answer 2"),
            ("USER_INPUT", "Question 3"),
            ("PLANNER_RESPONSE", "Answer 3a"),
            ("MODEL_OUTPUT", "Answer 3b"),
            ("USER_INPUT", "Question 4"),
            ("PLANNER_RESPONSE", "Answer 4"),
            ("USER_INPUT", "Question 5"),
            ("PLANNER_RESPONSE", "Answer 5a"),
            ("PLANNER_RESPONSE", longAnswer),
            ("PLANNER_RESPONSE", "Later answer block"),
            ("USER_INPUT", "Later question")
        ]
        let toolOnly: [String: Any] = ["type": "PLANNER_RESPONSE", "tool_calls": [["name": "tool"]]]
        let systemInput: [String: Any] = ["type": "USER_INPUT", "source": "SYSTEM", "content": "System text"]
        let records = messages.map { type, text in
            ["type": type, "source": type == "USER_INPUT" ? "USER_EXPLICIT" : "MODEL", "content": text]
        } + [toolOnly, systemInput]
        try writeTranscript(records, conversationID: id, home: dir)
        try writeTranscript([
            ["type": "USER_INPUT", "content": "Question from conversation B"],
            ["type": "PLANNER_RESPONSE", "content": selectionText]
        ], conversationID: otherID, home: dir)

        let selection = CapturedSelection(
            text: selectionText, bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity", windowTitle: "Conversation A", antigravityConversationID: conversation
        )
        let coordinator = try AppCoordinator(
            paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: selection), antigravityContext: AntigravityCaptureContext(homeDirectory: dir)
        )
        await coordinator.captureSelection()

        let entry = try #require(coordinator.outbox.loadEntries().first)
        let comment = try #require(entry.commentContent)
        #expect(entry.memoContent.hasSuffix(selectionText))
        #expect(entry.memoContent.contains("#rewind/has-ctx"))
        #expect(coordinator.cards.first?.sourceURL == "conversation://\(id)")
        #expect(comment == """
        <!-- rewind-context-v1 -->
        Session Title: Conversation A
        Session ID: \(id)
        Turn Index: 4
        Message Role: assistant
        Prompt: Question 5

        ### Session Opening
        Question 1

        ### Recent Turns
        User: Question 2
        Assistant: Answer 2
        User: Question 3
        Assistant: Answer 3a
        Assistant: Answer 3b
        User: Question 4
        Assistant: Answer 4
        User: Question 5
        Assistant: Answer 5a
        Assistant: \(String(repeating: "x", count: 800))…
        """)
    }

    @Test("User selection has no prompt and repeated or unmatched text has no context")
    func nativeCaptureAnchorBoundaries() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let url = try #require(URL(string: "http://127.0.0.1:49807/c/\(id)"))
        let conversation = try #require(AntigravityConversationID(webAreaURL: url))
        try writeTranscript([
            ["type": "USER_INPUT", "content": "First question"],
            ["type": "PLANNER_RESPONSE", "content": "Repeated answer"],
            ["type": "USER_INPUT", "content": "Selected question"],
            ["type": "PLANNER_RESPONSE", "content": "Repeated answer"],
            ["type": "PLANNER_RESPONSE", "content": "One  two", "truncated_fields": ["content"]]
        ], conversationID: id, home: dir)
        let resolver = AntigravityCaptureContext(homeDirectory: dir)
        let selectedUser = try #require(await resolver.resolve(conversationID: conversation, selectedText: "Selected question", sessionTitle: "Fixture"))
        #expect(selectedUser.prompt.isEmpty)
        #expect(selectedUser.recentTurns.map(\.text) == ["First question", "Repeated answer", "Selected question"])
        let truncated = try #require(await resolver.resolve(conversationID: conversation, selectedText: "One  two", sessionTitle: "Fixture"))
        #expect(truncated.recentTurns.last?.text == "One  two…")
        #expect(await resolver.resolve(conversationID: conversation, selectedText: "Repeated answer", sessionTitle: "Fixture") == nil)
        #expect(await resolver.resolve(conversationID: conversation, selectedText: "One two", sessionTitle: "Fixture") == nil)
    }

    @Test("Verified conversation backlink survives an unmatched selection")
    @MainActor
    func unmatchedAntigravitySelectionKeepsBacklink() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let url = try #require(URL(string: "http://127.0.0.1:49807/c/\(id)"))
        let conversation = try #require(AntigravityConversationID(webAreaURL: url))
        try writeTranscript([
            ["type": "USER_INPUT", "content": "A logged question"],
            ["type": "PLANNER_RESPONSE", "content": "A logged reply"]
        ], conversationID: id, home: dir)
        let paths = try StoragePaths(dataDirectoryURL: dir.appendingPathComponent("Data"), antigravityConfigDirectoryURL: dir.appendingPathComponent("Config"))
        let selection = CapturedSelection(
            text: "Selected rendered text", bundleIdentifier: CapturedSelection.antigravityBundleIdentifier,
            appName: "Antigravity", antigravityConversationID: conversation
        )
        let coordinator = try AppCoordinator(
            paths: paths, environment: [StoragePaths.qaEnvironmentKey: "1"],
            capturer: StubCapturer(selection: selection), antigravityContext: AntigravityCaptureContext(homeDirectory: dir)
        )
        await coordinator.captureSelection()

        let entry = try #require(coordinator.outbox.loadEntries().first)
        #expect(entry.commentContent == nil)
        #expect(!entry.memoContent.contains("#rewind/has-ctx"))
        let card = try #require(coordinator.cards.first)
        #expect(card.sourceURL == "conversation://\(id)")
        #expect(card.verbatimText == selection.text)
    }

    func writeTranscript(_ records: [[String: Any]], conversationID: String, home: URL) throws {
        let file = home.appendingPathComponent(".gemini/antigravity/brain/\(conversationID)/.system_generated/logs/transcript.jsonl")
        let lines = try records.map { record in
            String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        }
        try AtomicFile.writeUTF8(lines.joined(separator: "\n") + "\n", to: file)
    }

    @Test("Plugin repair retires generated capture hooks and preserves unrelated hooks and local data", arguments: ["environment", "quoted", "bare"])
    func officialPluginInstallerRetiresCaptureHooks(commandStyle: String) throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeBuildDir = dir.appendingPathComponent(".build/debug", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBuildDir, withIntermediateDirectories: true)
        let fakeSidecarSrc = fakeBuildDir.appendingPathComponent("coding-rewind-sidecar")
        let fakeCLISrc = fakeBuildDir.appendingPathComponent("coding-rewind")
        try AtomicFile.writeUTF8("#!/bin/sh\necho '{}'\n", to: fakeSidecarSrc, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: fakeCLISrc, permissions: 0o755)

        let dataDir = dir.appendingPathComponent(commandStyle == "bare" ? "CodingRewind" : "Application Support/CodingRewind", isDirectory: true)
        let configDir = dir.appendingPathComponent("gemini-config", isDirectory: true)

        let hooksURL = configDir.appendingPathComponent("plugins/coding-rewind/hooks.json")
        let installedLegacyHook = dataDir.appendingPathComponent("bin/coding-rewind-hook")
        let installedLegacyBridge = dataDir.appendingPathComponent("bin/memos-mcp-bridge.sh")
        let oldSnapshot = dataDir.appendingPathComponent("active_turn.json")
        try AtomicFile.writeUTF8("old user snapshot", to: oldSnapshot)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: installedLegacyHook, permissions: 0o755)
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: installedLegacyBridge, permissions: 0o755)
        let command: String
        switch commandStyle {
        case "bare": command = installedLegacyHook.path
        case "quoted": command = "'\(installedLegacyHook.path)'"
        default: command = "/usr/bin/env 'CODING_REWIND_DATA_DIR=\(dataDir.path)' '\(installedLegacyHook.path)'"
        }
        let obsolete: [String: Any] = [
            "type": "command",
            "command": command,
            "timeout": 5
        ]
        let unrelated = ["type": "command", "command": "echo unrelated"]
        let previous: [String: Any] = [
            "coding-rewind": ["PostInvocation": [obsolete, unrelated], "Stop": [obsolete]],
            "other-plugin": ["Stop": [unrelated]]
        ]
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: previous), to: hooksURL)
        let pluginDir = try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: dataDir,
            configDirectoryURL: configDir,
            sourceCLIBinaryURL: fakeCLISrc,
            sourceSidecarBinaryURL: fakeSidecarSrc
        )

        let status = AntigravityIntegration.verify(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
        guard case .installed = status else {
            Issue.record("Expected .installed, got \(status)")
            return
        }
        let installedSidecar = AntigravityIntegration.stableSidecarBinaryURL(in: dataDir)
        let installedCLI = AntigravityIntegration.stableCLIBinaryURL(in: dataDir)
        #expect(!installedSidecar.path.contains("/.build/"))
        #expect(!installedCLI.path.contains("/.build/"))
        #expect(FileManager.default.isExecutableFile(atPath: installedSidecar.path))
        #expect(FileManager.default.isExecutableFile(atPath: installedCLI.path))
        #expect(!FileManager.default.fileExists(atPath: installedLegacyHook.path))
        #expect(!FileManager.default.fileExists(atPath: installedLegacyBridge.path))
        #expect(!FileManager.default.fileExists(atPath: oldSnapshot.path))

        let skillURL = pluginDir.appendingPathComponent("skills/rewind/SKILL.md")
        let skillText = try String(contentsOf: skillURL, encoding: .utf8)
        #expect(skillText.contains("list_snippets"))
        #expect(skillText.contains("search_snippets"))
        #expect(skillText.contains("get_snippet"))
        #expect(skillText.contains("archive_snippet"))
        #expect(skillText.contains("window: \"all\""))
        #expect(skillText.contains("status: \"synthesized\""))
        #expect(skillText.contains("conversation://"))
        #expect(!skillText.contains("memo_list_memos"))

        for marker in ["triage_duplicates", "coding-rewind sleep", "triage-duplicates", "--apply", "--undo", "read_only"] {
            let stale = skillText.replacingOccurrences(of: marker, with: "")
            #expect(stale != skillText, "Missing duplicate triage guidance for \(marker)")
            try AtomicFile.writeUTF8(stale, to: skillURL, permissions: 0o644)
            #expect(
                AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
                    == [.skillMissingMemosGuidance]
            )
        }
        try AtomicFile.writeUTF8(skillText, to: skillURL, permissions: 0o644)

        try FileManager.default.removeItem(at: installedCLI)
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir) == [.missingCLIBinary])
        #expect(throws: RewindError.ioError("缺少 coding-rewind，请用完整应用包安装插件")) {
            _ = try AntigravityIntegration.installOrRepair(
                dataDirectoryURL: dataDir,
                configDirectoryURL: configDir,
                language: .zhHans
            )
        }
        #expect(throws: RewindError.ioError("Missing coding-rewind; install the plugin from a packaged app bundle")) {
            _ = try AntigravityIntegration.installOrRepair(
                dataDirectoryURL: dataDir,
                configDirectoryURL: configDir,
                language: .en
            )
        }
        _ = try AntigravityIntegration.installOrRepair(
            dataDirectoryURL: dataDir,
            configDirectoryURL: configDir,
            sourceCLIBinaryURL: fakeCLISrc,
            sourceSidecarBinaryURL: fakeSidecarSrc
        )
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir).isEmpty)

        let pluginJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: pluginDir.appendingPathComponent("plugin.json"))) as? [String: Any]
        )
        #expect(Set(pluginJSON.keys) == Set(["name", "displayName", "version", "description", "logo", "suggestedPrompts"]))
        #expect(pluginJSON["name"] as? String == "coding-rewind")
        #expect(pluginJSON["displayName"] as? String == "Coding Rewind")
        #expect(pluginJSON["version"] as? String == "0.14.1")
        #expect(pluginJSON["logo"] as? String == "assets/logo.svg")
        let prompts = try #require(pluginJSON["suggestedPrompts"] as? [String])
        #expect(prompts.count == 3)

        let installedLogo = try String(
            contentsOf: pluginDir.appendingPathComponent("assets/logo.svg"),
            encoding: .utf8
        )
        #expect(installedLogo == AntigravityIntegration.pluginLogoSVG)

        let repoRoot = testRepositoryRoot
        let canonicalLogo = try String(
            contentsOf: repoRoot.appendingPathComponent("Resources/PluginLogo.svg"),
            encoding: .utf8
        )
        let paneLogo = try String(
            contentsOf: repoRoot.appendingPathComponent("antigravity-pane/lib/pane-assets/logo.svg"),
            encoding: .utf8
        )
        #expect(canonicalLogo == AntigravityIntegration.pluginLogoSVG)
        #expect(paneLogo == AntigravityIntegration.pluginLogoSVG)

        try FileManager.default.removeItem(at: pluginDir.appendingPathComponent("assets/logo.svg"))
        #expect(
            AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
                == [.missingOrOutdatedLogo]
        )
        let installer = AntigravityPluginInstaller(dataDirectoryURL: dataDir, configDirectoryURL: configDir)
        try installer.refreshLocalizedMetadataIfInstalled(language: .zhHans)
        #expect(AntigravityIntegration.repairReasons(dataDirectoryURL: dataDir, configDirectoryURL: configDir).isEmpty)
        #expect(
            try String(contentsOf: pluginDir.appendingPathComponent("assets/logo.svg"), encoding: .utf8)
                == AntigravityIntegration.pluginLogoSVG
        )

        let hooksJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: pluginDir.appendingPathComponent("hooks.json"))) as? [String: Any]
        )
        #expect(hooksJSON["coding-rewind"] as? [String: [[String: String]]] == ["PostInvocation": [unrelated]])
        #expect(hooksJSON["other-plugin"] as? [String: [[String: String]]] == ["Stop": [unrelated]])
    }

    @Test("Sidecar installation preserves host project assignment and refuses unknown config shapes")
    func sidecarInstallationConfigBoundaries() throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("helper")
        try AtomicFile.writeUTF8("#!/bin/sh\nexit 0\n", to: source, permissions: 0o755)
        let data = dir.appendingPathComponent("Data", isDirectory: true)
        let config = dir.appendingPathComponent("Config", isDirectory: true)
        let plugin = try AntigravityIntegration.installOrRepair(dataDirectoryURL: data, configDirectoryURL: config, sourceCLIBinaryURL: source, sourceSidecarBinaryURL: source)
        let configURL = config.appendingPathComponent("config.json")
        var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        let sidecars = try #require(root["sidecars"] as? [String: Any])
        #expect((sidecars["coding-rewind/launcher"] as? [String: Bool]) == ["enabled": true])
        let sidecar = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("sidecars/launcher/sidecar.json"))) as? [String: Any])
        #expect(sidecar["command"] as? String == AntigravityIntegration.stableSidecarBinaryURL(in: data).path)
        #expect(sidecar["args"] as? [String] == ["--data-dir", data.path])
        #expect(sidecar["restart_policy"] as? String == "always")
        root["sidecars"] = ["coding-rewind/launcher": ["enabled": false, "projectId": "host-project", "schemaVersion": 1], "other/worker": ["enabled": true]]
        root["unrelated"] = "preserve me"
        try AtomicFile.writeData(JSONSerialization.data(withJSONObject: root), to: configURL)
        try AntigravityIntegration.installOrRepair(dataDirectoryURL: data, configDirectoryURL: config)
        let repaired = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        let repairedSidecars = try #require(repaired["sidecars"] as? [String: Any])
        let launcher = try #require(repairedSidecars["coding-rewind/launcher"] as? [String: Any])
        #expect(launcher["enabled"] as? Bool == true)
        #expect(launcher["projectId"] as? String == "host-project")
        #expect(launcher["schemaVersion"] as? Int == 1)
        #expect(repairedSidecars["other/worker"] != nil)
        #expect(repaired["unrelated"] as? String == "preserve me")
        for invalid in ["[]", "{\"sidecars\":[]}", "{\"sidecars\":{\"coding-rewind/launcher\":[]}}"] {
            try AtomicFile.writeUTF8(invalid, to: configURL)
            #expect(throws: RewindError.self) { try AntigravityIntegration.installOrRepair(dataDirectoryURL: data, configDirectoryURL: config) }
            #expect(try String(contentsOf: configURL, encoding: .utf8) == invalid)
        }
    }

    @Test("AntigravityConversationID accepts loopback HTTP and HTTPS conversation URLs including trailing slash")
    func antigravityConversationIDAcceptsLoopbackHTTPAndHTTPS() throws {
        let rawUUID = "F7ECEA74-AD04-4857-9E98-9468BA725E79"
        let expectedBacklink = "conversation://\(rawUUID.lowercased())"

        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "http://127.0.0.1:49807/c/\(rawUUID)")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "http://127.0.0.1:49807/c/\(rawUUID)/")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "https://127.0.0.1/c/\(rawUUID)")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "https://127.0.0.1/c/\(rawUUID)/?project=fixture")))?.backlink == expectedBacklink)
        #expect(AntigravityConversationID(webAreaURL: try #require(URL(string: "HTTPS://127.0.0.1:8443/c/\(rawUUID)")))?.backlink == expectedBacklink)

        let invalidURLs = [
            "ws://127.0.0.1/c/\(rawUUID)",
            "file:///c/\(rawUUID)",
            "https://localhost/c/\(rawUUID)",
            "https://example.com/c/\(rawUUID)",
            "https://user:pass@127.0.0.1/c/\(rawUUID)",
            "https://127.0.0.1/\(rawUUID)",
            "https://127.0.0.1/c/not-a-uuid",
            "https://127.0.0.1/c//\(rawUUID)",
            "https://127.0.0.1/c/\(rawUUID)/extra"
        ]
        for candidate in invalidURLs {
            let url = try #require(URL(string: candidate))
            #expect(AntigravityConversationID(webAreaURL: url) == nil)
        }
    }

    @Test("AntigravityCaptureContext rejects orphan assistant messages and groups consecutive user turns into one round")
    func antigravityOrphanAssistantAndConsecutiveUserRounds() async throws {
        let dir = try makeIsolatedDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let orphanID = "11111111-1111-1111-1111-111111111111"
        let orphanURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(orphanID)"))
        let orphanConv = try #require(AntigravityConversationID(webAreaURL: orphanURL))
        try writeTranscript([
            ["type": "PLANNER_RESPONSE", "content": "Orphan assistant reply without user prompt"]
        ], conversationID: orphanID, home: dir)

        let resolver = AntigravityCaptureContext(homeDirectory: dir)
        #expect(await resolver.resolve(
            conversationID: orphanConv,
            selectedText: "Orphan assistant reply",
            sessionTitle: "Orphan"
        ) == nil)

        let groupedID = "22222222-2222-2222-2222-222222222222"
        let groupedURL = try #require(URL(string: "http://127.0.0.1:49807/c/\(groupedID)"))
        let groupedConv = try #require(AntigravityConversationID(webAreaURL: groupedURL))
        try writeTranscript([
            ["type": "USER_INPUT", "content": "Round 1"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 1"],
            ["type": "USER_INPUT", "content": "Round 2 part A"],
            ["type": "USER_INPUT", "content": "Round 2 part B"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 2"],
            ["type": "USER_INPUT", "content": "Round 3"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 3"],
            ["type": "USER_INPUT", "content": "Round 4"],
            ["type": "PLANNER_RESPONSE", "content": "Answer 4"],
            ["type": "USER_INPUT", "content": "Round 5 part A"],
            ["type": "USER_INPUT", "content": "Round 5 part B"],
            ["type": "PLANNER_RESPONSE", "content": "Target answer 5"]
        ], conversationID: groupedID, home: dir)

        let resolved = try #require(await resolver.resolve(
            conversationID: groupedConv,
            selectedText: "Target answer 5",
            sessionTitle: "Grouped"
        ))
        #expect(resolved.prompt == "Round 5 part B")
        #expect(resolved.recentTurns.map(\.text) == [
            "Round 2 part A",
            "Round 2 part B",
            "Answer 2",
            "Round 3",
            "Answer 3",
            "Round 4",
            "Answer 4",
            "Round 5 part A",
            "Round 5 part B",
            "Target answer 5"
        ])
    }

    @Test("ConversationContextSlicer enforces 4,000-character total recentTurns budget while keeping anchor turn")
    func conversationContextSlicerEnforcesFourThousandCharBudgetKeepingAnchor() throws {
        var messages: [ConversationContextSlicer.Message] = []
        for round in 1...4 {
            messages.append(.init(role: .user, matchText: "U\(round)-" + String(repeating: "u", count: 760)))
            messages.append(.init(
                role: .assistant,
                matchText: round == 4
                    ? "ANCHOR-4-" + String(repeating: "a", count: 760)
                    : "A\(round)-" + String(repeating: "a", count: 760)
            ))
        }

        let sliced = try #require(ConversationContextSlicer.slice(
            selectedText: "ANCHOR-4-",
            messages: messages,
            anchor: .uniqueSubstring,
            sessionTitle: "Budget Session"
        ))
        let formattedLength = sliced.recentTurns
            .map { "\($0.role): \($0.text)" }
            .joined(separator: "\n")
            .count
        #expect(formattedLength <= ConversationContextSlicer.maxRecentTurnsCharacters)
        #expect(sliced.recentTurns.count < 8)
        #expect(sliced.recentTurns.count >= 4)
        #expect(sliced.recentTurns.first?.text.hasPrefix("U1-") == false)
        #expect(sliced.recentTurns.last?.text.hasPrefix("ANCHOR-4-") == true)
    }
}
