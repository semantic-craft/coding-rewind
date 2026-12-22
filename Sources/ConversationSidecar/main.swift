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
    private var sources: [any DispatchSourceProtocol] = []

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
        let requestsDir = store.directory.appendingPathComponent("requests", isDirectory: true)
        if let requestWatcher = makeDirectoryWatcher(at: requestsDir, on: queue) {
            sources.append(requestWatcher)
        }
        let executableDir = executable.deletingLastPathComponent()
        if let upgradeWatcher = makeDirectoryWatcher(at: executableDir, on: queue) {
            sources.append(upgradeWatcher)
        }

        let sweepTimer = DispatchSource.makeTimerSource(queue: queue)
        sweepTimer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .milliseconds(500))
        sweepTimer.setEventHandler { [weak self] in
            self?.runCycle()
        }
        sweepTimer.resume()
        sources.append(sweepTimer)

        queue.async { [weak self] in
            self?.runCycle()
        }
    }

    private func makeDirectoryWatcher(at url: URL, on queue: DispatchQueue) -> DispatchSourceFileSystemObject? {
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.runCycle()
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
    runner.start(on: queue)
    withExtendedLifetime(runner) {
        dispatchMain()
    }
} catch {
    FileHandle.standardError.write(Data("Coding Rewind sidecar could not access its private queue.\n".utf8))
    exit(1)
}
