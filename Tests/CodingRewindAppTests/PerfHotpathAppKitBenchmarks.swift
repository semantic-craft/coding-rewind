// SPDX-License-Identifier: MIT

import AppKit
import Darwin
import Foundation
import Testing
@testable import CodingRewindApp
@testable import CodingRewindCore

private func appBenchElapsedMs(_ start: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: ContinuousClock.now)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
}

private func appBenchStats(_ name: String, _ samples: [Double], extra: String = "") -> String {
    let sorted = samples.sorted()
    let p50 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.50)]
    let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
    let minV = sorted.first ?? 0
    let maxV = sorted.last ?? 0
    let base = String(
        format: "BENCH %-42s n=%2d p50=%8.3fms p95=%8.3fms min=%8.3fms max=%8.3fms",
        (name as NSString).utf8String!,
        samples.count, p50, p95, minV, maxV
    )
    return extra.isEmpty ? base : "\(base) | \(extra)"
}

private struct BenchUnusedCapturer: SelectionCapturing {
    func captureFrontmostSelection() async throws -> CapturedSelection {
        throw RewindError.emptySelection
    }
}

extension AppShortcutsTests {
    @Suite(.serialized)
    @MainActor
    struct PerfHotpathAppKitBenchmarks {
        private var enabled: Bool {
            ProcessInfo.processInfo.environment["CODING_REWIND_BENCH"] == "1"
        }

        private func drainRunLoop() {
            // Drain coalesced ViewObservation RunLoop.main.perform callbacks with zero artificial sleep.
            for _ in 0..<3 {
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
        }

        // Match whole AX identifiers. Buttons and badges share the card prefix.
        private func axViews(in root: NSView, matching ids: Set<String>) -> [NSView] {
            var matches: [NSView] = []
            func visit(_ view: NSView) {
                guard !view.isHidden else { return }
                if view.isAccessibilityElement(), ids.contains(view.accessibilityIdentifier()) {
                    matches.append(view)
                    return
                }
                for child in view.subviews { visit(child) }
            }
            visit(root)
            return matches
        }

        @discardableResult
        private func requireMounted(_ id: String, in root: NSView) throws -> NSView {
            let view = try #require(axViews(in: root, matching: [id]).first, "Missing AX element \(id)")
            try #require(view.window != nil && view.enclosingScrollView != nil, "Detached AX element \(id)")
            return view
        }

        private func mountMetrics(in root: NSView, cardIDs: Set<String>) throws -> String {
            let card = try #require(axViews(in: root, matching: cardIDs).first)
            let document = try #require(card.enclosingScrollView?.documentView)
            let mountedCards = axViews(in: document, matching: cardIDs).count
            try #require(mountedCards > 0)

            var info = task_vm_info_data_t()
            let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.stride
            var count = mach_msg_type_number_t(capacity)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            try #require(result == KERN_SUCCESS)
            return String(format: "mountedCards=%d rssMB=%.2f peakRSSMB=%.2f",
                          mountedCards, Double(info.resident_size) / 1_048_576,
                          Double(info.resident_size_peak) / 1_048_576)
        }

        private func scrollBento(_ scroll: NSScrollView, window: NSWindow, cardIDs: Set<String>) throws -> [Double] {
            let document = try #require(scroll.documentView)
            let clip = scroll.contentView
            var samples: [Double] = []
            var direction: CGFloat = document.isFlipped ? 1 : -1
            for _ in 0..<10 {
                let before = scroll.documentVisibleRect
                try #require(before.height > 0 && document.bounds.height >= 2 * before.height)
                // Reverse at an edge so every sample moves a full viewport.
                let next = before.offsetBy(dx: 0, dy: direction * before.height)
                if next.minY < document.bounds.minY || next.maxY > document.bounds.maxY {
                    direction *= -1
                }
                let target = before.offsetBy(dx: 0, dy: direction * before.height)
                let start = ContinuousClock.now
                clip.scroll(to: clip.convert(target, from: document).origin)
                scroll.reflectScrolledClipView(clip)
                drainRunLoop()
                window.layoutIfNeeded()
                samples.append(appBenchElapsedMs(start))

                let visible = scroll.documentVisibleRect
                try #require(abs(visible.minY - target.minY) <= 1)
                let mounted = axViews(in: document, matching: cardIDs)
                let hit = mounted.contains { card in
                    card.window === window && card.convert(card.bounds, to: document).intersects(target.intersection(visible))
                }
                try #require(hit, "No Bento card mounted in viewport \(visible)")
            }
            return samples
        }

        private func makeDataset(count: Int, now: Date) -> ([PlaceRecord], [SnippetRecord], [RewindCard]) {
            let places: [PlaceRecord] = (0..<20).map { idx in
                PlaceRecord(
                    ref: PlaceRef(kind: idx % 2 == 0 ? .project : .topic, slug: PlaceSlug("p-\(idx)")!),
                    title: "Place \(idx)",
                    aliases: ["alias\(idx)"]
                )
            }
            let roles: [SnippetRole?] = [.claim, .question, .evidence, .decision, nil]
            let colors: [SnippetColor?] = [.amber, .blue, .green, .purple, .rose, nil]
            let snippets: [SnippetRecord] = (0..<count).map { i in
                let id = String(format: "rw-ui-%04d", i)
                let place = places[i % places.count].ref
                let role = roles[i % roles.count]
                let color = colors[i % colors.count]
                var tags = ["#rewind/ready", "#source/antigravity", "#\(place.tag)"]
                if let color { tags.append("#\(color.tag)") }
                if let role { tags.append("#\(role.tag)") }
                let links = (i > 0 && i % 12 == 0)
                    ? [SnippetLink(kind: .contradicts, targetID: String(format: "rw-ui-%04d", i - 1), rationale: "tension")]
                    : []
                return SnippetRecord(
                    id: id,
                    status: .ready,
                    sourcePlatform: i % 2 == 0 ? "antigravity" : "chatgpt",
                    title: "Render Card \(i) — AppKit Frame Time Test",
                    sessionTopic: "Session \(i % 60)",
                    contextSummary: "Summary for render card \(i) measuring AppKit layout and frame latency",
                    keywords: ["appkit", "frame", "perf", "kw\(i % 15)"],
                    sourceTitle: i % 2 == 0 ? "Antigravity" : "ChatGPT",
                    sourceURL: i % 2 == 0 ? "conversation://conv-\(i % 60)" : "https://chatgpt.com/c/s-\(i % 60)",
                    verbatimText: i % 3 == 0
                        ? "```swift\nlet frameBudgetMs = 8.33\nfunc render_\(i)() { print(\(i)) }\n```\nProse line for card \(i)."
                        : "Line one of card \(i) discussing pure AppKit virtualization, NSCollectionView reuse, and zero layout thrashing.\nLine two with additional detail.",
                    createdAt: now.addingTimeInterval(-Double(i) * 900),
                    dataOrigin: .remote,
                    tags: tags,
                    links: links
                )
            }
            let hotCards = snippets.prefix(120).map(LibraryProjector.synthesizeRewindCard(from:))
            return (places, snippets, hotCards)
        }

        private func makeTempDir() throws -> URL {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let dir = repoRoot.appendingPathComponent(".test-data/bench-ui-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        @Test("Bench R2/R3: Pure AppKit Library & HUD frame times (N=120 default, N=500 when CODING_REWIND_BENCH_LARGE_UI=1)")
        func benchAppKitLibraryAndHUD() async throws {
            guard enabled else { return }
            let defaults = AppShortcutsTests.defaults
            defer {
                // Flush the shared QA suite before removing its file so cfprefsd cannot write it back later.
                let suite = "dev.codingrewind.qa.tests"
                defaults.removePersistentDomain(forName: suite)
                _ = CFPreferencesAppSynchronize(suite as CFString)
                let plist = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Preferences/\(suite).plist")
                try? FileManager.default.removeItem(at: plist)
            }
            _ = NSApplication.shared
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let cardCount = ProcessInfo.processInfo.environment["CODING_REWIND_BENCH_LARGE_UI"] == "1" ? 500 : 120
            let tag = "N\(cardCount)"
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let (places, snippets, hotCards) = makeDataset(count: cardCount, now: now)

            let paths = try StoragePaths(dataDirectoryURL: dir)
            let coordinator = try AppCoordinator(
                paths: paths,
                environment: [StoragePaths.qaEnvironmentKey: "1"],
                capturer: BenchUnusedCapturer(),
                language: .zhHans
            )
            coordinator.places = places
            coordinator.cards = hotCards
            coordinator.libraryRecords = snippets
            coordinator.libraryFocusedClipID = snippets[0].id
            let visibleIDs = coordinator.libraryProjection.visibleItems.map(\.id)
            try #require(visibleIDs.count == cardCount)
            let bentoIDs = Set(visibleIDs.map(AXID.Library.card))

            let focusModel = LibraryWindowFocusModel()
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )

            // R2a: Initial mount + first layout pass (Bento Grid)
            let mountStart = ContinuousClock.now
            let root = LibrarySplitRootView(
                coordinator: coordinator,
                focusModel: focusModel,
                onCommand: { _ in },
                onResignTextInput: {}
            )
            window.contentView = root
            window.layoutIfNeeded()
            let mountMs = appBenchElapsedMs(mountStart)
            defer {
                if window.contentView === root {
                    root.stopObserving()
                    window.contentView = nil
                }
            }
            print(appBenchStats("R2a_AppKit_LibraryBento_InitMount_\(tag)", [mountMs],
                                extra: try mountMetrics(in: root, cardIDs: bentoIDs)))
            fflush(stdout)

            // R2b: Focus step x 10 (Bento Grid)
            var focusSamples: [Double] = []
            for i in 1...10 {
                let t0 = ContinuousClock.now
                coordinator.libraryFocusedClipID = snippets[i].id
                drainRunLoop()
                window.layoutIfNeeded()
                focusSamples.append(appBenchElapsedMs(t0))
                try requireMounted(AXID.Library.card(snippets[i].id), in: root)
            }
            print(appBenchStats("R2b_AppKit_LibraryBento_FocusStep_\(tag)", focusSamples))
            fflush(stdout)

            // R2b: Include the keyboard intent's detail-loading path on the next ten cards.
            var intentSamples: [Double] = []
            for id in visibleIDs[11...20] {
                let t0 = ContinuousClock.now
                await coordinator.handleLibraryIntent(.stepFocus(delta: 1))
                drainRunLoop()
                window.layoutIfNeeded()
                intentSamples.append(appBenchElapsedMs(t0))
                try #require(coordinator.libraryFocusedClipID == id)
                try requireMounted(AXID.Library.card(id), in: root)
            }
            print(appBenchStats("R2b_IntentStepFocus_\(tag)", intentSamples))
            fflush(stdout)

            // R2c: Toggle checked x 10 (Bento Grid)
            coordinator.libraryFocusedClipID = snippets[0].id
            drainRunLoop()
            window.layoutIfNeeded()
            try requireMounted(AXID.Library.card(snippets[0].id), in: root)
            var checkSamples: [Double] = []
            for i in 0..<10 {
                let id = snippets[i % 5].id
                let t0 = ContinuousClock.now
                coordinator.toggleCheck(for: id)
                drainRunLoop()
                window.layoutIfNeeded()
                checkSamples.append(appBenchElapsedMs(t0))
                let card = try requireMounted(AXID.Library.card(id), in: root)
                let check = try requireMounted(AXID.Library.cardCheck(id), in: card)
                try #require(check.isAccessibilitySelected() == (i < 5), "Incorrect check state for \(id)")
            }
            coordinator.checkedCardIDs.removeAll()
            drainRunLoop()
            print(appBenchStats("R2c_AppKit_LibraryBento_ToggleCheck_\(tag)", checkSamples))
            fflush(stdout)

            // R2d: Resize across column count threshold (1280 <-> 860) x 6
            var resizeSamples: [Double] = []
            for i in 0..<6 {
                let width: CGFloat = i % 2 == 0 ? 860 : 1280
                let t0 = ContinuousClock.now
                window.setContentSize(NSSize(width: width, height: 800))
                window.layoutIfNeeded()
                resizeSamples.append(appBenchElapsedMs(t0))
            }
            print(appBenchStats("R2d_AppKit_LibraryBento_ResizeCols_\(tag)", resizeSamples))
            fflush(stdout)

            // R2g must run before switching away from Bento.
            let first = try requireMounted(AXID.Library.card(snippets[0].id), in: root)
            let scroll = try #require(first.enclosingScrollView)
            let scrollSamples = try scrollBento(scroll, window: window, cardIDs: bentoIDs)
            print(appBenchStats("R2g_AppKit_LibraryBento_Scroll_\(tag)", scrollSamples,
                                extra: try mountMetrics(in: root, cardIDs: bentoIDs)))
            fflush(stdout)

            // R2e: Switch to ReadingStrip + focus step x 10
            let rsSwitchStart = ContinuousClock.now
            coordinator.libraryLayoutMode = .readingStrip
            drainRunLoop()
            window.layoutIfNeeded()
            let rsSwitchMs = appBenchElapsedMs(rsSwitchStart)
            let readingIDs = Set(visibleIDs.map { AXID.Library.readingStripRow($0) })
            print(appBenchStats("R2e0_AppKit_ReadingStrip_Switch_\(tag)", [rsSwitchMs],
                                extra: try mountMetrics(in: root, cardIDs: readingIDs)))
            fflush(stdout)

            var rsFocusSamples: [Double] = []
            for i in 1...10 {
                let t0 = ContinuousClock.now
                coordinator.libraryFocusedClipID = snippets[i].id
                drainRunLoop()
                window.layoutIfNeeded()
                rsFocusSamples.append(appBenchElapsedMs(t0))
                try requireMounted(AXID.Library.readingStripRow(snippets[i].id), in: root)
            }
            print(appBenchStats("R2e_AppKit_ReadingStrip_FocusStep_\(tag)", rsFocusSamples))
            fflush(stdout)

            // R2f: Switch to SessionTimeline + focus step across sessions x 10
            let stSwitchStart = ContinuousClock.now
            coordinator.libraryLayoutMode = .sessionTimeline
            drainRunLoop()
            window.layoutIfNeeded()
            let stSwitchMs = appBenchElapsedMs(stSwitchStart)
            let sessionIDs = Set(visibleIDs.map(AXID.Library.sessionCard))
            print(appBenchStats("R2f0_AppKit_SessionTimeline_Switch_\(tag)", [stSwitchMs],
                                extra: try mountMetrics(in: root, cardIDs: sessionIDs)))
            fflush(stdout)

            var stFocusSamples: [Double] = []
            for i in 1...10 {
                let t0 = ContinuousClock.now
                coordinator.libraryFocusedClipID = snippets[i].id
                drainRunLoop()
                window.layoutIfNeeded()
                stFocusSamples.append(appBenchElapsedMs(t0))
                try requireMounted(AXID.Library.sessionCard(snippets[i].id), in: root)
            }
            print(appBenchStats("R2f_AppKit_SessionTimeline_Focus_\(tag)", stFocusSamples))
            fflush(stdout)

            root.stopObserving()
            window.contentView = nil

            // R3: QuickPeekHUDRootView in .allHistory
            let shortcuts = AppShortcuts(language: .zhHans, onCommand: { _ in })
            defer { shortcuts.stop() }
            let hudFocus = QuickPeekHUDFocusModel()
            coordinator.hudSection = .allHistory
            let hudWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 520),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            let hudMountStart = ContinuousClock.now
            let hudRoot = QuickPeekHUDRootView(
                coordinator: coordinator,
                shortcuts: shortcuts,
                updater: nil,
                focusModel: hudFocus,
                onClose: {},
                onCommand: { _ in },
                onResignTextInput: {},
                onRequestKeyFocus: {}
            )
            hudWindow.contentView = hudRoot
            hudWindow.layoutIfNeeded()
            let hudMountMs = appBenchElapsedMs(hudMountStart)
            defer {
                hudRoot.stopObserving()
                hudWindow.contentView = nil
            }
            let hudIDs = Set(visibleIDs.map(AXID.HUD.card))
            print(appBenchStats("R3a_AppKit_HUD_AllHistory_Mount_\(tag)", [hudMountMs],
                                extra: try mountMetrics(in: hudRoot, cardIDs: hudIDs)))
            fflush(stdout)

            var hudFocusSamples: [Double] = []
            for i in 1...10 {
                let t0 = ContinuousClock.now
                coordinator.focusHUDCard(id: snippets[i].id)
                drainRunLoop()
                hudWindow.layoutIfNeeded()
                hudFocusSamples.append(appBenchElapsedMs(t0))
                try #require(coordinator.focusedCardID == snippets[i].id)
                try requireMounted(AXID.HUD.card(snippets[i].id), in: hudRoot)
            }
            print(appBenchStats("R3b_AppKit_HUD_AllHistory_Focus_\(tag)", hudFocusSamples))
            fflush(stdout)
        }
    }
}
