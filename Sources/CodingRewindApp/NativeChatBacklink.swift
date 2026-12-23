// SPDX-License-Identifier: MIT

import AppKit
import ApplicationServices
import CodingRewindCore
import CryptoKit
import Foundation

@MainActor
enum NativeChatBacklink {
    package struct SessionKey: Hashable, Sendable {
        package let bundleIdentifier: String
        package let windowIdentity: String
        package let title: String
        package let firstMessageFingerprint: String?

        package init?(
            bundleIdentifier: String,
            host: NativeChatHost,
            windowIdentity: String,
            title: String?,
            firstMessageFingerprint: String?
        ) {
            let normalizedBundle = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedBundle.isEmpty else { return nil }
            let normalizedTitle = NativeChatAXCapture.title(host: host, windowTitle: title)
            let trimmedFingerprint = firstMessageFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveFingerprint = (trimmedFingerprint?.isEmpty == false) ? trimmedFingerprint : nil

            let genericTitle = host == .chatGPT ? "ChatGPT" : "Gemini"
            let hasSpecificTitle = !normalizedTitle.isEmpty && normalizedTitle != genericTitle
            guard effectiveFingerprint != nil || hasSpecificTitle else {
                return nil
            }

            let trimmedWindow = windowIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
            self.bundleIdentifier = normalizedBundle
            self.windowIdentity = trimmedWindow.isEmpty ? normalizedTitle : trimmedWindow
            self.title = normalizedTitle
            self.firstMessageFingerprint = effectiveFingerprint
        }
    }

    @MainActor
    package final class SessionURLCache {
        package static let defaultTTL: TimeInterval = 30 * 60
        package static let defaultMaxEntries: Int = 64
        package static let shared = SessionURLCache()

        private struct Entry {
            let url: URL
            let host: NativeChatHost
            let expiresAt: Date
            var lastAccessedAt: Date
        }

        private let ttl: TimeInterval
        private let maxEntries: Int
        private var entries: [SessionKey: Entry] = [:]

        package init(ttl: TimeInterval = defaultTTL, maxEntries: Int = defaultMaxEntries) {
            self.ttl = max(0, ttl)
            self.maxEntries = max(1, maxEntries)
        }

        package var count: Int {
            entries.count
        }

        package func lookup(for key: SessionKey, host: NativeChatHost, now: Date = Date()) -> URL? {
            guard var entry = entries[key] else { return nil }
            guard entry.host == host, now < entry.expiresAt else {
                entries.removeValue(forKey: key)
                return nil
            }
            entry.lastAccessedAt = now
            entries[key] = entry
            return entry.url
        }

        package func store(_ url: URL, for key: SessionKey, host: NativeChatHost, now: Date = Date()) {
            guard ttl > 0,
                  let validated = NativeChatBacklink.conversationURL(url.absoluteString, host: host) else {
                return
            }
            pruneExpired(now: now)
            entries[key] = Entry(
                url: validated,
                host: host,
                expiresAt: now.addingTimeInterval(ttl),
                lastAccessedAt: now
            )
            if entries.count > maxEntries,
               let oldestKey = entries.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt })?.key {
                entries.removeValue(forKey: oldestKey)
            }
        }

        package func removeAll() {
            entries.removeAll()
        }

        private func pruneExpired(now: Date) {
            entries = entries.filter { now < $0.value.expiresAt }
        }
    }

    private struct BrowserTab {
        let id: Int32
        let url: String
    }

    package static func firstMessageFingerprint(
        from entries: [NativeConversationSnapshot.Entry]
    ) -> String? {
        for entry in entries {
            guard case .message(let message) = entry else { continue }
            let normalized = message.renderedText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            let canonical = "\(message.role.rawValue)\u{0}\(normalized)"
            let digest = SHA256.hash(data: Data(canonical.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    static func windowIdentity(for window: AXUIElement) -> String {
        if let windowNumber = AXSupport.int(window, "AXWindowNumber") {
            return "win:\(windowNumber)"
        }
        if let identifier = AXSupport.identifier(window)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            return "id:\(identifier)"
        }
        return "ax:\(CFHash(window))"
    }

    static func makeSessionKey(
        bundleIdentifier: String,
        observation: NativeChatAXCapture.Observation
    ) -> SessionKey? {
        SessionKey(
            bundleIdentifier: bundleIdentifier,
            host: observation.host,
            windowIdentity: windowIdentity(for: observation.window),
            title: observation.title,
            firstMessageFingerprint: firstMessageFingerprint(from: observation.messages.map(\.entry))
        )
    }

    static func resolve(
        host: NativeChatHost,
        bundleIdentifier: String,
        documentURL: String?,
        application: AXUIElement,
        observation: NativeChatAXCapture.Observation,
        cache: SessionURLCache = .shared,
        now: Date = Date(),
        allowInteractiveMenuCapture: Bool = false
    ) async -> URL? {
        let passiveDocumentURL = documentURL ?? AXSupport.string(observation.window, kAXDocumentAttribute)
        let sessionKey = makeSessionKey(bundleIdentifier: bundleIdentifier, observation: observation)
        return await resolve(
            host: host,
            documentURL: passiveDocumentURL,
            sessionKey: sessionKey,
            cache: cache,
            now: now,
            allowInteractiveMenuCapture: allowInteractiveMenuCapture,
            activeCapture: {
                await capture(host: host, application: application, window: observation.window)
            }
        )
    }

    package static func resolve(
        host: NativeChatHost,
        documentURL: String?,
        sessionKey: SessionKey?,
        cache: SessionURLCache,
        now: Date = Date(),
        allowInteractiveMenuCapture: Bool = false,
        activeCapture: @MainActor () async -> URL?
    ) async -> URL? {
        if let direct = documentURL.flatMap({ conversationURL($0, host: host) }) {
            if let sessionKey {
                cache.store(direct, for: sessionKey, host: host, now: now)
            }
            return direct
        }

        if let sessionKey, let cached = cache.lookup(for: sessionKey, host: host, now: now) {
            return cached
        }

        guard allowInteractiveMenuCapture else {
            return nil
        }

        guard let captured = await activeCapture(),
              let validated = conversationURL(captured.absoluteString, host: host) else {
            return nil
        }
        if let sessionKey {
            cache.store(validated, for: sessionKey, host: host, now: now)
        }
        return validated
    }

    static func capture(host: NativeChatHost, application: AXUIElement, window: AXUIElement) async -> URL? {
        let browser = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
        let usesChrome = browser.flatMap { Bundle(url: $0)?.bundleIdentifier } == AppBundleID.chrome
        guard host == .chatGPT || usesChrome else { return nil }
        let before = usesChrome ? browserTabs() : []
        guard let before else { return nil }
        let reader = LiveAXNodeReader.shared
        let initialNodes = AXTreeTraversal.nonMenuBarDescendants(from: window, using: reader)
        let originalWebAreas = initialNodes.filter { reader.role(of: $0) == "AXWebArea" }
        let originalCloseButtons = initialNodes.filter(isCloseTabButton)
        let previousIDs = Set(before.map(\.id))
        var pid: pid_t = 0
        guard AXUIElementGetPid(application, &pid) == .success,
              let source = NSRunningApplication(processIdentifier: pid) else { return nil }
        let button: AXUIElement?
        switch host {
        case .gemini:
            button = initialNodes.first { reader.identifier(of: $0) == "more_button" }
        case .chatGPT:
            button = initialNodes.first {
                reader.role(of: $0) == "AXPopUpButton"
                    && reader.title(of: $0) == "Chat actions"
                    && !ChatGPTAX.isSidebarElement($0, withinWindow: window, using: reader)
            }
        }
        guard let button else { return nil }
        source.activate()
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(application, kAXFocusedWindowAttribute as CFString, window)
        defer {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier == pid || front.bundleIdentifier == AppBundleID.chrome {
                source.activate()
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(application, kAXFocusedWindowAttribute as CFString, window)
            }
        }
        AXUIElementPerformAction(button, kAXPressAction as CFString)
        let labels = host == .gemini ? ["在浏览器中打开", "Open in browser"] : ["Open on chatgpt.com"]
        var item: AXUIElement?
        for _ in 0..<10 {
            item = menuElements(application: application, window: window).first {
                AXSupport.role($0) == "AXMenuItem" && labels.contains(AXSupport.title($0) ?? "")
            }
            if item != nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let item else {
            if let menu = menuElements(application: application, window: window).first(where: {
                AXSupport.role($0) == "AXMenu" && !AXSupport.children($0).isEmpty
            }) {
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            }
            return nil
        }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(100))
            if host == .chatGPT {
                let nodes = AXTreeTraversal.nonMenuBarDescendants(from: window, using: reader)
                let opened = nodes.filter { node in
                    reader.role(of: node) == "AXWebArea" && !originalWebAreas.contains { CFEqual($0, node) }
                }
                let urls = opened.compactMap { node -> URL? in
                    conversationURL(reader.urlString(of: node) ?? "", host: host)
                }
                if urls.count == 1 {
                    let closeButtons = nodes.filter { node in isCloseTabButton(node) && !originalCloseButtons.contains { CFEqual($0, node) } }
                    if closeButtons.count == 1 { AXUIElementPerformAction(closeButtons[0], kAXPressAction as CFString) }
                    return urls[0]
                }
            }
            guard usesChrome else { continue }
            guard let tabs = browserTabs() else { return nil }
            let candidates = tabs.filter { !previousIDs.contains($0.id) && conversationURL($0.url, host: host) != nil }
            guard candidates.count <= 1 else { return nil }
            if let tab = candidates.first, let url = conversationURL(tab.url, host: host) {
                close(tab)
                source.activate()
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(application, kAXFocusedWindowAttribute as CFString, window)
                for _ in 0..<10 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                       let focused = AXSupport.focusedWindow(application), CFEqual(focused, window) { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return url
            }
        }
        return nil
    }

    private static func isCloseTabButton(_ node: AXUIElement) -> Bool {
        guard AXSupport.role(node) == "AXButton", let title = AXSupport.title(node) else { return false }
        return title.hasPrefix("Close ") && title.hasSuffix(" tab")
    }

    private static func menuElements(application: AXUIElement, window: AXUIElement) -> [AXUIElement] {
        let reader = LiveAXNodeReader.shared
        return AXSupport.children(application).filter {
            reader.role(of: $0) != kAXWindowRole || CFEqual($0, window)
        }.flatMap { AXTreeTraversal.nonMenuBarDescendants(from: $0, using: reader) }
    }

    static func conversationURL(_ raw: String, host: NativeChatHost) -> URL? {
        guard let url = URL(string: raw), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.user == nil, parts.password == nil else { return nil }
        let components = parts.path.split(separator: "/")
        switch host {
        case .gemini:
            guard parts.host == "gemini.google.com", components.count == 2, components[0] == "app", !components[1].isEmpty else { return nil }
        case .chatGPT:
            guard parts.host == "chatgpt.com",
                  ((components.count == 2 && components[0] == "c")
                   || (components.count == 4 && components[0] == "g" && !components[1].isEmpty && components[2] == "c")),
                  let lastComponent = components.last,
                  UUID(uuidString: String(lastComponent)) != nil else { return nil }
        }
        return url
    }

    private static func browserTabs() -> [BrowserTab]? {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: AppBundleID.chrome).first != nil else { return [] }
        let script = """
        tell application id "\(AppBundleID.chrome)"
            set resultRows to {}
            repeat with w in windows
                repeat with t in tabs of w
                    set end of resultRows to {id of t, URL of t}
                end repeat
            end repeat
            return resultRows
        end tell
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: script)?.executeAndReturnError(&error), error == nil else { return nil }
        guard result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { index in
            guard let row = result.atIndex(index), let id = row.atIndex(1), let url = row.atIndex(2)?.stringValue else { return nil }
            return BrowserTab(id: id.int32Value, url: url)
        }
    }

    private static func close(_ tab: BrowserTab) {
        let escapedURL = tab.url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application id "\(AppBundleID.chrome)"
            repeat with w in windows
                repeat with t in tabs of w
                    if id of t is \(tab.id) and URL of t is "\(escapedURL)" then
                        close t
                        return
                    end if
                end repeat
            end repeat
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
    }
}
