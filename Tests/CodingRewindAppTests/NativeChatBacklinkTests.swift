// SPDX-License-Identifier: MIT

@testable import CodingRewindApp
import CodingRewindCore
import Foundation
import Testing

@MainActor
struct NativeChatBacklinkTests {
    @Test("Native backlinks accept private conversation routes and reject share pages")
    func privateConversationRoutes() {
        let chat = "https://chatgpt.com/c/6af73726-57f0-83ea-867d-2d978b46c049"
        let projectChat = "https://chatgpt.com/g/g-p-68123abc/c/67fe1234-5678-8001-9abc-def012345678"
        let gemini = "https://gemini.google.com/app/590689084552ffa1?pli=1"
        #expect(NativeChatBacklink.conversationURL(chat, host: .chatGPT)?.absoluteString == chat)
        #expect(NativeChatBacklink.conversationURL(projectChat, host: .chatGPT)?.absoluteString == projectChat)
        #expect(NativeChatBacklink.conversationURL(gemini, host: .gemini)?.absoluteString == gemini)
        #expect(NativeChatBacklink.conversationURL("https://chatgpt.com/share/6af73726-57f0-83ea-867d-2d978b46c049", host: .chatGPT) == nil)
        #expect(NativeChatBacklink.conversationURL("https://chatgpt.com/codex/tasks/67fe1234-5678-8001-9abc-def012345678", host: .chatGPT) == nil)
        #expect(NativeChatBacklink.conversationURL("https://chatgpt.com/codex/c/67fe1234-5678-8001-9abc-def012345678", host: .chatGPT) == nil)
        #expect(NativeChatBacklink.conversationURL("https://chatgpt.com/c/not-a-uuid", host: .chatGPT) == nil)
        #expect(NativeChatBacklink.conversationURL("https://chatgpt.com/g/g-p-68123abc/c/not-a-uuid", host: .chatGPT) == nil)
        #expect(NativeChatBacklink.conversationURL("https://gemini.google.com/share/590689084552ffa1", host: .gemini) == nil)
        #expect(NativeChatBacklink.conversationURL("app://-/index.html", host: .chatGPT) == nil)
        #expect(NativeChatBacklink.conversationURL(gemini, host: .chatGPT) == nil)
    }

    @Test("Session URL cache avoids repeat browser flash, prefers passive AX URL, and invalidates on title, fingerprint, or TTL change")
    func sessionCacheHitInvalidationPassivePreferenceAndTTL() async throws {
        let cache = NativeChatBacklink.SessionURLCache(ttl: 30 * 60, maxEntries: 4)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let firstMsgFP = try #require(NativeChatBacklink.firstMessageFingerprint(from: [
            .gap,
            .message(.init(role: .user, renderedText: "Explain Swift actor isolation")),
            .message(.init(role: .assistant, renderedText: "Actors protect mutable state."))
        ]))
        let sameConvLaterFP = try #require(NativeChatBacklink.firstMessageFingerprint(from: [
            .gap,
            .message(.init(role: .user, renderedText: "Explain Swift actor isolation")),
            .message(.init(role: .assistant, renderedText: "Actors protect mutable state.")),
            .message(.init(role: .user, renderedText: "What about MainActor?"))
        ]))
        let differentConvFP = try #require(NativeChatBacklink.firstMessageFingerprint(from: [
            .message(.init(role: .user, renderedText: "Explain SQLite WAL mode"))
        ]))
        #expect(firstMsgFP == sameConvLaterFP)
        #expect(firstMsgFP != differentConvFP)

        let keyA = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.chatGPTDesktop,
            host: .chatGPT,
            windowIdentity: "win:101",
            title: "ChatGPT",
            firstMessageFingerprint: firstMsgFP
        ))
        let urlA = try #require(URL(string: "https://chatgpt.com/c/6af73726-57f0-83ea-867d-2d978b46c049"))
        let urlB = try #require(URL(string: "https://chatgpt.com/c/67fe1234-5678-8001-9abc-def012345678"))
        let urlC = try #require(URL(string: "https://chatgpt.com/c/11111111-2222-3333-4444-555555555555"))

        var activeCaptureCount = 0
        // 1. First clip misses cache and calls active capture once when interactive capture is explicitly enabled.
        let resolved1 = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: keyA,
            cache: cache,
            now: t0,
            allowInteractiveMenuCapture: true,
            activeCapture: {
                activeCaptureCount += 1
                return urlA
            }
        )
        #expect(resolved1 == urlA)
        #expect(activeCaptureCount == 1)

        // 2. Repeat clip in the same conversation (even 29m59s later, with more replies added) hits cache with 0 active captures.
        let keyALater = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.chatGPTDesktop,
            host: .chatGPT,
            windowIdentity: "win:101",
            title: "ChatGPT",
            firstMessageFingerprint: sameConvLaterFP
        ))
        let resolved2 = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: keyALater,
            cache: cache,
            now: t0.addingTimeInterval(29 * 60 + 59),
            allowInteractiveMenuCapture: true,
            activeCapture: {
                activeCaptureCount += 1
                return urlB
            }
        )
        #expect(resolved2 == urlA)
        #expect(activeCaptureCount == 1)

        // 3. First-message fingerprint change invalidates cache and runs active capture for the new conversation.
        let keyDiffMsg = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.chatGPTDesktop,
            host: .chatGPT,
            windowIdentity: "win:101",
            title: "ChatGPT",
            firstMessageFingerprint: differentConvFP
        ))
        let resolvedDiffMsg = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: keyDiffMsg,
            cache: cache,
            now: t0.addingTimeInterval(60),
            allowInteractiveMenuCapture: true,
            activeCapture: {
                activeCaptureCount += 1
                return urlB
            }
        )
        #expect(resolvedDiffMsg == urlB)
        #expect(activeCaptureCount == 2)

        // 4. Title change invalidates cache even if first message fingerprint matches.
        let keyDiffTitle = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.chatGPTDesktop,
            host: .chatGPT,
            windowIdentity: "win:101",
            title: "Swift Actor Isolation",
            firstMessageFingerprint: firstMsgFP
        ))
        let resolvedDiffTitle = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: keyDiffTitle,
            cache: cache,
            now: t0.addingTimeInterval(120),
            allowInteractiveMenuCapture: true,
            activeCapture: {
                activeCaptureCount += 1
                return urlC
            }
        )
        #expect(resolvedDiffTitle == urlC)
        #expect(activeCaptureCount == 3)

        // 5. Passive AX document URL always takes precedence over cached entry and updates cache without flashing.
        let resolvedPassive = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: urlB.absoluteString,
            sessionKey: keyA,
            cache: cache,
            now: t0.addingTimeInterval(180),
            allowInteractiveMenuCapture: true,
            activeCapture: {
                activeCaptureCount += 1
                return urlA
            }
        )
        #expect(resolvedPassive == urlB)
        #expect(activeCaptureCount == 3)
        #expect(cache.lookup(for: keyA, host: .chatGPT, now: t0.addingTimeInterval(181)) == urlB)

        // 6. TTL expiry (>= 30 min after last store) evicts cached URL and refreshes via active capture.
        let resolvedExpired = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: keyA,
            cache: cache,
            now: t0.addingTimeInterval(180 + 30 * 60),
            allowInteractiveMenuCapture: true,
            activeCapture: {
                activeCaptureCount += 1
                return urlA
            }
        )
        #expect(resolvedExpired == urlA)
        #expect(activeCaptureCount == 4)
    }

    @Test("SessionKey refuses generic titles without a first-message fingerprint and Gemini normalizes prefix")
    func sessionKeySafetyAndGeminiNormalization() async throws {
        // Generic title + nil fingerprint must NOT produce a cache key (prevents leaking URLs across chats).
        #expect(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.chatGPTDesktop,
            host: .chatGPT,
            windowIdentity: "win:1",
            title: "ChatGPT",
            firstMessageFingerprint: nil
        ) == nil)
        #expect(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.gemini,
            host: .gemini,
            windowIdentity: "win:2",
            title: "Gemini",
            firstMessageFingerprint: nil
        ) == nil)
        #expect(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.gemini,
            host: .gemini,
            windowIdentity: "win:2",
            title: nil,
            firstMessageFingerprint: nil
        ) == nil)

        // Specific Gemini title normalizes "Gemini - " prefix and caches repeat clips.
        let geminiKey1 = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.gemini,
            host: .gemini,
            windowIdentity: "win:20",
            title: "Gemini - Performance Audit",
            firstMessageFingerprint: nil
        ))
        let geminiKey2 = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.gemini,
            host: .gemini,
            windowIdentity: "win:20",
            title: "Performance Audit",
            firstMessageFingerprint: nil
        ))
        #expect(geminiKey1 == geminiKey2)

        let cache = NativeChatBacklink.SessionURLCache(ttl: 600, maxEntries: 2)
        let geminiURL = try #require(URL(string: "https://gemini.google.com/app/590689084552ffa1"))
        var calls = 0
        let first = await NativeChatBacklink.resolve(
            host: .gemini,
            documentURL: nil,
            sessionKey: geminiKey1,
            cache: cache,
            allowInteractiveMenuCapture: true,
            activeCapture: {
                calls += 1
                return geminiURL
            }
        )
        let second = await NativeChatBacklink.resolve(
            host: .gemini,
            documentURL: nil,
            sessionKey: geminiKey2,
            cache: cache,
            allowInteractiveMenuCapture: true,
            activeCapture: {
                calls += 1
                return geminiURL
            }
        )
        #expect(first == geminiURL)
        #expect(second == geminiURL)
        #expect(calls == 1)

        // When sessionKey is nil (unidentifiable conversation), activeCapture is NOT cached.
        let uncached1 = await NativeChatBacklink.resolve(
            host: .gemini,
            documentURL: nil,
            sessionKey: nil,
            cache: cache,
            allowInteractiveMenuCapture: true,
            activeCapture: {
                calls += 1
                return geminiURL
            }
        )
        let uncached2 = await NativeChatBacklink.resolve(
            host: .gemini,
            documentURL: nil,
            sessionKey: nil,
            cache: cache,
            allowInteractiveMenuCapture: true,
            activeCapture: {
                calls += 1
                return geminiURL
            }
        )
        #expect(uncached1 == geminiURL)
        #expect(uncached2 == geminiURL)
        #expect(calls == 3)
    }

    @Test("Interactive menu capture is OFF by default while passive AX URL and SessionURLCache still resolve")
    func interactiveMenuCaptureDisabledByDefaultPreservesPassiveAndCache() async throws {
        let cache = NativeChatBacklink.SessionURLCache(ttl: 600, maxEntries: 4)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let key = try #require(NativeChatBacklink.SessionKey(
            bundleIdentifier: AppBundleID.chatGPTDesktop,
            host: .chatGPT,
            windowIdentity: "win:77",
            title: "Zero-Flash Paper Review",
            firstMessageFingerprint: "fp-zero-flash"
        ))
        let chatURL = try #require(URL(string: "https://chatgpt.com/c/6af73726-57f0-83ea-867d-2d978b46c049"))

        var activeCaptureCalls = 0
        // Default allowInteractiveMenuCapture == false -> never triggers interactive menu clicking on miss.
        let missed = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: key,
            cache: cache,
            now: t0,
            activeCapture: {
                activeCaptureCalls += 1
                return chatURL
            }
        )
        #expect(missed == nil)
        #expect(activeCaptureCalls == 0)

        // Passive AX documentURL still resolves and populates SessionURLCache.
        let passive = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: chatURL.absoluteString,
            sessionKey: key,
            cache: cache,
            now: t0.addingTimeInterval(5),
            activeCapture: {
                activeCaptureCalls += 1
                return nil
            }
        )
        #expect(passive == chatURL)
        #expect(activeCaptureCalls == 0)

        // Subsequent capture without documentURL hits SessionURLCache without interactive capture.
        let cached = await NativeChatBacklink.resolve(
            host: .chatGPT,
            documentURL: nil,
            sessionKey: key,
            cache: cache,
            now: t0.addingTimeInterval(15),
            activeCapture: {
                activeCaptureCalls += 1
                return nil
            }
        )
        #expect(cached == chatURL)
        #expect(activeCaptureCalls == 0)

        // Capturer initializer variants remain backward-compatible and accept allowInteractiveBacklinkProvider.
        let _ = MacOSAccessibilitySelectionCapturer()
        let _ = MacOSAccessibilitySelectionCapturer { nil }
        let _ = MacOSAccessibilitySelectionCapturer(allowInteractiveBacklinkProvider: { true })
        let _ = MacOSAccessibilitySelectionCapturer(
            fallbackApplicationProvider: { nil },
            allowInteractiveBacklinkProvider: { false }
        )
    }
}
