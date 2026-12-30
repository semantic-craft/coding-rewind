// SPDX-License-Identifier: MIT

import CodingRewindCore
import Darwin
import Dispatch
import Foundation

private func executableIdentity(at url: URL) -> String? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
}

private final class SidecarRunner: @unchecked Sendable {
    private let store: ConversationHandoffStore
    private var worker: (directory: ino_t, instance: ConversationSidecarWorker)?
    private var handoffInode: ino_t? {
        var info = stat()
        return lstat(store.directory.path, &info) == 0 ? info.st_ino : nil
    }
    private var requestsDirectory: URL { store.directory.appendingPathComponent("requests", isDirectory: true) }
    private var handoffWatcher: DispatchSourceFileSystemObject?
    private let environment: [String: String]
    private let executable: URL
    private let initialIdentity: String
    private var nextRecovery: Date
    private var requestWatcher: DispatchSourceFileSystemObject?
    private var upgradeWatcher: DispatchSourceFileSystemObject?
    private var sweepTimer: DispatchSourceTimer?

    init(
        store: ConversationHandoffStore,
        environment: [String: String],
        executable: URL,
        initialIdentity: String
    ) {
        self.store = store
        self.environment = environment
        self.executable = executable
        self.initialIdentity = initialIdentity
        self.nextRecovery = Date().addingTimeInterval(3600)
    }

    func start(on queue: DispatchQueue) {
        queue.async { [weak self] in
            guard let self else { return }
            self.installRequestWatcher(on: queue)
            self.installUpgradeWatcher(on: queue)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.sweepTimer = timer
            self.scheduleSweep()
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if self.handoffWatcher == nil || self.requestWatcher == nil {
                    self.installRequestWatcher(on: queue)
                }
                if self.upgradeWatcher == nil {
                    self.installUpgradeWatcher(on: queue)
                }
                self.scheduleSweep()
                self.runCycle()
            }
            timer.resume()

            self.runCycle()
        }
    }

    private func scheduleSweep() {
        let legacy = ProcessInfo.processInfo.environment["CODING_REWIND_NO_IDLE_WATCHER_OPT"] == "1"
        let slow = handoffWatcher != nil && requestWatcher != nil && upgradeWatcher != nil && !legacy
        let interval = DispatchTimeInterval.seconds(slow ? 60 : 5)
        let leeway: DispatchTimeInterval = slow ? .seconds(5) : .milliseconds(500)
        sweepTimer?.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
    }

    private func installRequestWatcher(on queue: DispatchQueue) {
        handoffWatcher?.cancel()
        requestWatcher?.cancel()
        let invalidation: DispatchSource.FileSystemEvent = [.delete, .revoke, .rename]
        let onEvent: (DispatchSource.FileSystemEvent) -> Void = { [weak self] flags in
            guard let self else { return }
            if !flags.isDisjoint(with: invalidation) {
                self.installRequestWatcher(on: queue)
                self.scheduleSweep()
            }
            self.runCycle()
        }
        handoffWatcher = makeDirectoryWatcher(at: store.directory, on: queue, events: invalidation, onEvent: onEvent)
        requestWatcher = makeDirectoryWatcher(at: requestsDirectory, on: queue, onEvent: onEvent)
    }

    private func installUpgradeWatcher(on queue: DispatchQueue) {
        upgradeWatcher?.cancel()
        upgradeWatcher = nil
        let executableDir = executable.deletingLastPathComponent()
        upgradeWatcher = makeDirectoryWatcher(at: executableDir, on: queue) { [weak self] flags in
            guard let self else { return }
            if !flags.isDisjoint(with: [.delete, .revoke, .rename]) {
                self.installUpgradeWatcher(on: queue)
                self.scheduleSweep()
            }
            self.runCycle()
        }
    }

    private func makeDirectoryWatcher(
        at url: URL,
        on queue: DispatchQueue,
        events: DispatchSource.FileSystemEvent = [.write, .rename, .delete, .extend, .attrib, .revoke],
        onEvent: @escaping (DispatchSource.FileSystemEvent) -> Void
    ) -> DispatchSourceFileSystemObject? {
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: events,
            queue: queue
        )
        source.setEventHandler { [weak source] in
            guard let source, !source.isCancelled else { return }
            onEvent(source.data)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        return source
    }

    private func runCycle() {
        guard executableIdentity(at: executable) == initialIdentity else {
            exit(0)
        }
        // A queued request event can run before the parent rename notification.
        guard let directory = handoffInode else {
            worker = nil
            return
        }
        do {
            if worker?.directory != directory {
                worker = nil
                let current = try ConversationHandoffStore(dataDirectoryURL: store.directory.deletingLastPathComponent())
                worker = (directory, try ConversationSidecarWorker(store: current))
            }
            try worker?.instance.processPending { SidecarAgentAPI.invoke(prompt: $0.prompt, environment: environment) }
            let now = Date()
            if now >= nextRecovery {
                try store.recover(now: now)
                nextRecovery = now.addingTimeInterval(3600)
            }
        } catch {
            // The queue may have moved between writing a receipt and removing its request.
            guard handoffInode == directory, FileManager.default.fileExists(atPath: requestsDirectory.path) else { return }
            FileHandle.standardError.write(Data("Coding Rewind sidecar could not access its private queue.\n".utf8))
            exit(1)
        }
    }
}

// Retained at module scope so Swift cannot release the runner before `dispatchMain() -> Never`.
private nonisolated(unsafe) var activeRunner: SidecarRunner?

let arguments = CommandLine.arguments
guard arguments.count == 3, arguments[1] == "--data-dir", arguments[2].hasPrefix("/") else {
    exit(64)
}
do {
    let store = try ConversationHandoffStore(dataDirectoryURL: URL(fileURLWithPath: arguments[2], isDirectory: true))
    let environment = ProcessInfo.processInfo.environment
    let executable = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
    guard let identity = executableIdentity(at: executable) else { exit(1) }

    let queue = DispatchQueue(label: "dev.codingrewind.sidecar.loop")
    let runner = SidecarRunner(
        store: store,
        environment: environment,
        executable: executable,
        initialIdentity: identity
    )
    activeRunner = runner
    runner.start(on: queue)
    dispatchMain()
} catch {
    FileHandle.standardError.write(Data("Coding Rewind sidecar could not access its private queue.\n".utf8))
    exit(1)
}
