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
    private let worker: ConversationSidecarWorker
    private let environment: [String: String]
    private let executable: URL
    private let initialIdentity: String
    private var nextRecovery: Date
    private var requestWatcher: DispatchSourceFileSystemObject?
    private var upgradeWatcher: DispatchSourceFileSystemObject?
    private var sweepTimer: DispatchSourceTimer?

    init(
        store: ConversationHandoffStore,
        worker: ConversationSidecarWorker,
        environment: [String: String],
        executable: URL,
        initialIdentity: String
    ) {
        self.store = store
        self.worker = worker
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
            timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in
                self?.runCycle()
            }
            timer.resume()
            self.sweepTimer = timer

            self.runCycle()
        }
    }

    private func installRequestWatcher(on queue: DispatchQueue) {
        requestWatcher?.cancel()
        requestWatcher = nil
        let requestsDir = store.directory.appendingPathComponent("requests", isDirectory: true)
        requestWatcher = makeDirectoryWatcher(at: requestsDir, on: queue) { [weak self] flags in
            guard let self else { return }
            if flags.contains(.delete) || flags.contains(.revoke) {
                self.installRequestWatcher(on: queue)
            }
            self.runCycle()
        }
    }

    private func installUpgradeWatcher(on queue: DispatchQueue) {
        upgradeWatcher?.cancel()
        upgradeWatcher = nil
        let executableDir = executable.deletingLastPathComponent()
        upgradeWatcher = makeDirectoryWatcher(at: executableDir, on: queue) { [weak self] flags in
            guard let self else { return }
            if flags.contains(.delete) || flags.contains(.revoke) {
                self.installUpgradeWatcher(on: queue)
            }
            self.runCycle()
        }
    }

    private func makeDirectoryWatcher(
        at url: URL,
        on queue: DispatchQueue,
        onEvent: @escaping (DispatchSource.FileSystemEvent) -> Void
    ) -> DispatchSourceFileSystemObject? {
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak source] in
            onEvent(source?.data ?? [])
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
        do {
            try worker.processPending { SidecarAgentAPI.invoke(prompt: $0.prompt, environment: environment) }
            let now = Date()
            if now >= nextRecovery {
                try store.recover(now: now)
                nextRecovery = now.addingTimeInterval(3600)
            }
        } catch {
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
    let worker = try ConversationSidecarWorker(store: store)
    let environment = ProcessInfo.processInfo.environment
    let executable = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
    guard let identity = executableIdentity(at: executable) else { exit(1) }

    let queue = DispatchQueue(label: "dev.codingrewind.sidecar.loop")
    let runner = SidecarRunner(
        store: store,
        worker: worker,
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
