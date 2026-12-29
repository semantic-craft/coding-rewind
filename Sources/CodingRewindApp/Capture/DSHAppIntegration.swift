// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore
import Darwin
import Foundation

@MainActor
public enum DSHAppIntegration {
    public static func bundledPluginDirectoryURL(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL = URL(fileURLWithPath: CommandLine.arguments[0]),
        fileManager: FileManager = .default
    ) -> URL? {
        let bundled = bundleURL
            .appendingPathComponent("Contents/Resources/dsh-plugin", isDirectory: true)
            .appendingPathComponent(DSHIntegration.pluginName, isDirectory: true)
        if DSHIntegration.isValidSourcePluginDirectory(bundled, fileManager: fileManager) {
            return bundled
        }

        let searchRoots = [
            executableURL.deletingLastPathComponent(),
            URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        ]
        for start in searchRoots {
            var cursor = start.standardizedFileURL
            for _ in 0..<8 {
                let candidate = cursor
                    .appendingPathComponent("dsh-plugin", isDirectory: true)
                    .appendingPathComponent(DSHIntegration.pluginName, isDirectory: true)
                if DSHIntegration.isValidSourcePluginDirectory(candidate, fileManager: fileManager) {
                    return candidate
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    public static func resolveDSHBinaryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppBundleID.dsh)
        return DSHIntegration.resolveDSHBinaryURL(
            environment: environment,
            applicationURL: appURL
        )
    }

    public static func wakeDSH() -> Bool {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppBundleID.dsh) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            return true
        }
        if let url = URL(string: "dsh://open") {
            return SystemURLOpener.open(url)
        }
        return false
    }

    @discardableResult
    public static func activateDSH(orderOutHUD: (() -> Void)? = nil) -> Bool {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppBundleID.dsh) {
            orderOutHUD?()
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppBundleID.dsh)
                .first(where: { !$0.isTerminated }) {
                NSApplication.shared.yieldActivation(to: running)
                _ = running.activate()
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            return true
        }
        if let url = URL(string: "dsh://open") {
            orderOutHUD?()
            return SystemURLOpener.open(url)
        }
        return false
    }
}

@MainActor
public final class DSHCaptureBridgeWatcher {
    private let store: DSHCaptureBridgeStore
    private let pollInterval: Duration
    private let waitForPoll: @MainActor (Duration) async throws -> Void
    private let handler: @MainActor (DSHCaptureBridgeRequest) async -> DSHCaptureBridgeReceipt
    private let onProcessed: (@MainActor () -> Void)?
    private let isDSHRunningProvider: @MainActor (_ excludingPID: pid_t?) -> Bool
    private let workspaceNotificationCenter: NotificationCenter
    private let installDirectoryWatcherEnabled: Bool

    private var directorySource: DispatchSourceFileSystemObject?
    private var drainTask: Task<Void, Never>?
    private var drainTaskGeneration: UInt64 = 0
    private var fallbackPollTask: Task<Void, Never>?
    private var fallbackPollGeneration: UInt64 = 0
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var isRunning = false
    private var isDraining = false
    private var needsAnotherPass = false

    package private(set) var drainPassCount = 0
    package var isDirectoryWatcherActive: Bool { directorySource != nil }
    package var isFallbackPollingActive: Bool { fallbackPollTask != nil }

    public convenience init(
        store: DSHCaptureBridgeStore,
        pollInterval: Duration = .seconds(2),
        handler: @escaping @MainActor (DSHCaptureBridgeRequest) async -> DSHCaptureBridgeReceipt,
        onProcessed: (@MainActor () -> Void)? = nil
    ) {
        self.init(
            store: store,
            pollInterval: pollInterval,
            handler: handler,
            onProcessed: onProcessed,
            isDSHRunningProvider: { excludingPID in
                NSRunningApplication.runningApplications(withBundleIdentifier: AppBundleID.dsh)
                    .contains { !$0.isTerminated && $0.processIdentifier != excludingPID }
            },
            workspaceNotificationCenter: NSWorkspace.shared.notificationCenter,
            installDirectoryWatcherEnabled: true
        )
    }

    package init(
        store: DSHCaptureBridgeStore,
        pollInterval: Duration = .seconds(2),
        handler: @escaping @MainActor (DSHCaptureBridgeRequest) async -> DSHCaptureBridgeReceipt,
        onProcessed: (@MainActor () -> Void)? = nil,
        isDSHRunningProvider: @escaping @MainActor (_ excludingPID: pid_t?) -> Bool,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        installDirectoryWatcherEnabled: Bool = true,
        waitForPoll: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.pollInterval = pollInterval
        self.waitForPoll = waitForPoll
        self.handler = handler
        self.onProcessed = onProcessed
        self.isDSHRunningProvider = isDSHRunningProvider
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.installDirectoryWatcherEnabled = installDirectoryWatcherEnabled
    }

    isolated deinit {
        isRunning = false
        drainTask?.cancel()
        fallbackPollTask?.cancel()
        directorySource?.cancel()
        if let launchObserver {
            workspaceNotificationCenter.removeObserver(launchObserver)
        }
        if let terminateObserver {
            workspaceNotificationCenter.removeObserver(terminateObserver)
        }
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        installDirectoryWatcher()

        launchObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleIdentifier = app?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.handleApplicationLaunch(bundleIdentifier: bundleIdentifier)
            }
        }

        terminateObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleIdentifier = app?.bundleIdentifier
            let pid = app?.processIdentifier
            MainActor.assumeIsolated {
                self?.handleApplicationTerminate(bundleIdentifier: bundleIdentifier, pid: pid)
            }
        }

        reconcileFallbackPolling(excludingPID: nil)
        scheduleDrain()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        drainTaskGeneration &+= 1
        drainTask?.cancel()
        drainTask = nil
        fallbackPollGeneration &+= 1
        fallbackPollTask?.cancel()
        fallbackPollTask = nil
        directorySource?.cancel()
        directorySource = nil
        if let launchObserver {
            workspaceNotificationCenter.removeObserver(launchObserver)
            self.launchObserver = nil
        }
        if let terminateObserver {
            workspaceNotificationCenter.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
    }

    package func handleApplicationLaunch(bundleIdentifier: String?) {
        guard isRunning, bundleIdentifier == AppBundleID.dsh else { return }
        if directorySource == nil {
            installDirectoryWatcher()
        }
        reconcileFallbackPolling(excludingPID: nil)
        scheduleDrain()
    }

    package func handleApplicationTerminate(bundleIdentifier: String?, pid: pid_t? = nil) {
        guard isRunning, bundleIdentifier == AppBundleID.dsh else { return }
        reconcileFallbackPolling(excludingPID: pid)
        scheduleDrain()
    }

    private func installDirectoryWatcher() {
        directorySource?.cancel()
        directorySource = nil
        guard installDirectoryWatcherEnabled, isRunning else { return }

        let fd = open(store.requestsDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .revoke],
            queue: DispatchQueue.main
        )
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                if flags.contains(.delete) || flags.contains(.revoke) {
                    self.installDirectoryWatcher()
                }
                self.scheduleDrain()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        directorySource = source
    }

    private func reconcileFallbackPolling(excludingPID: pid_t?) {
        let shouldPoll = isRunning && isDSHRunningProvider(excludingPID)
        if shouldPoll {
            guard fallbackPollTask == nil else { return }
            fallbackPollGeneration &+= 1
            let generation = fallbackPollGeneration
            fallbackPollTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.fallbackPollGeneration == generation {
                        self.fallbackPollTask = nil
                    }
                }
                while !Task.isCancelled {
                    guard let self, self.isRunning, self.isDSHRunningProvider(nil) else { break }
                    do {
                        try await self.waitForPoll(self.pollInterval)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled, self.isRunning, self.isDSHRunningProvider(nil) else { break }
                    await self.drainOnce()
                }
            }
        } else {
            fallbackPollGeneration &+= 1
            fallbackPollTask?.cancel()
            fallbackPollTask = nil
        }
    }

    private func scheduleDrain() {
        guard isRunning else { return }
        if isDraining {
            needsAnotherPass = true
            return
        }
        guard drainTask == nil else {
            needsAnotherPass = true
            return
        }
        drainTaskGeneration &+= 1
        let generation = drainTaskGeneration
        drainTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.drainTaskGeneration == generation {
                    self.drainTask = nil
                }
            }
            await self?.drainOnce()
        }
    }

    public func drainOnce() async {
        guard isRunning else { return }
        if isDraining {
            needsAnotherPass = true
            return
        }
        isDraining = true
        defer { isDraining = false }

        repeat {
            needsAnotherPass = false
            drainPassCount += 1
            let pending = (try? store.pendingRequests()) ?? []
            var handledAny = false
            for request in pending {
                guard isRunning else { return }
                let receipt = await handler(request)
                try? store.consumeAndRecordReceipt(receipt)
                handledAny = true
            }
            if handledAny {
                onProcessed?()
            }
        } while needsAnotherPass && isRunning
    }
}
