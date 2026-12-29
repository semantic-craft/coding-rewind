// SPDX-License-Identifier: MIT

import Foundation

extension AppCoordinator {
    /// Bind the desktop services together so a reopened conversation uses the same
    /// activation path as a direct handoff.
    package func connectDesktop(
        openURL: @escaping @MainActor (URL) -> Bool,
        exportOriginal: @escaping @MainActor (ClipOriginal) async throws -> Void,
        copyText: @escaping @MainActor (String) -> Void,
        wakeHost: @escaping @MainActor (ConversationHost) -> Void,
        activateHost: @escaping @MainActor (ConversationHost) -> Bool
    ) {
        onOpenURL = openURL
        onExportOriginal = exportOriginal
        onCopyText = copyText
        onWakeHost = wakeHost
        onActivateHostApp = activateHost
        onOpenConversation = { [weak self] reference in
            self?.onActivateHostApp?(reference.host) ?? false
        }
    }

    package func activateDeliveredConversation(_ reference: ConversationReference) {
        if reference.host == .dsh {
            _ = onActivateHostApp?(reference.host)
        }
    }

    package func openConfiguredMemos(ifUnconfigured: () -> Void) {
        guard let url = paths.resolveMemosBaseURL(environment: environment) else {
            ifUnconfigured()
            return
        }
        openURL(url)
    }

    public func exportOriginal(clipID: String) async {
        guard !isExportingOriginal, let onExportOriginal else { return }
        isExportingOriginal = true
        defer { isExportingOriginal = false }
        do {
            let original: ClipOriginal
            if let local = outbox.loadEntries().first(where: { $0.clientClipId == clipID })?.original {
                original = local
            } else {
                guard let baseURL = paths.resolveMemosBaseURL(environment: environment),
                      let token = KeychainTokenStore.resolveToken(environment: environment) else {
                    throw RewindError.missingCredentials
                }
                original = try await memosClient.downloadOriginal(clipID: clipID, baseURL: baseURL, token: token)
            }
            try await onExportOriginal(original)
        } catch {
            setErrorBanner(error)
        }
    }

    @discardableResult
    public func openURL(_ url: URL) -> Bool {
        guard onOpenURL?(url) == true else {
            setBanner(.openURLFailed(url.absoluteString), isError: true)
            return false
        }
        return true
    }

    @discardableResult
    public func openSource(for card: RewindCard) async -> Bool {
        await openSource(
            locator: card.sourceLocator,
            fingerprint: AntigravityActionRequest.normalizedFingerprint(card.verbatimText),
            stepIndex: card.messageAnchor?.stepIndex,
            turnIndex: card.messageAnchor?.turnIndex,
            role: card.messageAnchor?.role
        )
    }

    @discardableResult
    public func openSource(
        locator: SourceLocator?,
        fingerprint: String? = nil,
        stepIndex: Int? = nil,
        turnIndex: Int? = nil,
        role: MessageRole? = nil
    ) async -> Bool {
        guard let locator else { return false }
        switch locator {
        case .web(let url, _):
            return openURL(url)
        case .antigravitySession(let sessionID):
            let normalized = fingerprint.map(AntigravityActionRequest.normalizedFingerprint)
            let cleanedFingerprint = (normalized?.isEmpty == false) ? normalized : nil
            let request = AntigravityActionRequest.jumpToSnippet(
                sessionId: sessionID,
                fingerprint: cleanedFingerprint,
                stepIndex: stepIndex,
                turnIndex: turnIndex,
                role: role?.rawValue
            )
            let state = await antigravityActionRunner(request)
            if state == .succeeded {
                if onActivateHostApp?(.antigravity) != true {
                    onWakeHost?(.antigravity)
                }
                setBanner(.jumpedToAntigravityConversation, isError: false)
                return true
            }
            copySessionID(sessionID)
            return true
        case .dshSession(let sessionID):
            let opened = await dshActionRunner(sessionID)
            if opened {
                if onActivateHostApp?(.dsh) != true {
                    onWakeHost?(.dsh)
                }
                setBanner(.openedDSHConversation, isError: false)
                return true
            }
            onCopyText(sessionID)
            setBanner(.copiedDSHSessionFallback(sessionID), isError: false)
            return false
        }
    }

    public func performSourceAction(for card: RewindCard) {
        guard let locator = card.sourceLocator else { return }
        switch locator {
        case .web(let url, _):
            openURL(url)
        case .antigravitySession, .dshSession:
            Task { @MainActor [weak self] in
                _ = await self?.openSource(for: card)
            }
        }
    }

    @discardableResult
    public func insertIntoAntigravity(cards: [RewindCard]) async -> Bool {
        guard !cards.isEmpty else {
            setBanner(.selectAtLeastOneCard, isError: true)
            return false
        }
        let effectiveAIAccessMode = paths.resolveAIAccessMode(environment: environment)
        aiAccessMode = effectiveAIAccessMode
        let quoteText = ConversationPrompt.buildPrompt(
            for: cards,
            language: language,
            aiAccessMode: effectiveAIAccessMode
        )
        let request = AntigravityActionRequest.insertQuote(text: quoteText)
        let state = await antigravityActionRunner(request)
        if state == .succeeded {
            if onActivateHostApp?(.antigravity) != true {
                onWakeHost?(.antigravity)
            }
            setBanner(.insertedIntoAntigravityInput(count: cards.count), isError: false)
            return true
        }
        onCopyText(quoteText)
        setBanner(.copiedAntigravityQuoteFallback, isError: false)
        return false
    }

    public func copySessionID(_ sessionID: String) {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCopyText(trimmed)
        setBanner(.copiedSessionID(trimmed), isError: false)
    }

    public func copyClipText(_ text: String) {
        onCopyText(text)
        setBanner(.copiedClipText, isError: false)
    }

    public func copyClipWithContext(for card: RewindCard) {
        var headerLines: [String] = []
        if let title = card.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            headerLines.append("> **Title:** \(title)")
        }
        if let topic = card.sessionTopic?.trimmingCharacters(in: .whitespacesAndNewlines), !topic.isEmpty {
            headerLines.append("> **Session:** \(topic)")
        }
        if let summary = card.contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            headerLines.append("> **Context:** \(summary)")
        }
        if let detail = cachedCardDetails[card.id]?.context,
           !detail.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headerLines.append("> **Prompt:** \(detail.prompt.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        if !card.places.isEmpty {
            let placeLabels = card.places.map { "#\($0.tag) (\(placeTitle(for: $0)))" }.joined(separator: ", ")
            headerLines.append("> **Places:** \(placeLabels)")
        }
        let sourcePart = card.sourceURL.map { "[\(card.sourceTitle)](\($0))" } ?? card.sourceTitle
        headerLines.append("> **Source:** \(sourcePart)")
        let formatted = headerLines.isEmpty
            ? card.verbatimText
            : headerLines.joined(separator: "\n") + "\n\n" + card.verbatimText
        copyClipText(formatted)
    }

    public func wakeAntigravity() {
        onWakeHost?(.antigravity)
    }

    public func wakeDSH() {
        onWakeHost?(.dsh)
    }
}
