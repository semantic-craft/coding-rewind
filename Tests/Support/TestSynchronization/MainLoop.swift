// SPDX-License-Identifier: MIT

import Foundation

/// Swift Testing may drive the main queue without running NSApplication.run().
/// Cross queued main-actor work, then service already pending run-loop sources.
@MainActor
public func nextMainTurn() async throws {
    try Task.checkCancellation()
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async {
            autoreleasepool {
                _ = CFRunLoopRunInMode(.defaultMode, 0, true)
            }
            continuation.resume()
        }
    }
}

@MainActor
public func waitForState(
    timeout: TimeInterval = 2,
    _ condition: @MainActor () -> Bool
) async throws -> Bool {
    if condition() { return true }
    var timedOut = false
    let watchdog = DispatchSource.makeTimerSource(queue: .main)
    watchdog.schedule(deadline: .now() + timeout)
    watchdog.setEventHandler { timedOut = true }
    watchdog.activate()
    defer { watchdog.cancel() }
    repeat {
        try await nextMainTurn()
        if condition() { return true }
    } while !timedOut
    return false
}
