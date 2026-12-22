// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import CodingRewindCore
import Testing
@testable import CodingRewindApp

@Suite
struct SelectionPopupTests {
    @Test func allowlistMatchesAntigravityChatGPTAppAndGeminiApp() {
        #expect(SelectionPopupHost(bundleIdentifier: "com.google.antigravity") == .antigravity)
        #expect(SelectionPopupHost(bundleIdentifier: "com.openai.codex") == .chatGPTApp)
        #expect(SelectionPopupHost(bundleIdentifier: "com.openai.chat") == .chatGPTApp)
        #expect(SelectionPopupHost(bundleIdentifier: "com.google.GeminiMacOS") == .geminiApp)
        #expect(SelectionPopupHost.antigravity.preferredVerticalPlacement == .above)
        #expect(SelectionPopupHost.geminiApp.preferredVerticalPlacement == .above)
        #expect(SelectionPopupHost.chatGPTApp.preferredVerticalPlacement == .below)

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
            #expect(SelectionPopupHost(bundleIdentifier: bundleID) == nil)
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

        let panel = SelectionPopupPanel(onStash: {})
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
                    panel.render(
                        phase: phase,
                        language: language,
                        selectionRect: selectionRect,
                        releasePoint: releasePoint,
                        verticalPlacement: placement,
                        onStash: {}
                    )
                    #expect(panel.isVisible)
                    #expect(panel.interactiveFrame.height == 26)
                    #expect(panel.frame.height == 42)
                    #expect(panel.interactiveFrame.width >= SelectionPopupStyleMetrics.minPillWidth)
                    let contentView = try #require(panel.contentView)
                    #expect(contentView.fittingSize.width - SelectionPopupStyleMetrics.shadowOutset * 2 >= SelectionPopupStyleMetrics.minPillWidth)
                    #expect(panel.frame.width == panel.interactiveFrame.width + SelectionPopupStyleMetrics.shadowOutset * 2)

                    let isInteractivePhase = if case .ready = phase { true } else { false }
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
}

extension AppShortcutsTests {
    @MainActor
    private final class PopupTestState {
        var frontmost: (pid: pid_t, bundleIdentifier: String?)?
        var mouseLocation: CGPoint = CGPoint(x: 500, y: 500)
        var pressedButtons: Int = 0
        var probes: [(sample: SelectionGestureEvaluator.Sample, pid: pid_t, host: SelectionPopupHost)] = []

        init(frontmost: (pid: pid_t, bundleIdentifier: String?)?) {
            self.frontmost = frontmost
        }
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
        for _ in 0..<20 where controller.hasHostGestureMonitor {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.hasHostGestureMonitor)
        #expect(spyMonitor.activeGlobalMonitors.isEmpty)
        #expect(spyMonitor.activeLocalMonitors.isEmpty)

        appearance.setShowsSelectionPopup(true)
        for _ in 0..<20 where !controller.hasHostGestureMonitor {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.hasHostGestureMonitor)
        #expect(!spyMonitor.hasActiveMonitor(kind: .global, matching: .mouseMoved))

        controller.stop()
        #expect(spyMonitor.activeGlobalMonitors.isEmpty)
        #expect(spyMonitor.activeLocalMonitors.isEmpty)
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
            onProbeTriggeredForTesting: { sample, pid, host in
                state.probes.append((sample, pid, host))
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
        #expect(state.probes[0].host == .chatGPTApp)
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
        #expect(state.probes[1].host == .geminiApp)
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
        let eventMask = NSEvent.EventTypeMask(type: event.type)
        for token in activeGlobalMonitors where !token.mask.intersection(eventMask).isEmpty {
            token.handler(event)
        }
    }
}
