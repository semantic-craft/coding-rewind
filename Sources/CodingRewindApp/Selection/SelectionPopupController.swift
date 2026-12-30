// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import CodingRewindCore
import KeyboardShortcuts
import Observation

func idleWatcherOptimizationDisabled() -> Bool {
    ProcessInfo.processInfo.environment["CODING_REWIND_NO_IDLE_WATCHER_OPT"] == "1"
}

// MARK: - Event Monitoring Protocol

@MainActor
package protocol SelectionEventMonitoring: AnyObject {
    func lastEventTime(_ type: CGEventType) -> TimeInterval
    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any?
    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any?
    func removeMonitor(_ monitor: Any)
}

@MainActor
private final class LiveSelectionEventMonitor: SelectionEventMonitoring {
    static let shared = LiveSelectionEventMonitor()

    func lastEventTime(_ type: CGEventType) -> TimeInterval {
        ProcessInfo.processInfo.systemUptime - CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
    }

    func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                handler(event)
            }
        }
    }

    func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> Void
    ) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated {
                handler(event)
            }
            return event
        }
    }

    func removeMonitor(_ monitor: Any) {
        NSEvent.removeMonitor(monitor)
    }
}

// MARK: - SelectionPopupController

@MainActor
public final class SelectionPopupController {
    private static let selectionEventMask: NSEvent.EventTypeMask = [
        .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyUp
    ]
    private static let visibleEventMask = selectionEventMask.union([.scrollWheel, .keyDown, .rightMouseDown, .otherMouseDown])
    private static let probeDebounceNanoseconds: UInt64 = 20_000_000 // 20ms

    private let appearance: AppAppearancePreferences
    private let shortcuts: AppShortcuts
    private let onTriggerCapture: @MainActor () async -> SelectionCaptureOutcome
    private let onPresentErrorHUD: @MainActor () -> Void
    private let placesProvider: @MainActor () -> [PlaceRecord]
    private let currentPlaceProvider: @MainActor () -> PlaceRef?
    private let onSelectDefaultPlace: @MainActor (PlaceRef?) -> Void
    private let onCreateAndSelectPlace: (@MainActor (String) async throws -> PlaceRecord)?
    private let usesLegacyWatchers: () -> Bool
    private let eventMonitor: any SelectionEventMonitoring
    private let frontmostApplicationProvider: @MainActor () -> (pid: pid_t, bundleIdentifier: String?)?
    private let mouseLocationProvider: @MainActor () -> CGPoint
    private let pressedMouseButtonsProvider: @MainActor () -> Int
    private let modifierFlagsProvider: @MainActor () -> NSEvent.ModifierFlags
    private let topWindowNumberProvider: @MainActor (CGPoint) -> Int
    private let quickProbeRunner: @Sendable (pid_t, CGPoint, CGPoint, CGFloat) -> AXQuickSelectionProbe.Result?
    private let onProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, SelectionPopupHost) -> Bool)?
    private let onAnyProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, String) -> Bool)?

    private(set) var loadedPanel: SelectionPopupPanel?
    private let orderOutPanel: @MainActor (SelectionPopupPanel) -> Void
    private var panel: SelectionPopupPanel {
        if let loadedPanel { return loadedPanel }
        let panel = SelectionPopupPanel { [weak self] in
            guard let self, self.phase != .saving else { return }
            self.hideImmediately()
        }
        loadedPanel = panel
        return panel
    }
    private lazy var placePopoverPanel = SelectionPlacePopoverPanel()

    private var gestureEvaluator = SelectionGestureEvaluator()
    private var dragStartTime: TimeInterval = 0
    private var probeKeyMonitor: Any?
    private var hostGestureMonitor: (token: Any, mask: NSEvent.EventTypeMask)?
    private var visibleGlobalMouseMoveMonitor: Any?
    private var visibleLocalMouseMoveMonitor: Any?
    private var visibleLocalKeyDownMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var activeEligibleBundleIdentifier: String?
    private(set) var probeTask: Task<Void, Never>?
    private var probeGeneration: UInt64 = 0
    private var holdTask: Task<Void, Never>?
    private var anchorSelectionRect: CGRect?
    private var anchorReleasePoint: CGPoint = .zero
    private var anchorVerticalPlacement: SelectionPopupLayout.VerticalPlacement = .above
    private var anchorPID: pid_t?
    private var isRunning = false
    private var observationGeneration: UInt64 = 0

    package private(set) var phase: SelectionPopupPhase = .hidden
    package var isPlacePopoverOpen: Bool { phase != .hidden && placePopoverPanel.isVisible }
    package var placePopoverModelForTesting: SelectionPlacePopoverModel { placePopoverPanel.model }
    package var hasHostGestureMonitor: Bool { hostGestureMonitor != nil }
    package var hasVisibleMouseMoveMonitors: Bool {
        visibleGlobalMouseMoveMonitor != nil || visibleLocalMouseMoveMonitor != nil
    }
    package var hasVisibleKeyMonitor: Bool { visibleLocalKeyDownMonitor != nil }
    package var currentMouseDownPointForTesting: CGPoint? { gestureEvaluator.mouseDownPoint }
    package var resolvedPlaceBadgeTitleForTesting: String? { resolvedPlaceBadgeTitle() }

    public var language: AppLanguage {
        didSet {
            guard oldValue != language, phase != .hidden else { return }
            placePopoverPanel.updateLanguage(language)
            rerenderPanel()
            syncVisiblePanelMonitors()
        }
    }

    public var isVisible: Bool {
        phase != .hidden && panel.isVisible
    }

    public convenience init(
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onTriggerCapture: @escaping @MainActor () async -> SelectionCaptureOutcome,
        onPresentErrorHUD: @escaping @MainActor () -> Void,
        placesProvider: @escaping @MainActor () -> [PlaceRecord] = { [] },
        currentPlaceProvider: @escaping @MainActor () -> PlaceRef? = { nil },
        onSelectDefaultPlace: @escaping @MainActor (PlaceRef?) -> Void = { _ in },
        onCreateAndSelectPlace: (@MainActor (String) async throws -> PlaceRecord)? = nil
    ) {
        self.init(
            appearance: appearance,
            shortcuts: shortcuts,
            language: language,
            onTriggerCapture: onTriggerCapture,
            onPresentErrorHUD: onPresentErrorHUD,
            placesProvider: placesProvider,
            currentPlaceProvider: currentPlaceProvider,
            onSelectDefaultPlace: onSelectDefaultPlace,
            onCreateAndSelectPlace: onCreateAndSelectPlace,
            eventMonitor: LiveSelectionEventMonitor.shared,
            frontmostApplicationProvider: {
                guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
                    return nil
                }
                return (app.processIdentifier, app.bundleIdentifier)
            },
            mouseLocationProvider: { NSEvent.mouseLocation },
            pressedMouseButtonsProvider: { NSEvent.pressedMouseButtons },
            modifierFlagsProvider: { NSEvent.modifierFlags },
            quickProbeRunner: { pid, mouseUp, mouseDown, screenHeight in
                AXQuickSelectionProbe().probe(
                    pid: pid,
                    mouseUpPoint: mouseUp,
                    mouseDownPoint: mouseDown,
                    primaryScreenHeight: screenHeight
                )
            },
            onProbeTriggeredForTesting: nil,
            onAnyProbeTriggeredForTesting: nil
        )
    }

    package init(
        appearance: AppAppearancePreferences,
        shortcuts: AppShortcuts,
        language: AppLanguage = .zhHans,
        onTriggerCapture: @escaping @MainActor () async -> SelectionCaptureOutcome,
        onPresentErrorHUD: @escaping @MainActor () -> Void,
        placesProvider: @escaping @MainActor () -> [PlaceRecord] = { [] },
        currentPlaceProvider: @escaping @MainActor () -> PlaceRef? = { nil },
        onSelectDefaultPlace: @escaping @MainActor (PlaceRef?) -> Void = { _ in },
        onCreateAndSelectPlace: (@MainActor (String) async throws -> PlaceRecord)? = nil,
        eventMonitor: any SelectionEventMonitoring = LiveSelectionEventMonitor.shared,
        usesLegacyWatchers: @escaping () -> Bool = idleWatcherOptimizationDisabled,
        orderOutPanel: @escaping @MainActor (SelectionPopupPanel) -> Void = { $0.orderOut(nil) },
        frontmostApplicationProvider: @escaping @MainActor () -> (pid: pid_t, bundleIdentifier: String?)? = {
            guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
                return nil
            }
            return (app.processIdentifier, app.bundleIdentifier)
        },
        mouseLocationProvider: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation },
        pressedMouseButtonsProvider: @escaping @MainActor () -> Int = { NSEvent.pressedMouseButtons },
        modifierFlagsProvider: @escaping @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
        topWindowNumberProvider: @escaping @MainActor (CGPoint) -> Int = { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0) },
        quickProbeRunner: @escaping @Sendable (pid_t, CGPoint, CGPoint, CGFloat) -> AXQuickSelectionProbe.Result? = { pid, mouseUp, mouseDown, screenHeight in
            AXQuickSelectionProbe().probe(
                pid: pid,
                mouseUpPoint: mouseUp,
                mouseDownPoint: mouseDown,
                primaryScreenHeight: screenHeight
            )
        },
        onProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, SelectionPopupHost) -> Bool)? = nil,
        onAnyProbeTriggeredForTesting: (@MainActor (SelectionGestureEvaluator.Sample, pid_t, String) -> Bool)? = nil
    ) {
        self.appearance = appearance
        self.shortcuts = shortcuts
        self.language = language
        self.onTriggerCapture = onTriggerCapture
        self.onPresentErrorHUD = onPresentErrorHUD
        self.placesProvider = placesProvider
        self.currentPlaceProvider = currentPlaceProvider
        self.onSelectDefaultPlace = onSelectDefaultPlace
        self.onCreateAndSelectPlace = onCreateAndSelectPlace
        self.eventMonitor = eventMonitor
        self.usesLegacyWatchers = usesLegacyWatchers
        self.orderOutPanel = orderOutPanel
        self.frontmostApplicationProvider = frontmostApplicationProvider
        self.mouseLocationProvider = mouseLocationProvider
        self.pressedMouseButtonsProvider = pressedMouseButtonsProvider
        self.modifierFlagsProvider = modifierFlagsProvider
        self.topWindowNumberProvider = topWindowNumberProvider
        self.quickProbeRunner = quickProbeRunner
        self.onProbeTriggeredForTesting = onProbeTriggeredForTesting
        self.onAnyProbeTriggeredForTesting = onAnyProbeTriggeredForTesting
    }

    isolated deinit {
        cancelPendingProbe()
        holdTask?.cancel()
        removeHostGestureMonitor()
        removeVisiblePanelMonitors()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    public func start() {
        stop()
        isRunning = true
        observationGeneration &+= 1
        observeAppearancePreference()

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPID = app?.processIdentifier
            let bundleIdentifier = app?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.handleApplicationActivation(activatedPID: activatedPID, bundleIdentifier: bundleIdentifier)
            }
        }

        syncFrontmostHostAndMonitors(warmUpAccessibility: true)
    }

    public func stop() {
        isRunning = false
        observationGeneration &+= 1
        removeHostGestureMonitor()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        activeEligibleBundleIdentifier = nil
        gestureEvaluator.reset()
        hideImmediately()
    }

    public func hideImmediately() {
        if phase == .hidden, loadedPanel?.isVisible != true,
           !hasVisibleMouseMoveMonitors, !hasVisibleKeyMonitor, !usesLegacyWatchers() {
            if probeTask != nil { cancelPendingProbe() }
            return
        }
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        closePlacePopover()
        phase = .hidden
        anchorSelectionRect = nil
        anchorReleasePoint = .zero
        anchorVerticalPlacement = .above
        anchorPID = nil
        panel.acceptsMouseMovedEvents = false
        panel.ignoresMouseEvents = true
        orderOutPanel(panel)
        removeVisiblePanelMonitors()
        syncHostGestureMonitors()
    }

    public func beginSavingInPlace() {
        guard isVisible else { return }
        cancelPendingProbe()
        holdTask?.cancel()
        holdTask = nil
        closePlacePopover()
        setPhase(.saving)
    }

    public func applyInPlaceCaptureOutcome(_ outcome: SelectionCaptureOutcome) {
        if outcome == .ignoredBusy {
            return
        }
        let canShowSaved = isRunning && phase == .saving && appearance.showsSelectionPopup
        let resolution = SelectionPopupPhase.resolveCaptureOutcome(outcome)
        switch resolution.nextPhase {
        case .saved(let offline):
            guard canShowSaved else {
                hideImmediately()
                return
            }
            setPhase(.saved(offline: offline))
            scheduleHideAfterSavedHold()
        case .saving:
            return
        case .hidden, .ready:
            hideImmediately()
            if resolution.shouldPresentErrorHUD {
                onPresentErrorHUD()
            }
        }
    }

    package func handleApplicationActivation(activatedPID: pid_t?, bundleIdentifier: String? = nil) {
        let isEligible = SelectionPopupHostPolicy.isEligible(
            bundleIdentifier: bundleIdentifier,
            scope: appearance.selectionPopupScope
        )
        activeEligibleBundleIdentifier = isEligible ? bundleIdentifier : nil
        syncHostGestureMonitors()
        if appearance.showsSelectionPopup,
           isEligible,
           let activatedPID {
            AXSupport.enableManualAccessibility(pid: activatedPID, bundleIdentifier: bundleIdentifier)
        }
        guard phase != .saving else { return }
        if case .saved = phase, let anchorPID, activatedPID == anchorPID {
            return
        }
        gestureEvaluator.reset()
        hideImmediately()
        if isEligible,
           isRunning,
           appearance.showsSelectionPopup,
           (pressedMouseButtonsProvider() & 1) != 0 {
            dragStartTime = ProcessInfo.processInfo.systemUptime
            gestureEvaluator.recordMouseDown(
                at: mouseLocationProvider(),
                clickCount: 1,
                modifierFlags: modifierFlagsProvider()
            )
        }
    }

    package func showForTesting(
        anchorPID: pid_t,
        selectionRect: CGRect? = CGRect(x: 200, y: 200, width: 120, height: 22),
        releasePoint: CGPoint = CGPoint(x: 260, y: 210),
        verticalPlacement: SelectionPopupLayout.VerticalPlacement = .above,
        shortcutHint: String? = nil
    ) {
        self.anchorPID = anchorPID
        self.anchorSelectionRect = selectionRect
        self.anchorReleasePoint = releasePoint
        self.anchorVerticalPlacement = verticalPlacement
        setPhase(.ready(shortcutHint: shortcutHint))
    }

    package func togglePlacePopover() {
        guard case .ready = phase, panel.isVisible else { return }
        if placePopoverPanel.isVisible {
            closePlacePopover()
            rerenderPanel()
            return
        }
        placePopoverPanel.present(
            anchoredTo: panel.interactiveFrame,
            places: placesProvider(),
            currentPlace: currentPlaceProvider(),
            language: language,
            onSelect: { [weak self] selectedRef in
                guard let self else { return }
                self.onSelectDefaultPlace(selectedRef)
                self.rerenderPanel()
            },
            onCreate: onCreateAndSelectPlace,
            onDismiss: { [weak self] in
                guard let self else { return }
                self.closePlacePopover()
                self.rerenderPanel()
            }
        )
        rerenderPanel()
        syncVisiblePanelMonitors()
    }

    package func closePlacePopover() {
        guard placePopoverPanel.isVisible else { return }
        placePopoverPanel.dismiss()
    }

    private func resolvedPlaceBadgeTitle() -> String? {
        guard let current = currentPlaceProvider() else { return nil }
        if let matched = placesProvider().first(where: { $0.ref == current }) {
            return matched.title
        }
        return current.slug.rawValue
    }

    private func rerenderPanel() {
        panel.render(
            phase: phase,
            language: language,
            placeBadgeTitle: resolvedPlaceBadgeTitle(),
            isPlacePopoverOpen: placePopoverPanel.isVisible,
            selectionRect: anchorSelectionRect,
            releasePoint: anchorReleasePoint,
            verticalPlacement: anchorVerticalPlacement,
            onStash: { [weak self] in
                self?.handleCapsuleClick()
            },
            onTogglePlacePopover: { [weak self] in
                self?.togglePlacePopover()
            }
        )
    }

    private func syncFrontmostHostAndMonitors(warmUpAccessibility: Bool) {
        let frontmost = frontmostApplicationProvider()
        let bundleID = frontmost?.bundleIdentifier
        let isEligible = SelectionPopupHostPolicy.isEligible(
            bundleIdentifier: bundleID,
            scope: appearance.selectionPopupScope
        )
        activeEligibleBundleIdentifier = isEligible ? bundleID : nil
        syncHostGestureMonitors()
        syncVisiblePanelMonitors()
        if warmUpAccessibility,
           appearance.showsSelectionPopup,
           isEligible,
           let frontmost {
            AXSupport.enableManualAccessibility(pid: frontmost.pid, bundleIdentifier: frontmost.bundleIdentifier)
        }
    }

    private func syncHostGestureMonitors() {
        let shouldMonitorHost = isRunning && appearance.showsSelectionPopup && activeEligibleBundleIdentifier != nil
        if shouldMonitorHost {
            let mask = phase == .hidden && !usesLegacyWatchers() ? Self.selectionEventMask : Self.visibleEventMask
            guard hostGestureMonitor?.mask != mask else { return }
            removeHostGestureMonitor()
            let token = eventMonitor.addGlobalMonitor(matching: mask) { [weak self] event in
                self?.handleGlobalHostEvent(event)
            }
            if let token { hostGestureMonitor = (token, mask) }
        } else {
            removeHostGestureMonitor()
        }
    }

    private func removeHostGestureMonitor() {
        if let monitor = hostGestureMonitor {
            eventMonitor.removeMonitor(monitor.token)
            hostGestureMonitor = nil
        }
    }

    private func syncVisiblePanelMonitors() {
        let shouldMonitorMouseMove = isRunning && isVisible && phase.isInteractive
        if shouldMonitorMouseMove {
            if visibleGlobalMouseMoveMonitor == nil {
                visibleGlobalMouseMoveMonitor = eventMonitor.addGlobalMonitor(matching: .mouseMoved) { [weak self] _ in
                    guard let self, self.panel.isVisible else { return }
                    self.syncPanelMousePassthrough()
                }
            }
            if visibleLocalMouseMoveMonitor == nil {
                visibleLocalMouseMoveMonitor = eventMonitor.addLocalMonitor(matching: .mouseMoved) { [weak self] _ in
                    if let self, self.panel.isVisible {
                        self.syncPanelMousePassthrough()
                    }
                }
            }
        } else {
            removeVisibleMouseMoveMonitors()
        }

        let shouldMonitorLocalKey = isRunning && isVisible && phase != .saving
        if shouldMonitorLocalKey {
            if visibleLocalKeyDownMonitor == nil {
                visibleLocalKeyDownMonitor = eventMonitor.addLocalMonitor(matching: .keyDown) { [weak self] event in
                    if let self, self.isVisible {
                        self.handleLocalKeyDown(event)
                    }
                }
            }
        } else {
            removeVisibleKeyMonitor()
        }
    }

    private func removeVisibleMouseMoveMonitors() {
        if let monitor = visibleGlobalMouseMoveMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleGlobalMouseMoveMonitor = nil
        }
        if let monitor = visibleLocalMouseMoveMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleLocalMouseMoveMonitor = nil
        }
    }

    private func removeVisibleKeyMonitor() {
        if let monitor = visibleLocalKeyDownMonitor {
            eventMonitor.removeMonitor(monitor)
            visibleLocalKeyDownMonitor = nil
        }
    }

    private func removeVisiblePanelMonitors() {
        removeVisibleMouseMoveMonitors()
        removeVisibleKeyMonitor()
    }

    private func handleGlobalHostEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            handleGlobalMouseDown(event)
        case .leftMouseDragged:
            handleGlobalLeftMouseDragged(event)
        case .leftMouseUp:
            handleGlobalLeftMouseUp(event)
        case .scrollWheel:
            guard phase != .saving else { return }
            if placePopoverPanel.isVisible && placePopoverPanel.interactiveFrame.contains(mouseLocationProvider()) {
                return
            }
            if phase == .hidden && !panel.isVisible && probeTask == nil && holdTask == nil {
                return
            }
            hideImmediately()
        case .keyDown:
            handleGlobalKeyDown(event)
        case .keyUp:
            handleGlobalKeyUp(event)
        default:
            break
        }
    }

    private func handleCapsuleClick() {
        guard case .ready = phase else { return }
        beginSavingInPlace()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.onTriggerCapture()
            self.applyInPlaceCaptureOutcome(outcome)
        }
    }

    private func dismissForHostInput() {
        if phase == .hidden && !usesLegacyWatchers() {
            if probeTask != nil { cancelPendingProbe() }
            return
        }
        hideImmediately()
    }

    private func handleGlobalMouseDown(_ event: NSEvent) {
        let location = mouseLocationProvider()
        if (isVisible && panel.interactiveFrame.contains(location))
            || (isPlacePopoverOpen && placePopoverPanel.interactiveFrame.contains(location)) {
            return
        }
        if phase != .saving {
            dismissForHostInput()
        } else {
            cancelPendingProbe()
        }
        guard event.type == .leftMouseDown, appearance.showsSelectionPopup else {
            gestureEvaluator.reset()
            return
        }
        dragStartTime = event.timestamp
        gestureEvaluator.recordMouseDown(
            at: location,
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
    }

    private func handleGlobalLeftMouseDragged(_ event: NSEvent) {
        cancelPendingProbe()
        guard appearance.showsSelectionPopup else { return }
        if gestureEvaluator.mouseDownPoint == nil { dragStartTime = event.timestamp }
        gestureEvaluator.seedMouseDownIfNeeded(
            at: mouseLocationProvider(),
            clickCount: max(1, event.clickCount),
            modifierFlags: event.modifierFlags
        )
    }

    private func handleGlobalLeftMouseUp(_ event: NSEvent) {
        let location = mouseLocationProvider()
        if gestureEvaluator.mouseDownPoint != nil, hostGestureMonitor?.mask == Self.selectionEventMask,
           max(eventMonitor.lastEventTime(.rightMouseDown), eventMonitor.lastEventTime(.otherMouseDown)) > dragStartTime {
            gestureEvaluator.reset()
            return
        }
        let sample = gestureEvaluator.evaluateMouseUp(
            at: location,
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
        guard appearance.showsSelectionPopup else {
            hideImmediately()
            return
        }
        if isPointerOverOwnVisibleTopmostWindow(at: location) {
            return
        }
        guard sample.qualifies, let frontmost = frontmostApplicationProvider(),
              let bundleID = frontmost.bundleIdentifier,
              SelectionPopupHostPolicy.isEligible(bundleIdentifier: bundleID, scope: appearance.selectionPopupScope) else {
            if phase != .saving { dismissForHostInput() }
            return
        }

        if let onAny = onAnyProbeTriggeredForTesting, onAny(sample, frontmost.pid, bundleID) {
            return
        }
        if let legacyHost = SelectionPopupHost(bundleIdentifier: bundleID),
           onProbeTriggeredForTesting?(sample, frontmost.pid, legacyHost) == true {
            return
        }
        scheduleProbe(sample: sample, timestamp: event.timestamp, targetPID: frontmost.pid, bundleIdentifier: bundleID)
    }

    private func isPointerOverOwnVisibleTopmostWindow(at location: CGPoint) -> Bool {
        if isVisible && panel.interactiveFrame.contains(location) {
            return true
        }
        if isPlacePopoverOpen && placePopoverPanel.interactiveFrame.contains(location) {
            return true
        }
        let topWindowNumber = topWindowNumberProvider(location)
        guard topWindowNumber > 0 else { return false }
        return NSApplication.shared.windows.contains { window in
            window.isVisible
                && window !== loadedPanel
                && (phase == .hidden || window !== placePopoverPanel)
                && window.windowNumber == topWindowNumber
                && window.frame.contains(location)
        }
    }

    // AppKit may deliver the release after WindowServer has already seen newer input.
    private func hasNewerInput(than timestamp: TimeInterval) -> Bool {
        guard hostGestureMonitor?.mask == Self.selectionEventMask else { return false }
        return [CGEventType.scrollWheel, .keyDown, .rightMouseDown, .otherMouseDown].contains {
            eventMonitor.lastEventTime($0) > timestamp
        }
    }

    private func scheduleProbe(
        sample: SelectionGestureEvaluator.Sample,
        timestamp: TimeInterval,
        targetPID: pid_t,
        bundleIdentifier: String
    ) {
        cancelPendingProbe()
        let generation = probeGeneration
        // Observe key repeats directly only while a hidden probe is outstanding.
        if hostGestureMonitor?.mask == Self.selectionEventMask {
            probeKeyMonitor = eventMonitor.addGlobalMonitor(matching: .keyDown) { [weak self] event in
                guard event.timestamp > timestamp else { return }
                self?.cancelPendingProbe()
            }
        }
        let runner = quickProbeRunner
        probeTask = Task { @MainActor [weak self] in
            defer {
                if self?.probeGeneration == generation { self?.cancelPendingProbe() }
            }
            do {
                try await Task.sleep(nanoseconds: Self.probeDebounceNanoseconds)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.probeGeneration == generation,
                  !self.hasNewerInput(than: timestamp),
                  self.appearance.showsSelectionPopup else {
                return
            }
            guard let active = self.frontmostApplicationProvider(),
                  active.pid == targetPID,
                  active.bundleIdentifier == bundleIdentifier,
                  SelectionPopupHostPolicy.isEligible(
                      bundleIdentifier: bundleIdentifier,
                      scope: self.appearance.selectionPopupScope
                  ) else {
                return
            }
            let primaryHeight = SelectionPopupLayout.primaryScreenHeight()
            let mouseUp = sample.mouseUpPoint
            let mouseDown = sample.mouseDownPoint

            let probeResult: AXQuickSelectionProbe.Result? = await withCheckedContinuation { continuation in
                AXQuickSelectionProbe.queue.async {
                    let result = runner(targetPID, mouseUp, mouseDown, primaryHeight)
                    continuation.resume(returning: result)
                }
            }

            guard !Task.isCancelled,
                  self.probeGeneration == generation,
                  !self.hasNewerInput(than: timestamp),
                  self.appearance.showsSelectionPopup else {
                return
            }
            guard let stillActive = self.frontmostApplicationProvider(),
                  stillActive.pid == targetPID,
                  stillActive.bundleIdentifier == bundleIdentifier else {
                return
            }
            guard let result = probeResult, sample.mouseUpPoint != .zero || result.selectionRect != nil else {
                if self.phase != .saving { self.dismissForHostInput() }
                return
            }
            self.anchorPID = targetPID
            self.anchorSelectionRect = result.selectionRect
            self.anchorVerticalPlacement = SelectionPopupHostPolicy.preferredVerticalPlacement(for: bundleIdentifier)
            if sample.mouseUpPoint == .zero, let rect = result.selectionRect {
                self.anchorReleasePoint = CGPoint(x: rect.midX, y: rect.midY)
            } else {
                self.anchorReleasePoint = sample.mouseUpPoint
            }
            let hint: String? = if self.shortcuts.state(for: .captureSelection) == .active {
                self.shortcuts.shortcut(for: .captureSelection)?.description
            } else {
                nil
            }
            self.setPhase(.ready(shortcutHint: hint))
        }
    }

    private func handleLocalKeyDown(_ event: NSEvent) {
        guard phase != .saving else { return }
        if placePopoverPanel.isVisible {
            placePopoverPanel.handleKeyDown(event) {
                closePlacePopover()
                rerenderPanel()
            }
            return
        }
        handleGlobalKeyDown(event)
    }

    private func handleGlobalKeyDown(_ event: NSEvent) {
        guard phase != .saving else { return }
        if placePopoverPanel.isVisible {
            if event.keyCode == 53 {
                closePlacePopover()
                rerenderPanel()
            }
            return
        }
        if shortcuts.state(for: .captureSelection) == .active,
           let captureShortcut = shortcuts.shortcut(for: .captureSelection),
           KeyboardShortcuts.Shortcut(event: event) == captureShortcut {
            return
        }
        if SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) {
            cancelPendingProbe()
            return
        }
        hideImmediately()
    }

    private func syncPanelMousePassthrough() {
        if phase.isInteractive, panel.isVisible {
            panel.updateMousePassthrough(mouseLocation: mouseLocationProvider(), isInteractivePhase: true)
        } else {
            panel.ignoresMouseEvents = true
        }
    }

    private func handleGlobalKeyUp(_ event: NSEvent) {
        guard appearance.showsSelectionPopup, !isPlacePopoverOpen else { return }
        guard SelectionGestureEvaluator.isKeyboardSelectionNavigationKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) else {
            return
        }
        guard let frontmost = frontmostApplicationProvider(),
              let bundleID = frontmost.bundleIdentifier,
              SelectionPopupHostPolicy.isEligible(
                  bundleIdentifier: bundleID,
                  scope: appearance.selectionPopupScope
              ) else {
            return
        }
        let sample = SelectionGestureEvaluator.Sample(
            mouseDownPoint: .zero,
            mouseUpPoint: .zero,
            clickCount: 1,
            modifierFlags: event.modifierFlags
        )
        if let onAny = onAnyProbeTriggeredForTesting, onAny(sample, frontmost.pid, bundleID) {
            return
        }
        if let legacyHost = SelectionPopupHost(bundleIdentifier: bundleID),
           onProbeTriggeredForTesting?(sample, frontmost.pid, legacyHost) == true {
            return
        }
        scheduleProbe(sample: sample, timestamp: event.timestamp, targetPID: frontmost.pid, bundleIdentifier: bundleID)
    }

    private func setPhase(_ nextPhase: SelectionPopupPhase) {
        holdTask?.cancel()
        holdTask = nil
        if !nextPhase.isInteractive {
            closePlacePopover()
        }
        phase = nextPhase
        rerenderPanel()
        syncHostGestureMonitors()
        syncVisiblePanelMonitors()
    }

    private func scheduleHideAfterSavedHold() {
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(900))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.hideImmediately()
        }
    }

    private func cancelPendingProbe() {
        probeGeneration &+= 1
        probeTask?.cancel()
        probeTask = nil
        if let probeKeyMonitor {
            eventMonitor.removeMonitor(probeKeyMonitor)
            self.probeKeyMonitor = nil
        }
    }

    private func observeAppearancePreference(generation: UInt64? = nil) {
        guard isRunning else { return }
        let trackedGeneration = generation ?? observationGeneration
        guard trackedGeneration == observationGeneration else { return }
        withObservationTracking {
            _ = appearance.showsSelectionPopup
            _ = appearance.selectionPopupScope
            _ = appearance.captureDefaults.defaultPlace
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, trackedGeneration == self.observationGeneration else { return }
                if self.appearance.showsSelectionPopup {
                    self.syncFrontmostHostAndMonitors(warmUpAccessibility: true)
                    if self.phase.isInteractive && self.panel.isVisible {
                        self.rerenderPanel()
                    }
                } else {
                    self.removeHostGestureMonitor()
                    self.gestureEvaluator.reset()
                    self.hideImmediately()
                }
                self.observeAppearancePreference(generation: trackedGeneration)
            }
        }
    }
}
