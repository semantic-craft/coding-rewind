// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import CodingRewindCore
import Testing
import TestSynchronization
@testable import CodingRewindApp

@Suite
struct SelectionPopupTests {
    @Test func allowlistMatchesAntigravityChatGPTAppAndGeminiApp() {
        let hosts: [(String, SelectionPopupLayout.VerticalPlacement)] = [
            ("com.google.antigravity", .above), ("com.google.GeminiMacOS", .above),
            ("com.openai.codex", .below), ("com.openai.chat", .below)
        ]
        for (bundleID, placement) in hosts {
            #expect(SelectionPopupHostPolicy.isEligible(bundleIdentifier: bundleID, scope: .recommendedApps))
            #expect(SelectionPopupHostPolicy.preferredVerticalPlacement(for: bundleID) == placement)
        }

        let rejected: [String?] = [
            nil,
            "",
            "com.google.Chrome",
            "com.apple.Safari",
            "company.thebrowser.Browser",
            "com.brave.Browser",
            "org.mozilla.firefox",
            "dev.codingrewind.app",
            "com.apple.dt.Xcode"
        ]
        for bundleID in rejected {
            #expect(!SelectionPopupHostPolicy.isEligible(bundleIdentifier: bundleID, scope: .recommendedApps))
        }
    }

    @Test func chatGPTWebAreaClassificationAcceptsOnlyIndexShell() {
        #expect(ChatGPTWebAreaClassification.classify(rawURLString: "app://-/index.html") == .shell)
        #expect(ChatGPTWebAreaClassification.classify(rawURLString: "app://-/index.html#thread-42") == .shell)
        #expect(ChatGPTWebAreaClassification.classify(rawURLString: "app://-/index.html?model=gpt-5") == .shell)

        let disallowed: [String?] = [
            nil,
            "",
            "app://-/index.html?view=codex",
            "app://-/index.html?foo=1&view=codex#bar",
            "https://chatgpt.com/c/1234",
            "https://openai.com/policies",
            "about:blank",
            "data:text/html,<p>preview</p>",
            "app://-/settings.html",
            "app://-/index.html/nested"
        ]
        for raw in disallowed {
            #expect(ChatGPTWebAreaClassification.classify(rawURLString: raw) == .disallowed)
        }
    }

    @Test func chatGPTSurfaceClassificationDistinguishesConversationMarkdownAndReadOnlyCodeFromComposersAndChrome() {
        #expect(
            ChatGPTSurfaceClassification.isSelectableContainer(
                role: kAXGroupRole,
                subrole: "AXLandmarkRegion",
                title: "Conversation",
                domClasses: []
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isSelectableContainer(
                role: kAXGroupRole,
                subrole: "AXLandmarkRegion",
                title: "对话",
                domClasses: []
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isSelectableContainer(
                role: kAXGroupRole,
                subrole: nil,
                title: nil,
                domClasses: ["MarkdownRoot-rZKhxa"]
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isSelectableContainer(
                role: kAXGroupRole,
                subrole: nil,
                title: nil,
                domClasses: ["CodeSurface-abc123", "rounded-lg"]
            )
        )
        #expect(
            !ChatGPTSurfaceClassification.isSelectableContainer(
                role: kAXGroupRole,
                subrole: "AXLandmarkRegion",
                title: "Sidebar",
                domClasses: ["ProseMirror"]
            )
        )

        #expect(NativeChatCodeBlock.isEditor(role: kAXTextAreaRole, title: "Edit code", classes: ["cm-content"]))
        #expect(
            !ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXTextAreaRole,
                subrole: nil,
                title: "Edit code",
                domClasses: ["cm-content"],
                hasEditableAncestor: true,
                isAllowedCodeEditor: true
            )
        )
        #expect(
            !ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXStaticTextRole,
                subrole: nil,
                title: nil,
                domClasses: [],
                hasEditableAncestor: true,
                isAllowedCodeEditor: true
            )
        )

        #expect(!NativeChatCodeBlock.isEditor(role: kAXTextAreaRole, title: "Ask ChatGPT", classes: ["ProseMirror"]))
        #expect(
            ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXTextAreaRole,
                subrole: nil,
                title: "Ask ChatGPT",
                domClasses: ["ProseMirror"],
                hasEditableAncestor: true,
                isAllowedCodeEditor: false
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXTextFieldRole,
                subrole: "AXSearchField",
                title: "Search",
                domClasses: [],
                hasEditableAncestor: false,
                isAllowedCodeEditor: false
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXStaticTextRole,
                subrole: nil,
                title: nil,
                domClasses: [],
                hasEditableAncestor: true,
                isAllowedCodeEditor: false
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXGroupRole,
                subrole: "AXLandmarkNavigation",
                title: "Sidebar",
                domClasses: [],
                hasEditableAncestor: false,
                isAllowedCodeEditor: false
            )
        )
        #expect(
            ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXGroupRole,
                subrole: "AXLandmarkBanner",
                title: nil,
                domClasses: [],
                hasEditableAncestor: false,
                isAllowedCodeEditor: false
            )
        )
        #expect(
            !ChatGPTSurfaceClassification.isDisallowedNode(
                role: kAXStaticTextRole,
                subrole: nil,
                title: nil,
                domClasses: [],
                hasEditableAncestor: false,
                isAllowedCodeEditor: false
            )
        )
    }

    @Test func keyboardSelectionNavigationAcceptsShiftArrowsAndHomeEndWhileRejectingPlainArrowsControlAndLetters() {
        let navKeys: [UInt16] = [115, 119, 123, 124, 125, 126]
        for keyCode in navKeys {
            #expect(SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: [.shift]))
            #expect(SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: [.shift, .option]))
            #expect(SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: [.shift, .command]))
            #expect(SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: [.shift, .numericPad, .function]))
            #expect(!SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: []))
            #expect(!SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: [.option]))
            #expect(!SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: keyCode, modifierFlags: [.control, .shift]))
        }

        #expect(!SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: 1, modifierFlags: [.control, .shift]))
        #expect(!SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: 1, modifierFlags: [.control, .option, .shift, .command]))
        #expect(!SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(keyCode: 0, modifierFlags: [.shift]))
    }

    @Test func gestureEvaluatorAcceptsDragMultiClickAndShiftButRejectsPlainSingleClick() {
        var evaluator = SelectionGestureEvaluator()

        evaluator.recordMouseDown(at: CGPoint(x: 100, y: 200), clickCount: 1)
        let plainClick = evaluator.evaluateMouseUp(at: CGPoint(x: 103, y: 204), clickCount: 1)
        #expect(!plainClick.qualifies)

        evaluator.recordMouseDown(at: CGPoint(x: 100, y: 200), clickCount: 1)
        let dragSelection = evaluator.evaluateMouseUp(at: CGPoint(x: 106, y: 200), clickCount: 1)
        #expect(dragSelection.qualifies)
        #expect(dragSelection.dragDistance == 6)

        evaluator.recordMouseDown(at: CGPoint(x: 100, y: 200), clickCount: 2)
        let doubleClick = evaluator.evaluateMouseUp(at: CGPoint(x: 100, y: 200), clickCount: 2)
        #expect(doubleClick.qualifies)

        evaluator.recordMouseDown(at: CGPoint(x: 100, y: 200), clickCount: 1, modifierFlags: [.shift])
        let shiftExtend = evaluator.evaluateMouseUp(at: CGPoint(x: 100, y: 200), clickCount: 1)
        #expect(shiftExtend.qualifies)
    }

    @Test func layoutConvertsQuartzCoordinatesCentersClampsAndFlipsNearScreenTop() {
        let converted = SelectionPopupLayout.appKitRect(
            fromQuartz: CGRect(x: 240, y: 100, width: 180, height: 24),
            primaryScreenHeight: 900
        )
        #expect(converted == CGRect(x: 240, y: 776, width: 180, height: 24))
        #expect(SelectionPopupLayout.quartzPoint(fromAppKit: CGPoint(x: 240, y: 776), primaryScreenHeight: 900) == CGPoint(x: 240, y: 124))

        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let panelSize = CGSize(width: 110, height: 34)

        let centered = SelectionPopupLayout.panelOrigin(
            panelSize: panelSize,
            selectionRect: CGRect(x: 400, y: 500, width: 200, height: 22),
            releasePoint: CGPoint(x: 590, y: 505),
            visibleFrame: visibleFrame
        )
        #expect(centered == CGPoint(x: 445, y: 530))

        let clampedLeft = SelectionPopupLayout.panelOrigin(
            panelSize: panelSize,
            selectionRect: CGRect(x: 2, y: 500, width: 20, height: 22),
            releasePoint: CGPoint(x: 10, y: 505),
            visibleFrame: visibleFrame
        )
        #expect(clampedLeft.x == 8)

        let clampedRight = SelectionPopupLayout.panelOrigin(
            panelSize: panelSize,
            selectionRect: CGRect(x: 1410, y: 500, width: 24, height: 22),
            releasePoint: CGPoint(x: 1425, y: 505),
            visibleFrame: visibleFrame
        )
        #expect(clampedRight.x == 1322)

        let flippedNearTop = SelectionPopupLayout.panelOrigin(
            panelSize: panelSize,
            selectionRect: CGRect(x: 400, y: 840, width: 200, height: 24),
            releasePoint: CGPoint(x: 500, y: 850),
            visibleFrame: visibleFrame
        )
        #expect(flippedNearTop == CGPoint(x: 445, y: 796))

        let centeredBelow = SelectionPopupLayout.panelOrigin(
            panelSize: panelSize,
            selectionRect: CGRect(x: 400, y: 500, width: 200, height: 22),
            releasePoint: CGPoint(x: 590, y: 505),
            visibleFrame: visibleFrame,
            verticalPlacement: .below
        )
        #expect(centeredBelow == CGPoint(x: 445, y: 458))

        let flippedNearBottom = SelectionPopupLayout.panelOrigin(
            panelSize: panelSize,
            selectionRect: CGRect(x: 400, y: 60, width: 200, height: 24),
            releasePoint: CGPoint(x: 500, y: 65),
            visibleFrame: visibleFrame,
            verticalPlacement: .below
        )
        #expect(flippedNearBottom == CGPoint(x: 445, y: 94))
    }

    @Test func captureOutcomeResolutionSeparatesInPlaceFeedbackBusyHoldSilentDismissAndErrorHUD() {
        #expect(
            SelectionPopupPhase.resolveCaptureOutcome(.saved(cardID: "rw-1", sourceTitle: "Antigravity"))
                == .init(nextPhase: .saved(offline: false), shouldPresentErrorHUD: false)
        )
        #expect(
            SelectionPopupPhase.resolveCaptureOutcome(.queuedOffline(cardID: "rw-offline"))
                == .init(nextPhase: .saved(offline: true), shouldPresentErrorHUD: false)
        )
        #expect(
            SelectionPopupPhase.resolveCaptureOutcome(.failed(.emptySelection))
                == .init(nextPhase: .hidden, shouldPresentErrorHUD: false)
        )
        #expect(
            SelectionPopupPhase.resolveCaptureOutcome(.ignoredBusy)
                == .init(nextPhase: .saving, shouldPresentErrorHUD: false)
        )
        #expect(
            SelectionPopupPhase.resolveCaptureOutcome(.failed(.ioError("Accessibility permission required")))
                == .init(nextPhase: .hidden, shouldPresentErrorHUD: true)
        )
    }

    @Test func multiMonitorVisibleFramePrioritizesSelectionRectAndIgnoresZeroReleasePoint() {
        let primary = (
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 835)
        )
        let external = (
            frame: CGRect(x: 1440, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1440, y: 30, width: 2560, height: 1385)
        )
        let screens = [primary, external]

        let resolvedFromSelection = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: CGRect(x: 1600, y: 600, width: 240, height: 24),
            releasePoint: CGPoint(x: 1435, y: 600),
            screens: screens,
            mainVisibleFrame: primary.visibleFrame
        )
        #expect(resolvedFromSelection == external.visibleFrame)

        let resolvedIgnoringZeroRelease = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: nil,
            releasePoint: .zero,
            screens: screens,
            mainVisibleFrame: external.visibleFrame
        )
        #expect(resolvedIgnoringZeroRelease == external.visibleFrame)

        let resolvedFromNonZeroRelease = SelectionPopupLayout.preferredVisibleFrame(
            selectionRect: nil,
            releasePoint: CGPoint(x: 200, y: 300),
            screens: screens,
            mainVisibleFrame: external.visibleFrame
        )
        #expect(resolvedFromNonZeroRelease == primary.visibleFrame)
    }

    @Test func antigravityWebAreaClassificationAcceptsLoopbackConversationsAndChildFramesWhileRejectingExternalWebviews() {
        let uuid = "f7ecea74-ad04-4857-9e98-9468ba725e79"
        #expect(AntigravityWebAreaClassification.classify(rawURLString: "http://127.0.0.1:49807/c/\(uuid)") == .conversation)
        #expect(AntigravityWebAreaClassification.classify(rawURLString: "https://127.0.0.1:8443/c/\(uuid)/?project=test") == .conversation)
        #expect(AntigravityWebAreaClassification.classify(rawURLString: "about:blank") == .childFrame)
        #expect(AntigravityWebAreaClassification.classify(rawURLString: "about:srcdoc") == .childFrame)
        #expect(AntigravityWebAreaClassification.classify(rawURLString: "data:text/html,<p>frame</p>") == .childFrame)

        let disallowed: [String?] = [
            nil,
            "",
            "https://linear.app/team/issue/RW-14",
            "https://github.com/semantic-craft/coding-rewind/pull/14",
            "http://localhost:3000/c/\(uuid)",
            "http://127.0.0.1:49807/settings",
            "vscode-webview://1234/index.html",
            "file:///Users/dev/index.html"
        ]
        for raw in disallowed {
            #expect(AntigravityWebAreaClassification.classify(rawURLString: raw) == .disallowed)
        }
    }

    @Test @MainActor func savedPopupRendersUnifiedSyncTerminologyAndAlignedShadowOutsetGeometry() throws {
        #expect(SelectionPopupPhase.ready(shortcutHint: nil).labelText == "暂存")
        #expect(SelectionPopupPhase.saving.labelText == "暂存中…")
        #expect(SelectionPopupPhase.saved(offline: false).labelText == "已同步")
        #expect(SelectionPopupPhase.saved(offline: true).labelText == "待同步")
        #expect(SelectionPopupPhase.ready(shortcutHint: nil).labelText(in: .en) == "Stash")
        #expect(SelectionPopupPhase.saving.labelText(in: .en) == "Stashing…")
        #expect(SelectionPopupPhase.saved(offline: false).labelText(in: .en) == "Synced")
        #expect(SelectionPopupPhase.saved(offline: true).labelText(in: .en) == "Pending Sync")

        let panel = SelectionPopupPanel()
        defer { panel.orderOut(nil) }
        #expect(!panel.hasShadow)

        let selectionRect = CGRect(x: 200, y: 200, width: 120, height: 22)
        let releasePoint = CGPoint(x: 260, y: 210)
        let phases: [SelectionPopupPhase] = [
            .ready(shortcutHint: nil),
            .ready(shortcutHint: "⌃⌥⇧⌘S"),
            .saving,
            .saved(offline: false),
            .saved(offline: true)
        ]

        let placements: [SelectionPopupLayout.VerticalPlacement] = [.above, .below]
        for language in [AppLanguage.zhHans, .en] {
            for placement in placements {
                for phase in phases {
                    var stashCount = 0
                    var toggleCount = 0
                    panel.render(
                        phase: phase,
                        language: language,
                        selectionRect: selectionRect,
                        releasePoint: releasePoint,
                        verticalPlacement: placement,
                        onStash: { stashCount += 1 },
                        onTogglePlacePopover: { toggleCount += 1 }
                    )
                    #expect(panel.isVisible)
                    #expect(panel.interactiveFrame.height == 26)
                    #expect(panel.frame.height == 42)
                    #expect(panel.interactiveFrame.width >= SelectionPopupStyleMetrics.minPillWidth)
                    let contentView = try #require(panel.contentView as? SelectionPopupView)
                    #expect(contentView.fittingSize.width - SelectionPopupStyleMetrics.shadowOutset * 2 >= SelectionPopupStyleMetrics.minPillWidth)
                    #expect(panel.frame.width == panel.interactiveFrame.width + SelectionPopupStyleMetrics.shadowOutset * 2)

                    let isInteractivePhase = if case .ready = phase { true } else { false }
                    let stash = try #require(contentView.control(NSButton.self, identifiedBy: AXID.SelectionPopup.stash))
                    #expect(stash.accessibilityLabel() == phase.labelText(in: language))
                    #expect(stash.isEnabled == isInteractivePhase)
                    #expect(stash.accessibilityPerformPress() == isInteractivePhase)
                    #expect(stashCount == (isInteractivePhase ? 1 : 0))

                    let badge = contentView.control(NSButton.self, identifiedBy: AXID.SelectionPopup.placeBadge)
                    if isInteractivePhase {
                        let button = try #require(badge)
                        #expect(button.accessibilityPerformPress())
                        #expect(toggleCount == 1)
                    } else {
                        #expect(badge == nil)
                    }
                    let shadowPoint = CGPoint(x: panel.frame.minX + 4, y: panel.frame.midY)
                    let centerPoint = CGPoint(x: panel.interactiveFrame.midX, y: panel.interactiveFrame.midY)

                    panel.updateMousePassthrough(mouseLocation: shadowPoint, isInteractivePhase: isInteractivePhase)
                    #expect(panel.ignoresMouseEvents)

                    panel.updateMousePassthrough(mouseLocation: centerPoint, isInteractivePhase: isInteractivePhase)
                    #expect(panel.ignoresMouseEvents == !isInteractivePhase)

                    let expectedVisible = SelectionPopupLayout.preferredVisibleFrame(
                        selectionRect: selectionRect,
                        releasePoint: releasePoint,
                        screens: NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) },
                        mainVisibleFrame: NSScreen.main?.visibleFrame
                    )
                    let expectedOrigin = SelectionPopupLayout.panelOrigin(
                        panelSize: panel.interactiveFrame.size,
                        selectionRect: selectionRect,
                        releasePoint: releasePoint,
                        visibleFrame: expectedVisible,
                        verticalPlacement: placement
                    )
                    #expect(panel.interactiveFrame.origin == expectedOrigin)
                }
            }
        }
    }

    @Test func hostPolicyCoversRecommendedAppsAllAppsAndVerticalPlacement() {
        // .recommendedApps covers ChatGPT, Antigravity, Gemini, and common reading/chat apps
        for bundleID in [
            "com.openai.codex",
            "com.openai.chat",
            "com.google.antigravity",
            "com.google.GeminiMacOS",
            "com.anthropic.claudefordesktop",
            "notion.id",
            "com.apple.Preview",
            "com.tinyspeck.slackmacgap",
            "org.zotero.zotero"
        ] {
            #expect(SelectionPopupHostPolicy.isEligible(bundleIdentifier: bundleID, scope: .recommendedApps))
            #expect(SelectionPopupHostPolicy.isEligible(bundleIdentifier: bundleID, scope: .allApps))
        }

        // Always excluded across BOTH scopes: DSH, web-clipper browsers, self
        for alwaysExcluded in [
            nil,
            "",
            "com.deepseek.dsh",
            "dev.codingrewind.app",
            "dev.codingrewind.app.qa",
            "com.google.Chrome",
            "com.apple.Safari",
            "company.thebrowser.Browser",
            "com.brave.Browser",
            "org.mozilla.firefox"
        ] {
            #expect(!SelectionPopupHostPolicy.isEligible(bundleIdentifier: alwaysExcluded, scope: .recommendedApps))
            #expect(!SelectionPopupHostPolicy.isEligible(bundleIdentifier: alwaysExcluded, scope: .allApps))
        }

        // Unlisted generic reading app: excluded in .recommendedApps, eligible in .allApps
        #expect(!SelectionPopupHostPolicy.isEligible(bundleIdentifier: "com.example.PaperReader", scope: .recommendedApps))
        #expect(SelectionPopupHostPolicy.isEligible(bundleIdentifier: "com.example.PaperReader", scope: .allApps))

        // IDEs, terminals, and password managers excluded even in .allApps
        for excludedInAllApps in [
            "com.apple.dt.Xcode",
            "com.microsoft.VSCode",
            "com.todesktop.230313mzl4w4u92",
            "com.jetbrains.intellij",
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.apple.Passwords",
            "com.bitwarden.desktop",
            "org.keepassxc.keepassxc"
        ] {
            #expect(!SelectionPopupHostPolicy.isEligible(bundleIdentifier: excludedInAllApps, scope: .recommendedApps))
            #expect(!SelectionPopupHostPolicy.isEligible(bundleIdentifier: excludedInAllApps, scope: .allApps))
        }

        // Vertical placement preserves .below for ChatGPT and .above for all others
        #expect(SelectionPopupHostPolicy.preferredVerticalPlacement(for: "com.openai.codex") == .below)
        #expect(SelectionPopupHostPolicy.preferredVerticalPlacement(for: "com.openai.chat") == .below)
        #expect(SelectionPopupHostPolicy.preferredVerticalPlacement(for: "com.google.antigravity") == .above)
        #expect(SelectionPopupHostPolicy.preferredVerticalPlacement(for: "com.apple.Preview") == .above)
    }

    @Test func quickSelectionProbeDecouplesFromDOMClassesEnforcesExclusionsAndFallsBackBounds() {
        let markerRect = CGRect(x: 320, y: 420, width: 140, height: 20)
        let rangeRect = CGRect(x: 330, y: 400, width: 120, height: 18)

        let tree = InMemoryQuickProbeTree(root: .init(
            id: "window",
            role: kAXWindowRole,
            children: [
                // 1. Redesigned ChatGPT DOM (Paragraph-* instead of MarkdownRoot-*)
                .init(
                    id: "chatWebArea",
                    role: "AXWebArea",
                    markerSelectedText: "draft prompt",
                    markerBounds: markerRect,
                    children: [
                        .init(
                            id: "paragraph",
                            role: kAXGroupRole,
                            domClasses: ["Paragraph-new2026"],
                            children: [
                                .init(
                                    id: "chatProse",
                                    role: kAXStaticTextRole,
                                    selectedText: "Redesigned ChatGPT reply"
                                )
                            ]
                        ),
                        // Read-only cm-content code block (hasEditableAncestor=true in Chromium)
                        .init(
                            id: "codeBlock",
                            role: kAXTextAreaRole,
                            domClasses: ["cm-content"],
                            hasEditableAncestor: true,
                            children: [
                                .init(
                                    id: "codeLine",
                                    role: kAXStaticTextRole,
                                    selectedTextRangeLength: 16,
                                    hasEditableAncestor: true,
                                    rangeBounds: rangeRect
                                )
                            ]
                        ),
                        // Composer (ProseMirror) with active selection
                        .init(
                            id: "composer",
                            role: kAXTextAreaRole,
                            domClasses: ["ProseMirror"],
                            isValueSettable: true,
                            hasEditableAncestor: true,
                            children: [
                                .init(
                                    id: "composerText",
                                    role: kAXStaticTextRole,
                                    selectedText: "draft prompt",
                                    hasEditableAncestor: true
                                )
                            ]
                        ),
                        // Composer (ProseMirror) with empty caret (no selection)
                        .init(
                            id: "composerEmptyCaret",
                            role: kAXTextAreaRole,
                            domClasses: ["ProseMirror"],
                            selectedTextRangeLength: 0,
                            isValueSettable: true,
                            hasEditableAncestor: true
                        ),
                        // Outer non-editable wrapper around composer (e.g. user drags out of composer slightly)
                        .init(
                            id: "composerOuterGroup",
                            role: kAXGroupRole
                        ),
                        // Sidebar navigation
                        .init(
                            id: "nav",
                            role: kAXGroupRole,
                            subrole: "AXLandmarkNavigation",
                            children: [
                                .init(id: "navText", role: kAXStaticTextRole, selectedText: "Thread")
                            ]
                        )
                    ]
                ),
                // 2. Antigravity Artifact web area (no /c/<uuid> needed, marker-only selection)
                .init(
                    id: "artifactWebArea",
                    role: "AXWebArea",
                    markerSelectedText: "Artifact architecture note",
                    children: [
                        .init(id: "artifactText", role: kAXStaticTextRole)
                    ]
                ),
                // 3. Generic native reading app with range bounds only (no web area)
                .init(
                    id: "readOnlyTextArea",
                    role: kAXTextAreaRole,
                    selectedTextRangeLength: 24,
                    isValueSettable: false,
                    rangeBounds: rangeRect
                ),
                // 4. Generic native app with NO bounds -> immediate nil (mouseUp cursor fallback)
                .init(
                    id: "plainStaticText",
                    role: kAXStaticTextRole,
                    selectedText: "Plain text without AX bounds"
                ),
                // 5. Writable native text area, secure field, text field, combo box
                .init(
                    id: "writableTextArea",
                    role: kAXTextAreaRole,
                    selectedText: "editing note",
                    isValueSettable: true
                ),
                .init(
                    id: "passwordField",
                    role: "AXSecureTextField",
                    selectedText: "s3cr3t"
                ),
                .init(
                    id: "subrolePassword",
                    role: kAXGroupRole,
                    subrole: "AXSecureTextFieldSubrole",
                    selectedText: "s3cr3t"
                ),
                .init(
                    id: "searchField",
                    role: kAXTextFieldRole,
                    selectedText: "query"
                ),
                .init(
                    id: "comboBox",
                    role: kAXComboBoxRole,
                    selectedText: "option"
                )
            ]
        ))

        // Foreign PID hitTest is always rejected
        #expect(
            AXQuickSelectionProbe.evaluate(
                hitUpOutcome: .foreignApplication,
                focused: tree.node("chatProse"),
                isPointerSample: true,
                primaryScreenHeight: 900,
                using: tree
            ) == nil
        )

        // Redesigned ChatGPT prose matches when focus sits in ProseMirror composer with empty caret
        let chatResult = AXQuickSelectionProbe.evaluate(
            hitUpOutcome: .element(tree.node("chatProse")),
            focused: tree.node("composerEmptyCaret"),
            isPointerSample: true,
            primaryScreenHeight: 900,
            using: tree
        )
        #expect(chatResult == .init(selectionRect: markerRect))

        // Dragging inside ProseMirror composer and releasing slightly outside onto a non-editable
        // outer AXGroup must NOT leak the composer's webArea selection as a conversation popup!
        let composerDragOut = AXQuickSelectionProbe.evaluate(
            hitUpOutcome: .element(tree.node("composerOuterGroup")),
            focused: tree.node("composerText"),
            isPointerSample: true,
            primaryScreenHeight: 900,
            using: tree
        )
        #expect(composerDragOut == nil)

        // Read-only cm-content code block is allowed despite hasEditableAncestor=true
        let codeResult = AXQuickSelectionProbe.evaluate(
            hitUpOutcome: .element(tree.node("codeLine")),
            focused: tree.node("codeBlock"),
            isPointerSample: true,
            primaryScreenHeight: 900,
            using: tree
        )
        #expect(codeResult == .init(selectionRect: markerRect))

        // Antigravity Artifact web area matches via AXSelectedTextMarkerRange without /c/<uuid>
        let artifactResult = AXQuickSelectionProbe.evaluate(
            hitUpOutcome: .element(tree.node("artifactText")),
            focused: nil,
            isPointerSample: true,
            primaryScreenHeight: 900,
            using: tree
        )
        #expect(artifactResult == .init(selectionRect: nil))

        // Read-only AXTextArea falls back to AXBoundsForRange when no marker bounds exist
        let readOnlyResult = AXQuickSelectionProbe.evaluate(
            hitUpOutcome: .element(tree.node("readOnlyTextArea")),
            focused: tree.node("readOnlyTextArea"),
            isPointerSample: true,
            primaryScreenHeight: 900,
            using: tree
        )
        #expect(readOnlyResult == .init(selectionRect: rangeRect))

        // Plain text without AX bounds succeeds with nil selectionRect (mouseUp fallback)
        let plainResult = AXQuickSelectionProbe.evaluate(
            hitUpOutcome: .element(tree.node("plainStaticText")),
            focused: nil,
            isPointerSample: true,
            primaryScreenHeight: 900,
            using: tree
        )
        #expect(plainResult == .init(selectionRect: nil))

        // Editable / secure / chrome nodes are strictly rejected
        for disallowedID in [
            "composerText",
            "navText",
            "writableTextArea",
            "passwordField",
            "subrolePassword",
            "searchField",
            "comboBox"
        ] {
            #expect(
                AXQuickSelectionProbe.evaluate(
                    hitUpOutcome: .element(tree.node(disallowedID)),
                    focused: tree.node(disallowedID),
                    isPointerSample: true,
                    primaryScreenHeight: 900,
                    using: tree
                ) == nil,
                "Expected \(disallowedID) to be rejected"
            )
        }
    }

    @Test func manualAccessibilityWarmupRunsOncePerPIDOffMainThread() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var warmedPIDs: [pid_t] = []
            var ranOffMainThread = false
            func record(pid: pid_t, isMainThread: Bool) {
                lock.lock()
                warmedPIDs.append(pid)
                if !isMainThread { ranOffMainThread = true }
                lock.unlock()
            }
            func snapshot() -> ([pid_t], Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (warmedPIDs, ranOffMainThread)
            }
        }

        let counter = Counter()
        let queue = DispatchQueue(label: "dev.codingrewind.tests.warmup")
        let warmup = AXManualAccessibilityWarmup(
            queue: queue,
            isTrustedProvider: { true },
            isElectronProcessProvider: { _, bundle in
                bundle == "com.openai.codex" || bundle == "com.google.antigravity"
            },
            performWarmup: { pid in
                counter.record(pid: pid, isMainThread: Thread.isMainThread)
            }
        )

        #expect(warmup.warmUpIfNeeded(pid: 4242, bundleIdentifier: "com.openai.codex"))
        // Repeated activation / calls for same PID are deduplicated.
        #expect(!warmup.warmUpIfNeeded(pid: 4242, bundleIdentifier: "com.openai.codex"))
        #expect(warmup.hasWarmedUp(pid: 4242))
        // Non-Electron app does not run Electron warmup action.
        #expect(warmup.warmUpIfNeeded(pid: 5151, bundleIdentifier: "com.apple.Preview"))
        // Distinct Electron PID warms up once.
        #expect(warmup.warmUpIfNeeded(pid: 6262, bundleIdentifier: "com.google.antigravity"))

        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
        let (warmed, ranOffMain) = counter.snapshot()
        #expect(warmed == [4242, 6262])
        #expect(ranOffMain)

        warmup.reset()
        #expect(!warmup.hasWarmedUp(pid: 4242))
    }

    @Test func popoverOriginAlignsBelowCapsuleAndFlipsAboveNearBottomEdge() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let popoverSize = CGSize(width: 232, height: 180)

        let normalCapsule = CGRect(x: 500, y: 500, width: 140, height: 26)
        let belowOrigin = SelectionPopupLayout.popoverOrigin(
            popoverSize: popoverSize,
            capsuleInteractiveFrame: normalCapsule,
            visibleFrame: visibleFrame
        )
        #expect(belowOrigin.y == normalCapsule.minY - popoverSize.height - SelectionPopupStyleMetrics.placePopoverGap)
        #expect(belowOrigin.x == normalCapsule.maxX - popoverSize.width)

        let bottomCapsule = CGRect(x: 500, y: 60, width: 140, height: 26)
        let flippedOrigin = SelectionPopupLayout.popoverOrigin(
            popoverSize: popoverSize,
            capsuleInteractiveFrame: bottomCapsule,
            visibleFrame: visibleFrame
        )
        #expect(flippedOrigin.y == bottomCapsule.maxY + SelectionPopupStyleMetrics.placePopoverGap)
    }

    @Test @MainActor func placePopoverFitsCreateRowAndFailureWithoutMovingAnchor() async throws {
        enum Offline: Error { case disconnected }
        let panel = SelectionPlacePopoverPanel()
        defer { panel.dismiss() }
        let screen = try #require(NSScreen.main).visibleFrame
        let anchor = NSRect(x: screen.midX, y: screen.minY + 20, width: 165, height: 30)
        var attempts: [String] = []
        panel.present(anchoredTo: anchor, places: [], currentPlace: nil, language: .en,
                      onSelect: { _ in Issue.record("Failed creation selected a place") },
                      onCreate: { title in
                          attempts.append(title)
                          throw Offline.disconnected
                      }, onDismiss: { Issue.record("Failed creation dismissed the popover") })
        let root = try #require(panel.contentView as? SelectionPlacePopoverView)
        let initial = panel.interactiveFrame
        #expect(editTextField(root.search, in: panel, value: "New project"))
        try #require(try await waitForState(timeout: 1) { panel.interactiveFrame.height != initial.height })
        let creating = panel.interactiveFrame
        #expect(creating.height > initial.height)
        let create = try #require(root.control(NSButton.self, identifiedBy: AXID.SelectionPopup.placeCreate))
        #expect(create.accessibilityPerformPress())
        try #require(try await waitForState(timeout: 1) { panel.model.errorMessage != nil && panel.interactiveFrame.height != creating.height })
        #expect(attempts == ["New project"])
        #expect(panel.model.errorMessage == Offline.disconnected.localizedDescription)
        #expect(panel.isVisible)
        #expect(panel.interactiveFrame.height > creating.height)
        #expect(panel.interactiveFrame.maxX == initial.maxX)
        #expect(panel.interactiveFrame.minY == initial.minY)
    }

    @Test @MainActor func placePopoverModelFiltersFuzzilySwitchesAutoAndCreatesProject() async throws {
        let paperRef = try #require(PlaceRef(tag: "project/paper-a"))
        let thesisRef = try #require(PlaceRef(tag: "project/thesis-notes"))
        let archivedRef = try #require(PlaceRef(tag: "project/old-archive"))
        let personRef = try #require(PlaceRef(tag: "person/alice"))
        let places = [
            PlaceRecord(ref: paperRef, title: "论文A", aliases: ["Paper A"]),
            PlaceRecord(ref: thesisRef, title: "Thesis Notes"),
            PlaceRecord(ref: archivedRef, title: "Archived Project", archived: true),
            PlaceRecord(ref: personRef, title: "Alice")
        ]

        var selectedHistory: [PlaceRef?] = []
        var dismissCount = 0
        var createdTitles: [String] = []
        let createdRef = try #require(PlaceRef(tag: "project/new-study"))

        let model = SelectionPlacePopoverModel()
        model.configure(
            places: places,
            currentPlace: paperRef,
            language: .zhHans,
            onSelect: { selectedHistory.append($0) },
            onCreate: { title in
                createdTitles.append(title)
                return PlaceRecord(ref: createdRef, title: title)
            },
            onDismiss: { dismissCount += 1 }
        )

        // Excludes archived and person places; starts with .auto + active places
        #expect(model.activePlaces.map(\.ref) == [paperRef, thesisRef])
        #expect(model.rows.first == .auto)
        #expect(model.highlightedIndex == 1) // paperRef highlighted initially
        #expect(!model.canCreatePlace)

        // Fuzzy query with exact match hides "+ 新建项目"
        model.query = "论文A"
        #expect(model.filteredPlaces.map(\.ref) == [paperRef])
        #expect(model.hasExactMatch)
        #expect(!model.canCreatePlace)

        // Query without exact match shows "+ 新建项目" and highlights it when no fuzzy hits
        model.query = "New Study"
        #expect(model.filteredPlaces.isEmpty)
        #expect(!model.hasExactMatch)
        #expect(model.canCreatePlace)
        #expect(model.rows == [.auto, .create("New Study")])
        #expect(model.highlightedIndex == 1)

        let created = await model.createAndSelectCurrentQuery()
        #expect(created?.ref == createdRef)
        #expect(createdTitles == ["New Study"])
        #expect(selectedHistory == [createdRef])
        #expect(dismissCount == 1)

        // Selecting Auto clears defaultPlace
        model.selectAuto()
        #expect(selectedHistory == [createdRef, nil])
        #expect(dismissCount == 2)

        // Error path keeps errorMessage visible and does not dismiss
        enum SampleError: LocalizedError {
            case offline
            var errorDescription: String? { "Offline: cannot create place" }
        }
        let failingModel = SelectionPlacePopoverModel()
        var failDismissed = false
        failingModel.configure(
            places: places,
            currentPlace: nil,
            language: .en,
            onSelect: { _ in },
            onCreate: { _ in throw SampleError.offline },
            onDismiss: { failDismissed = true }
        )
        failingModel.query = "Offline Project"
        let failed = await failingModel.createAndSelectCurrentQuery()
        #expect(failed == nil)
        #expect(failingModel.errorMessage == "Offline: cannot create place")
        #expect(!failDismissed)
    }
}

private struct InMemoryQuickProbeNode: Hashable, Sendable {
    let id: String
}

private struct InMemoryQuickProbeTree: AXQuickProbeReading {
    struct Spec {
        let id: String
        let role: String?
        let subrole: String?
        let domClasses: [String]
        let selectedText: String?
        let selectedTextRangeLength: Int?
        let markerSelectedText: String?
        let isValueSettable: Bool
        let hasEditableAncestor: Bool
        let markerBounds: CGRect?
        let rangeBounds: CGRect?
        let children: [Spec]

        init(
            id: String,
            role: String? = nil,
            subrole: String? = nil,
            domClasses: [String] = [],
            selectedText: String? = nil,
            selectedTextRangeLength: Int? = nil,
            markerSelectedText: String? = nil,
            isValueSettable: Bool = false,
            hasEditableAncestor: Bool = false,
            markerBounds: CGRect? = nil,
            rangeBounds: CGRect? = nil,
            children: [Spec] = []
        ) {
            self.id = id
            self.role = role
            self.subrole = subrole
            self.domClasses = domClasses
            self.selectedText = selectedText
            self.selectedTextRangeLength = selectedTextRangeLength
            self.markerSelectedText = markerSelectedText
            self.isValueSettable = isValueSettable
            self.hasEditableAncestor = hasEditableAncestor
            self.markerBounds = markerBounds
            self.rangeBounds = rangeBounds
            self.children = children
        }
    }

    private struct Record {
        let spec: Spec
        let parent: InMemoryQuickProbeNode?
    }

    private let records: [InMemoryQuickProbeNode: Record]

    init(root: Spec) {
        var map: [InMemoryQuickProbeNode: Record] = [:]
        func insert(_ spec: Spec, parent: InMemoryQuickProbeNode?) {
            let node = InMemoryQuickProbeNode(id: spec.id)
            map[node] = Record(spec: spec, parent: parent)
            for child in spec.children {
                insert(child, parent: node)
            }
        }
        insert(root, parent: nil)
        self.records = map
    }

    func node(_ id: String) -> InMemoryQuickProbeNode {
        let n = InMemoryQuickProbeNode(id: id)
        precondition(records[n] != nil, "Unknown quick-probe node id: \(id)")
        return n
    }

    func nodesEqual(_ lhs: InMemoryQuickProbeNode, _ rhs: InMemoryQuickProbeNode) -> Bool { lhs == rhs }
    func parent(of node: InMemoryQuickProbeNode) -> InMemoryQuickProbeNode? { records[node]?.parent }
    func role(of node: InMemoryQuickProbeNode) -> String? { records[node]?.spec.role }
    func subrole(of node: InMemoryQuickProbeNode) -> String? { records[node]?.spec.subrole }
    func domClasses(of node: InMemoryQuickProbeNode) -> [String] { records[node]?.spec.domClasses ?? [] }
    func selectedText(of node: InMemoryQuickProbeNode) -> String? { records[node]?.spec.selectedText }
    func selectedTextRangeLength(of node: InMemoryQuickProbeNode) -> Int? { records[node]?.spec.selectedTextRangeLength }
    func markerSelectedText(of node: InMemoryQuickProbeNode) -> String? { records[node]?.spec.markerSelectedText }
    func isValueSettable(of node: InMemoryQuickProbeNode) -> Bool { records[node]?.spec.isValueSettable ?? false }
    func hasEditableAncestor(of node: InMemoryQuickProbeNode) -> Bool { records[node]?.spec.hasEditableAncestor ?? false }
    func markerSelectionBounds(of node: InMemoryQuickProbeNode, primaryScreenHeight: CGFloat) -> CGRect? {
        records[node]?.spec.markerBounds
    }
    func rangeSelectionBounds(of node: InMemoryQuickProbeNode, primaryScreenHeight: CGFloat) -> CGRect? {
        records[node]?.spec.rangeBounds
    }
}

extension AppShortcutsTests {
    @MainActor
    private final class PopupTestState {
        var frontmost: (pid: pid_t, bundleIdentifier: String?)?
        var mouseLocation: CGPoint = CGPoint(x: 500, y: 500)
        var pressedButtons: Int = 0
        var probes: [(sample: SelectionGestureEvaluator.Sample, pid: pid_t, bundleID: String)] = []

        init(frontmost: (pid: pid_t, bundleIdentifier: String?)?) {
            self.frontmost = frontmost
        }
    }

    @Test func idleSelectionPopupTests() async throws {
        var rollback = false
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }
        let monitor = RecordingSelectionEventMonitor()
        let probed = TestSignal()
        var orderOuts = 0
        let controller = SelectionPopupController(
            appearance: appearance, shortcuts: shortcuts,
            onTriggerCapture: { .ignoredBusy }, onPresentErrorHUD: {},
            eventMonitor: monitor, usesLegacyWatchers: { rollback },
            orderOutPanel: { panel in
                orderOuts += 1
                panel.orderOut(nil)
            },
            frontmostApplicationProvider: { (707, "com.openai.codex") },
            mouseLocationProvider: { .zero }, topWindowNumberProvider: { _ in 0 },
            quickProbeRunner: { _, _, _, _ in
                probed.signal()
                return AXQuickSelectionProbe.Result(selectionRect: nil)
            }
        )
        controller.start()
        defer { controller.stop() }

        let hidden: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyUp]
        let full = hidden.union([.scrollWheel, .keyDown, .rightMouseDown, .otherMouseDown])
        let scroll = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                         wheel1: -10, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 1,
                                            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        func arrow(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 1,
                                          windowNumber: 0, context: nil, characters: "\u{F702}",
                                          charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123))
        }
        let dismissals = try [scroll, arrow(.keyDown), mouse(.leftMouseDown), mouse(.rightMouseDown), mouse(.otherMouseDown)]
        #expect(monitor.activeGlobalMonitors.map(\.mask) == [hidden])
        for event in dismissals { monitor.dispatchGlobal(event) }
        monitor.dispatchGlobal(try mouse(.leftMouseUp))
        monitor.dispatchGlobal(try arrow(.keyUp))
        #expect(controller.probeTask == nil)
        controller.hideImmediately()
        monitor.lastInput.removeAll()
        monitor.dispatchGlobal(try arrow(.keyUp, .shift))
        let probe = try #require(controller.probeTask)
        await probe.value
        #expect(await probed.wait(timeout: 1))
        #expect(controller.probeTask == nil)
        #expect(monitor.activeGlobalMonitors.map(\.mask) == [hidden])
        #expect(controller.loadedPanel == nil)
        #expect(orderOuts == 0)

        for (index, event) in dismissals.enumerated() {
            controller.showForTesting(anchorPID: 707)
            #expect(controller.isVisible)
            #expect(monitor.activeGlobalMonitors.contains { $0.mask == full })
            monitor.dispatchGlobal(event)
            #expect(controller.phase == .hidden)
            #expect(controller.loadedPanel?.isVisible == false)
            #expect(monitor.activeGlobalMonitors.map(\.mask) == [hidden])
            monitor.dispatchGlobal(event)
            controller.hideImmediately()
            #expect(orderOuts == index + 1)
        }

        rollback = true
        controller.handleApplicationActivation(activatedPID: 707, bundleIdentifier: "com.openai.codex")
        #expect(monitor.activeGlobalMonitors.map(\.mask) == [full])
        let before = orderOuts
        monitor.dispatchGlobal(try arrow(.keyDown))
        monitor.dispatchGlobal(try mouse(.leftMouseDown))
        #expect(orderOuts == before + 2)
        rollback = false
        controller.handleApplicationActivation(activatedPID: 707, bundleIdentifier: "com.openai.codex")
        #expect(monitor.activeGlobalMonitors.map(\.mask) == [hidden])
    }

    @Test func selectionPopupMonitorsStayUninstalledWhileIdleAndScopeMouseMovedToInteractivePanelLifecycle() async throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }

        let spyMonitor = RecordingSelectionEventMonitor()
        let state = PopupTestState(frontmost: (101, "com.apple.dt.Xcode"))

        let controller = SelectionPopupController(
            appearance: appearance,
            shortcuts: shortcuts,
            onTriggerCapture: { .saved(cardID: "rw-1", sourceTitle: "ChatGPT") },
            onPresentErrorHUD: {},
            eventMonitor: spyMonitor,
            frontmostApplicationProvider: { state.frontmost }
        )
        defer { controller.stop() }

        controller.start()
        #expect(spyMonitor.activeGlobalMonitors.isEmpty)
        #expect(spyMonitor.activeLocalMonitors.isEmpty)
        #expect(!controller.hasHostGestureMonitor)
        #expect(!controller.hasVisibleMouseMoveMonitors)
        #expect(!controller.hasVisibleKeyMonitor)

        state.frontmost = (202, "com.openai.codex")
        controller.handleApplicationActivation(activatedPID: 202, bundleIdentifier: "com.openai.codex")
        #expect(controller.hasHostGestureMonitor)
        #expect(!controller.hasVisibleMouseMoveMonitors)
        #expect(!controller.hasVisibleKeyMonitor)
        #expect(spyMonitor.activeGlobalMonitors.count == 1)
        #expect(!spyMonitor.hasActiveMonitor(kind: .global, matching: .mouseMoved))
        #expect(!spyMonitor.hasActiveMonitor(kind: .local, matching: .mouseMoved))
        #expect(!spyMonitor.hasActiveMonitor(kind: .local, matching: .keyDown))

        controller.showForTesting(anchorPID: 202)
        #expect(controller.isVisible)
        #expect(controller.hasVisibleMouseMoveMonitors)
        #expect(controller.hasVisibleKeyMonitor)
        #expect(spyMonitor.hasActiveMonitor(kind: .global, matching: .mouseMoved))
        #expect(spyMonitor.hasActiveMonitor(kind: .local, matching: .mouseMoved))
        #expect(spyMonitor.hasActiveMonitor(kind: .local, matching: .keyDown))

        controller.beginSavingInPlace()
        #expect(controller.phase == .saving)
        #expect(!controller.hasVisibleMouseMoveMonitors)
        #expect(!controller.hasVisibleKeyMonitor)
        #expect(!spyMonitor.hasActiveMonitor(kind: .global, matching: .mouseMoved))
        #expect(!spyMonitor.hasActiveMonitor(kind: .local, matching: .mouseMoved))

        // Saving state survives scroll wheel and foreign activation while host monitor detaches on foreign app.
        if let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -10,
            wheel2: 0,
            wheel3: 0
        ).flatMap(NSEvent.init(cgEvent:)) {
            spyMonitor.dispatchGlobal(scrollEvent)
        }
        #expect(controller.phase == .saving)

        state.frontmost = (303, "com.google.Chrome")
        controller.handleApplicationActivation(activatedPID: 303, bundleIdentifier: "com.google.Chrome")
        #expect(controller.phase == .saving)
        #expect(!controller.hasHostGestureMonitor)

        controller.applyInPlaceCaptureOutcome(.saved(cardID: "rw-1", sourceTitle: "ChatGPT"))
        #expect(controller.phase == .saved(offline: false))
        #expect(!controller.hasVisibleMouseMoveMonitors)
        #expect(controller.hasVisibleKeyMonitor)

        controller.hideImmediately()
        #expect(!controller.isVisible)
        #expect(!controller.hasVisibleMouseMoveMonitors)
        #expect(!controller.hasVisibleKeyMonitor)
        #expect(spyMonitor.activeGlobalMonitors.isEmpty)
        #expect(spyMonitor.activeLocalMonitors.isEmpty)

        // Toggling showsSelectionPopup off/on dynamically reconciles host gesture monitors from frontmost app.
        state.frontmost = (404, "com.google.antigravity")
        controller.handleApplicationActivation(activatedPID: 404, bundleIdentifier: "com.google.antigravity")
        #expect(controller.hasHostGestureMonitor)

        appearance.setShowsSelectionPopup(false)
        try #require(try await waitForState(timeout: 0.2) { !controller.hasHostGestureMonitor })
        #expect(!controller.hasHostGestureMonitor)
        #expect(spyMonitor.activeGlobalMonitors.isEmpty)
        #expect(spyMonitor.activeLocalMonitors.isEmpty)

        appearance.setShowsSelectionPopup(true)
        try #require(try await waitForState(timeout: 0.2) { controller.hasHostGestureMonitor })
        #expect(controller.hasHostGestureMonitor)
        #expect(!spyMonitor.hasActiveMonitor(kind: .global, matching: .mouseMoved))

        controller.stop()
        #expect(spyMonitor.activeGlobalMonitors.isEmpty)
        #expect(spyMonitor.activeLocalMonitors.isEmpty)
    }

    @Test func selectionGesturesDuringSavePreserveFeedback() async throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }
        let monitor = RecordingSelectionEventMonitor()
        let state = PopupTestState(frontmost: (505, "com.openai.codex"))
        let controller = SelectionPopupController(
            appearance: appearance, shortcuts: shortcuts,
            onTriggerCapture: { .ignoredBusy }, onPresentErrorHUD: {},
            eventMonitor: monitor, frontmostApplicationProvider: { state.frontmost },
            mouseLocationProvider: { state.mouseLocation }, topWindowNumberProvider: { _ in 0 },
            quickProbeRunner: { _, _, _, _ in
                .init(selectionRect: CGRect(x: 500, y: 500, width: 60, height: 20))
            }
        )
        controller.start()
        defer { controller.stop() }
        controller.showForTesting(anchorPID: 505)
        controller.beginSavingInPlace()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            state.mouseLocation.x += 30
            monitor.dispatchGlobal(try #require(NSEvent.mouseEvent(
                with: type, location: state.mouseLocation, modifierFlags: [], timestamp: 1,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )))
        }
        #expect(controller.currentMouseDownPointForTesting == nil)
        #expect(controller.probeTask == nil)
        monitor.dispatchGlobal(try #require(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: .shift, timestamp: 2, windowNumber: 0,
            context: nil, characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123
        )))
        #expect(controller.probeTask == nil)
        await controller.probeTask?.value
        #expect(controller.phase == .saving)
        controller.applyInPlaceCaptureOutcome(.saved(cardID: "rw-1", sourceTitle: "ChatGPT"))
        #expect(controller.phase == .saved(offline: false))
    }

    @Test func selectionPopupCrossWindowFirstClickAndDragSeedsMouseDownPointAndTriggersProbe() throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }

        let spyMonitor = RecordingSelectionEventMonitor()
        let state = PopupTestState(frontmost: (101, "com.apple.Terminal"))

        let controller = SelectionPopupController(
            appearance: appearance,
            shortcuts: shortcuts,
            onTriggerCapture: { .ignoredBusy },
            onPresentErrorHUD: {},
            eventMonitor: spyMonitor,
            frontmostApplicationProvider: { state.frontmost },
            mouseLocationProvider: { state.mouseLocation },
            pressedMouseButtonsProvider: { state.pressedButtons },
            modifierFlagsProvider: { [] },
            onAnyProbeTriggeredForTesting: { sample, pid, bundleID in
                state.probes.append((sample, pid, bundleID))
                return true
            }
        )
        defer { controller.stop() }

        controller.start()
        #expect(!controller.hasHostGestureMonitor)

        // Scenario A: leftMouseDown happened BEFORE didActivateApplicationNotification, so the first
        // event seen by our newly installed host monitor is leftMouseDragged.
        state.frontmost = (505, "com.openai.codex")
        state.pressedButtons = 0
        controller.handleApplicationActivation(activatedPID: 505, bundleIdentifier: "com.openai.codex")
        #expect(controller.hasHostGestureMonitor)
        #expect(controller.currentMouseDownPointForTesting == nil)

        state.mouseLocation = CGPoint(x: 500, y: 500)
        let dragStart = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 1,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        spyMonitor.dispatchGlobal(dragStart)
        #expect(controller.currentMouseDownPointForTesting == CGPoint(x: 500, y: 500))

        // Subsequent drag events must preserve the initially seeded anchor point.
        state.mouseLocation = CGPoint(x: 530, y: 500)
        let dragMid = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 2,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        spyMonitor.dispatchGlobal(dragMid)
        #expect(controller.currentMouseDownPointForTesting == CGPoint(x: 500, y: 500))

        state.mouseLocation = CGPoint(x: 560, y: 500)
        let dragEnd = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 3,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))
        spyMonitor.dispatchGlobal(dragEnd)

        #expect(state.probes.count == 1)
        #expect(state.probes[0].pid == 505)
        #expect(state.probes[0].bundleID == "com.openai.codex")
        #expect(state.probes[0].sample.mouseDownPoint == CGPoint(x: 500, y: 500))
        #expect(state.probes[0].sample.mouseUpPoint == CGPoint(x: 560, y: 500))
        #expect(state.probes[0].sample.dragDistance == 60)
        #expect(state.probes[0].sample.qualifies)

        // Scenario B: didActivateApplicationNotification fires while primary button is held down,
        // seeding mouseDownPoint immediately so even short remaining drags qualify while jittery clicks reject.
        state.frontmost = (101, "com.apple.Terminal")
        controller.handleApplicationActivation(activatedPID: 101, bundleIdentifier: "com.apple.Terminal")
        #expect(!controller.hasHostGestureMonitor)

        state.frontmost = (606, "com.google.GeminiMacOS")
        state.mouseLocation = CGPoint(x: 600, y: 500)
        state.pressedButtons = 1
        controller.handleApplicationActivation(activatedPID: 606, bundleIdentifier: "com.google.GeminiMacOS")
        #expect(controller.currentMouseDownPointForTesting == CGPoint(x: 600, y: 500))

        state.mouseLocation = CGPoint(x: 612, y: 500)
        state.pressedButtons = 0
        let shortDragEnd = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 4,
            windowNumber: 0,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 0
        ))
        spyMonitor.dispatchGlobal(shortDragEnd)
        #expect(state.probes.count == 2)
        #expect(state.probes[1].bundleID == "com.google.GeminiMacOS")
        #expect(state.probes[1].sample.dragDistance == 12)

        // Scenario C: Plain single click to activate unfocused window (2pt jitter) must NOT qualify.
        state.frontmost = (101, "com.apple.Terminal")
        controller.handleApplicationActivation(activatedPID: 101, bundleIdentifier: "com.apple.Terminal")
        state.frontmost = (606, "com.google.GeminiMacOS")
        state.mouseLocation = CGPoint(x: 700, y: 500)
        state.pressedButtons = 1
        controller.handleApplicationActivation(activatedPID: 606, bundleIdentifier: "com.google.GeminiMacOS")
        state.mouseLocation = CGPoint(x: 702, y: 501)
        state.pressedButtons = 0
        let jitterUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 5,
            windowNumber: 0,
            context: nil,
            eventNumber: 5,
            clickCount: 1,
            pressure: 0
        ))
        spyMonitor.dispatchGlobal(jitterUp)
        #expect(state.probes.count == 2)
    }

    @Test func selectionPopupStartInitializesHostMonitorImmediatelyWhenWhitelistedAppIsAlreadyFrontmost() {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }

        let spyMonitor = RecordingSelectionEventMonitor()
        let controller = SelectionPopupController(
            appearance: appearance,
            shortcuts: shortcuts,
            onTriggerCapture: { .ignoredBusy },
            onPresentErrorHUD: {},
            eventMonitor: spyMonitor,
            frontmostApplicationProvider: { (707, "com.google.antigravity") }
        )
        defer { controller.stop() }

        controller.start()
        #expect(controller.hasHostGestureMonitor)
        #expect(!controller.hasVisibleMouseMoveMonitors)
        #expect(!controller.hasVisibleKeyMonitor)
        #expect(!spyMonitor.hasActiveMonitor(kind: .global, matching: .mouseMoved))
        #expect(!spyMonitor.hasActiveMonitor(kind: .local, matching: .mouseMoved))
        #expect(!spyMonitor.hasActiveMonitor(kind: .local, matching: .keyDown))
    }

    @Test func selectionPopupRunsProbeOffMainThreadWithGenerationCancellationScopeSwitchAndInlinePlaceSwitch() async throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        appearance.setSelectionPopupScope(.recommendedApps)
        defer { appearance.setSelectionPopupScope(.recommendedApps) }

        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }

        final class ProbeTracker: @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0
            var ranOffMainThread = false
            func record(isMainThread: Bool) {
                lock.lock()
                callCount += 1
                if !isMainThread { ranOffMainThread = true }
                lock.unlock()
            }
            func snapshot() -> (Int, Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (callCount, ranOffMainThread)
            }
        }

        let tracker = ProbeTracker()
        let spyMonitor = RecordingSelectionEventMonitor()
        let state = PopupTestState(frontmost: (808, "com.example.PaperReader"))
        let placeA = PlaceRecord(ref: try #require(PlaceRef(tag: "project/paper-a")), title: "论文A")
        let placeB = PlaceRecord(ref: try #require(PlaceRef(tag: "project/paper-b")), title: "论文B")
        var currentPlace: PlaceRef? = nil
        var allPlaces = [placeA, placeB]

        let controller = SelectionPopupController(
            appearance: appearance,
            shortcuts: shortcuts,
            onTriggerCapture: { .saved(cardID: "rw-1", sourceTitle: "PaperReader") },
            onPresentErrorHUD: {},
            placesProvider: { allPlaces },
            currentPlaceProvider: { currentPlace },
            onSelectDefaultPlace: { currentPlace = $0 },
            onCreateAndSelectPlace: { title in
                let ref = try #require(PlaceRef(tag: "project/created-inline"))
                let record = PlaceRecord(ref: ref, title: title)
                allPlaces.append(record)
                return record
            },
            eventMonitor: spyMonitor,
            frontmostApplicationProvider: { state.frontmost },
            mouseLocationProvider: { state.mouseLocation },
            pressedMouseButtonsProvider: { state.pressedButtons },
            modifierFlagsProvider: { [] },
            quickProbeRunner: { _, _, _, _ in
                tracker.record(isMainThread: Thread.isMainThread)
                return AXQuickSelectionProbe.Result(selectionRect: nil)
            }
        )
        defer { controller.stop() }

        controller.start()
        // Unlisted app is NOT monitored in .recommendedApps
        #expect(!controller.hasHostGestureMonitor)

        // Switching scope to .allApps dynamically installs host gesture monitor
        appearance.setSelectionPopupScope(.allApps)
        try #require(try await waitForState(timeout: 0.25) { controller.hasHostGestureMonitor })
        #expect(controller.hasHostGestureMonitor)

        // Trigger mouseDown -> mouseUp drag to fire 20ms debounced background probe
        state.mouseLocation = CGPoint(x: 300, y: 400)
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 10,
            windowNumber: 0,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1
        ))
        spyMonitor.dispatchGlobal(down)

        state.mouseLocation = CGPoint(x: 420, y: 400)
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: state.mouseLocation,
            modifierFlags: [],
            timestamp: 11,
            windowNumber: 0,
            context: nil,
            eventNumber: 11,
            clickCount: 1,
            pressure: 0
        ))
        spyMonitor.dispatchGlobal(up)

        try #require(try await waitForState(timeout: 0.4) { controller.isVisible })
        #expect(controller.isVisible)
        let (count, offMain) = tracker.snapshot()
        #expect(count == 1)
        #expect(offMain)
        #expect(controller.resolvedPlaceBadgeTitleForTesting == nil)

        // Toggle inline project popover, switch to placeA, then create a new project inline
        controller.togglePlacePopover()
        #expect(controller.isPlacePopoverOpen)
        controller.placePopoverModelForTesting.selectPlace(placeA)
        #expect(!controller.isPlacePopoverOpen)
        #expect(currentPlace == placeA.ref)
        #expect(controller.resolvedPlaceBadgeTitleForTesting == "论文A")

        controller.togglePlacePopover()
        #expect(controller.isPlacePopoverOpen)
        controller.placePopoverModelForTesting.query = "新课题"
        let created = await controller.placePopoverModelForTesting.createAndSelectCurrentQuery()
        #expect(created?.title == "新课题")
        #expect(!controller.isPlacePopoverOpen)
        #expect(controller.resolvedPlaceBadgeTitleForTesting == "新课题")

        // Switching scope back to .recommendedApps detaches monitor for unlisted app
        appearance.setSelectionPopupScope(.recommendedApps)
        try #require(try await waitForState(timeout: 0.25) { !controller.hasHostGestureMonitor })
        #expect(!controller.hasHostGestureMonitor)
    }

    @Test(arguments: [CGEventType.rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown])
    func delayedSelectionPopupTests(input: CGEventType) async throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }
        let monitor = RecordingSelectionEventMonitor()
        var point = CGPoint(x: 100, y: 100)
        let controller = SelectionPopupController(
            appearance: appearance, shortcuts: shortcuts, onTriggerCapture: { .ignoredBusy }, onPresentErrorHUD: {},
            eventMonitor: monitor, usesLegacyWatchers: { false },
            frontmostApplicationProvider: { (707, "com.openai.codex") },
            mouseLocationProvider: { point }, topWindowNumberProvider: { _ in 0 },
            quickProbeRunner: { _, _, _, _ in Issue.record("Stale drag reached AX"); return nil }
        )
        controller.start()
        defer { controller.stop() }
        func send(_ type: NSEvent.EventType, at time: TimeInterval) throws {
            monitor.dispatchGlobal(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: time, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        try send(.leftMouseDown, at: 10)
        point.x += 20
        try send(.leftMouseDragged, at: 11)
        let interrupted = input == .rightMouseDown || input == .otherMouseDown
        monitor.lastInput[input] = interrupted ? 12 : 14
        try send(.leftMouseUp, at: 13)
        if interrupted { #expect(controller.probeTask == nil) }
        await controller.probeTask?.value
        #expect(controller.loadedPanel == nil)
        #expect(!monitor.hasActiveMonitor(kind: .global, matching: .keyDown))
    }

    @Test(arguments: [NSEvent.EventType.scrollWheel, .keyDown, .rightMouseDown, .otherMouseDown, .leftMouseDown, nil])
    func selectionPopupGenerationCancellationDropsStaleBackgroundProbeResult(input: NSEvent.EventType?) async throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        appearance.setSelectionPopupScope(.recommendedApps)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }

        let started = TestSignal()
        let release = DispatchSemaphore(value: 0)
        let spyMonitor = RecordingSelectionEventMonitor()
        let state = PopupTestState(frontmost: (909, "com.openai.codex"))

        let controller = SelectionPopupController(
            appearance: appearance,
            shortcuts: shortcuts,
            onTriggerCapture: { .ignoredBusy },
            onPresentErrorHUD: {},
            eventMonitor: spyMonitor,
            frontmostApplicationProvider: { state.frontmost },
            mouseLocationProvider: { state.mouseLocation },
            pressedMouseButtonsProvider: { state.pressedButtons },
            modifierFlagsProvider: { [] },
            topWindowNumberProvider: { _ in 0 },
            quickProbeRunner: { _, _, _, _ in
                started.signal()
                #expect(release.wait(timeout: .now() + .seconds(2)) == .success)
                return AXQuickSelectionProbe.Result(selectionRect: CGRect(x: 300, y: 400, width: 120, height: 22))
            }
        )
        defer { controller.stop() }

        controller.start()
        let initialPanel = controller.loadedPanel
        #expect((initialPanel != nil) == idleWatcherOptimizationDisabled())
        func mouse(_ type: NSEvent.EventType, at timestamp: TimeInterval) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: state.mouseLocation, modifierFlags: [],
                                            timestamp: timestamp, windowNumber: 0, context: nil, eventNumber: 20,
                                            clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        state.mouseLocation = CGPoint(x: 300, y: 400)
        spyMonitor.dispatchGlobal(try mouse(.leftMouseDown, at: 20))
        state.mouseLocation = CGPoint(x: 410, y: 400)
        spyMonitor.dispatchGlobal(try mouse(.leftMouseUp, at: 21))

        // Wait until the background probe has started running on the serial AX queue
        try #require(await started.wait(timeout: 0.6))
        let probe = try #require(controller.probeTask)

        if let input {
            let event: NSEvent
            switch input {
            case .scrollWheel:
                let scroll = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                                  wheel1: -10, wheel2: 0, wheel3: 0))
                scroll.timestamp = 22_000_000_000
                event = try #require(NSEvent(cgEvent: scroll))
            case .keyDown:
                event = try #require(NSEvent.keyEvent(with: input, location: .zero, modifierFlags: [], timestamp: 23,
                                                      windowNumber: 0, context: nil, characters: "a",
                                                      charactersIgnoringModifiers: "a", isARepeat: true, keyCode: 0))
            default:
                event = try mouse(input, at: 22)
            }
            spyMonitor.dispatchGlobal(event)
        }
        release.signal()
        await probe.value
        if input == nil {
            #expect(controller.isVisible)
        } else {
            #expect(controller.phase == .hidden)
            #expect(!controller.isVisible)
            #expect(controller.loadedPanel === initialPanel)
        }
    }

    @Test func settingsCapturePageExposesScopePickerAndChatGPTBacklinkToggle() async throws {
        let getEnhanced = Selector(("accessibilityEnhancedUserInterfaceAttribute"))
        let setEnhanced = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
        let wasEnhanced = (NSApplication.shared.responds(to: getEnhanced)
            ? (NSApplication.shared.perform(getEnhanced)?.takeUnretainedValue() as? NSNumber)?.boolValue
            : nil) ?? false
        if NSApplication.shared.responds(to: setEnhanced) {
            _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: true))
        }
        defer {
            if NSApplication.shared.responds(to: setEnhanced) {
                _ = NSApplication.shared.perform(setEnhanced, with: NSNumber(value: wasEnhanced))
            }
        }

        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".test-data/settings-capture-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = try StoragePaths(
            dataDirectoryURL: dir.appendingPathComponent("Data", isDirectory: true),
            antigravityConfigDirectoryURL: dir.appendingPathComponent("Config", isDirectory: true)
        )
        let env = [
            StoragePaths.qaEnvironmentKey: "1",
            KeychainTokenStore.disableKeychainFallbackEnvironmentKey: "1"
        ]
        struct DummyCapturer: SelectionCapturing {
            func captureFrontmostSelection() async throws -> CapturedSelection {
                throw RewindError.emptySelection
            }
        }
        let coord = try AppCoordinator(paths: paths, environment: env, capturer: DummyCapturer(), language: .zhHans)
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        let shortcuts = AppShortcuts(language: .zhHans) { _ in }
        defer { shortcuts.stop() }

        let nav = SettingsNavigationModel(selectedPage: .capture)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsLayout.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = SettingsRootView(
            coordinator: coord,
            appearance: appearance,
            shortcuts: shortcuts,
            permissionState: AccessibilityPermissionState { true },
            navigationModel: nav,
            onCommand: { _ in },
            onClose: { window.orderOut(nil) }
        )
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await flushAppKitUpdates()

        func collectIDs(in node: Any) -> Set<String> {
            var visited: Set<ObjectIdentifier> = []
            var ids: Set<String> = []
            func walk(_ current: Any) {
                let obj = current as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                if let el = current as? any NSAccessibilityProtocol {
                    if let id = el.accessibilityIdentifier(), !id.isEmpty { ids.insert(id) }
                    for child in el.accessibilityChildren() ?? [] { walk(child) }
                } else if let children = obj.accessibilityChildren?() {
                    if let id = obj.accessibilityIdentifier?(), !id.isEmpty { ids.insert(id) }
                    for child in children { walk(child) }
                }
                if let win = current as? NSWindow, let cv = win.contentView {
                    walk(cv)
                }
            }
            walk(node)
            return ids
        }

        let ids = collectIDs(in: window)
        #expect(ids.contains(AXID.Settings.selectionPopup))
        #expect(ids.contains(AXID.Settings.selectionPopupScope))
        #expect(ids.contains(AXID.Settings.chatGPTWebBacklink))

        let root = try #require(window.contentView as? SettingsRootView)
        let original = appearance.showsSelectionPopup
        defer { appearance.setShowsSelectionPopup(original) }
        for enabled in [false, true] {
            let toggle = try #require(root.control(NSSwitch.self, identifiedBy: AXID.Settings.selectionPopup))
            toggle.state = enabled ? .on : .off
            #expect(toggle.sendAction(toggle.action, to: toggle.target))
            #expect(appearance.showsSelectionPopup == enabled)
            try await flushAppKitUpdates()
            let picker = try #require(root.control(NSPopUpButton.self, identifiedBy: AXID.Settings.selectionPopupScope))
            #expect(picker.isEnabled == enabled)
        }
    }

    @Test func selectionPopupDoesNotSuppressWhenOwnWindowIsOccludedBehindFrontmostHost() async throws {
        let appearance = AppAppearancePreferences(defaults: Self.defaults, applyPolicy: { _ in true })
        appearance.setShowsSelectionPopup(true)
        let shortcuts = AppShortcuts { _ in }
        defer { shortcuts.stop() }

        let spyMonitor = RecordingSelectionEventMonitor()
        let state = PopupTestState(frontmost: (303, "com.openai.codex"))
        let occludedWindow = NSWindow(
            contentRect: NSRect(x: 400, y: 400, width: 600, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        occludedWindow.orderFrontRegardless()
        defer { occludedWindow.orderOut(nil) }

        @MainActor final class TopWindowBox {
            var windowNumber: Int
            init(_ windowNumber: Int) { self.windowNumber = windowNumber }
        }
        let topWindowBox = TopWindowBox(occludedWindow.windowNumber + 999) // ChatGPT window is on top
        let controller = SelectionPopupController(
            appearance: appearance,
            shortcuts: shortcuts,
            onTriggerCapture: { .saved(cardID: "rw-1", sourceTitle: "ChatGPT") },
            onPresentErrorHUD: {},
            eventMonitor: spyMonitor,
            frontmostApplicationProvider: { state.frontmost },
            mouseLocationProvider: { state.mouseLocation },
            topWindowNumberProvider: { _ in topWindowBox.windowNumber },
            onAnyProbeTriggeredForTesting: { sample, pid, bundleID in
                state.probes.append((sample, pid, bundleID))
                return true
            }
        )
        defer { controller.stop() }
        controller.start()

        func makeMouseEvent(_ type: NSEvent.EventType, at point: CGPoint, timestamp: TimeInterval) throws -> NSEvent {
            let event = try #require(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: timestamp,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
            return event
        }

        // 1. Background Settings/Library window occluded behind ChatGPT must NOT suppress popup.
        state.mouseLocation = CGPoint(x: 500, y: 500)
        spyMonitor.dispatchGlobal(try makeMouseEvent(.leftMouseDown, at: state.mouseLocation, timestamp: 1))
        state.mouseLocation = CGPoint(x: 620, y: 500)
        spyMonitor.dispatchGlobal(try makeMouseEvent(.leftMouseDragged, at: state.mouseLocation, timestamp: 1.05))
        spyMonitor.dispatchGlobal(try makeMouseEvent(.leftMouseUp, at: state.mouseLocation, timestamp: 1.1))
        #expect(state.probes.count == 1)

        // 2. When our own window IS truly topmost at release point, suppress popup.
        topWindowBox.windowNumber = occludedWindow.windowNumber
        state.mouseLocation = CGPoint(x: 500, y: 500)
        spyMonitor.dispatchGlobal(try makeMouseEvent(.leftMouseDown, at: state.mouseLocation, timestamp: 2))
        state.mouseLocation = CGPoint(x: 620, y: 500)
        spyMonitor.dispatchGlobal(try makeMouseEvent(.leftMouseDragged, at: state.mouseLocation, timestamp: 2.05))
        spyMonitor.dispatchGlobal(try makeMouseEvent(.leftMouseUp, at: state.mouseLocation, timestamp: 2.1))
        #expect(state.probes.count == 1)
    }
}

@MainActor
private final class RecordingSelectionEventMonitor: SelectionEventMonitoring {
    enum Kind: Equatable {
        case global
        case local
    }

    final class Token {
        let kind: Kind
        let mask: NSEvent.EventTypeMask
        let handler: @MainActor (NSEvent) -> Void

        init(kind: Kind, mask: NSEvent.EventTypeMask, handler: @escaping @MainActor (NSEvent) -> Void) {
            self.kind = kind
            self.mask = mask
            self.handler = handler
        }
    }

    private(set) var activeTokens: [Token] = []
    var lastInput: [CGEventType: TimeInterval] = [:]

    func lastEventTime(_ type: CGEventType) -> TimeInterval { lastInput[type, default: 0] }

    var activeGlobalMonitors: [Token] { activeTokens.filter { $0.kind == .global } }
    var activeLocalMonitors: [Token] { activeTokens.filter { $0.kind == .local } }

    func hasActiveMonitor(kind: Kind, matching eventType: NSEvent.EventTypeMask) -> Bool {
        activeTokens.contains { $0.kind == kind && !$0.mask.intersection(eventType).isEmpty }
    }

    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        let token = Token(kind: .global, mask: mask, handler: handler)
        activeTokens.append(token)
        return token
    }

    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        let token = Token(kind: .local, mask: mask, handler: handler)
        activeTokens.append(token)
        return token
    }

    func removeMonitor(_ monitor: Any) {
        guard let token = monitor as? Token else { return }
        activeTokens.removeAll { $0 === token }
    }

    func dispatchGlobal(_ event: NSEvent) {
        if let type = CGEventType(rawValue: UInt32(event.type.rawValue)), type != .keyDown || !event.isARepeat {
            lastInput[type] = event.timestamp
        }
        let eventMask = NSEvent.EventTypeMask(type: event.type)
        for token in activeGlobalMonitors where !token.mask.intersection(eventMask).isEmpty {
            token.handler(event)
        }
    }
}
