// SPDX-License-Identifier: MIT

import Foundation

/// A buffered signal also covers completion before the waiter starts.
/// Timeouts are failure bounds only. No polling or sleeping worker threads.
public final class TestSignal: Sendable {
    private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    public init() {}

    public func signal() {
        events.continuation.yield()
    }

    public func wait(timeout: TimeInterval) async -> Bool {
        let timer = DispatchSource.makeTimerSource()
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [events] in events.continuation.finish() }
        timer.activate()
        defer { timer.cancel() }
        var iterator = events.stream.makeAsyncIterator()
        return await iterator.next() != nil
    }
}

/// Observe atomic renames in the parent directories. Recheck after registration
/// so an already published file or a change during setup cannot be missed.
public func waitForFiles(
    in directories: [URL], timeout: TimeInterval,
    process: Process? = nil,
    isolation: isolated (any Actor)? = #isolation,
    until ready: () throws -> Bool
) async throws -> Bool {
    let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var sources: [any DispatchSourceProtocol] = []
    defer {
        for source in sources { source.cancel() }
        events.continuation.finish()
    }
    let timer = DispatchSource.makeTimerSource()
    timer.schedule(deadline: .now() + timeout)
    timer.setEventHandler { events.continuation.finish() }
    timer.activate()
    sources.append(timer)

    for directory in directories {
        let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete])
        source.setRegistrationHandler { events.continuation.yield() }
        source.setEventHandler { events.continuation.yield() }
        source.setCancelHandler { close(fd) }
        source.activate()
        sources.append(source)
    }
    if let process {
        let exit = DispatchSource.makeProcessSource(identifier: process.processIdentifier, eventMask: .exit)
        exit.setEventHandler { events.continuation.finish() }
        exit.activate()
        sources.append(exit)
        if !process.isRunning { return try ready() }
    }
    for await _ in events.stream {
        if try ready() { return true }
    }
    try Task.checkCancellation()
    return false
}
