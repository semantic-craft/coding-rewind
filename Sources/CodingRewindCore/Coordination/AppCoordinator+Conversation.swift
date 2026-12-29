// SPDX-License-Identifier: MIT

import Foundation

extension AppCoordinator {
    package func setArchiveOnLaunch(_ enabled: Bool) {
        guard !isLaunchingConversation else { return }
        markSynthesizedOnLaunch = enabled
    }

    @discardableResult
    public func openConversationDraft(in requestedHost: ConversationHost? = nil) -> Bool {
        guard !isLaunchingConversation, !isMutatingCards, !hasActiveHandoffConversation else {
            return false
        }
        pendingDeleteConfirmation = nil
        closeCardPreview()
        let selected = resolvableCardsForHandoff().filter { checkedCardIDs.contains($0.id) }
        guard !selected.isEmpty else {
            setBanner(.selectAtLeastOneCard, isError: true)
            return false
        }
        let effectiveAIAccessMode = paths.resolveAIAccessMode(environment: environment)
        aiAccessMode = effectiveAIAccessMode
        let selectedIDs = selected.map(\.id)
        if var existing = conversationDraft, existing.cardIDs == selectedIDs, existing.isEdited {
            if let requestedHost {
                existing.targetHost = requestedHost
            }
            conversationDraft = existing
            stashedEditedDraft = existing
            bannerMessage = nil
            isErrorBanner = false
            return true
        }
        if var stashed = stashedEditedDraft, stashed.cardIDs == selectedIDs, stashed.isEdited {
            if let requestedHost {
                stashed.targetHost = requestedHost
            }
            conversationDraft = stashed
            stashedEditedDraft = stashed
            bannerMessage = nil
            isErrorBanner = false
            return true
        }
        stashedEditedDraft = nil
        let prompt = ConversationPrompt.buildPrompt(
            for: selected,
            language: language,
            aiAccessMode: effectiveAIAccessMode
        )
        conversationDraft = ConversationDraft(
            cardIDs: selectedIDs,
            text: prompt,
            isEdited: false,
            targetHost: requestedHost
        )
        bannerMessage = nil
        isErrorBanner = false
        return true
    }

    public func updateConversationDraftText(_ text: String) {
        guard var draft = conversationDraft, draft.text != text else { return }
        draft.text = text
        draft.isEdited = true
        conversationDraft = draft
        stashedEditedDraft = draft
    }

    public func selectConversationDraftHost(_ host: ConversationHost) {
        conversationHost = host
        if var draft = conversationDraft {
            draft.targetHost = host
            conversationDraft = draft
            if draft.isEdited {
                stashedEditedDraft = draft
            }
        }
    }

    public func resetConversationDraft() {
        guard let draft = conversationDraft else { return }
        stashedEditedDraft = nil
        let allCards = resolvableCardsForHandoff()
        let checked = allCards.filter { checkedCardIDs.contains($0.id) }
        let targetCards: [RewindCard]
        if !checked.isEmpty {
            targetCards = checked
        } else {
            let idSet = Set(draft.cardIDs)
            targetCards = allCards.filter { idSet.contains($0.id) }
        }
        guard !targetCards.isEmpty else {
            conversationDraft = nil
            setBanner(.selectAtLeastOneCard, isError: true)
            return
        }
        let effectiveAIAccessMode = paths.resolveAIAccessMode(environment: environment)
        aiAccessMode = effectiveAIAccessMode
        let prompt = ConversationPrompt.buildPrompt(
            for: targetCards,
            language: language,
            aiAccessMode: effectiveAIAccessMode,
            mode: draft.mode
        )
        conversationDraft = ConversationDraft(
            cardIDs: targetCards.map(\.id),
            text: prompt,
            isEdited: false,
            targetHost: draft.targetHost,
            mode: draft.mode
        )
    }

    public func selectConversationDraftMode(_ mode: ConversationPromptMode) {
        guard var draft = conversationDraft, draft.mode != mode else { return }
        draft.mode = mode
        conversationDraft = draft
        resetConversationDraft()
    }

    public func dismissConversationDraft() {
        if let draft = conversationDraft, draft.isEdited {
            stashedEditedDraft = draft
        }
        if conversationDraft != nil {
            conversationDraft = nil
        }
    }

    @discardableResult
    public func copyConversationDraftAndWakeHost(in requestedHost: ConversationHost? = nil) -> Bool {
        guard !isLaunchingConversation, let draft = conversationDraft else { return false }
        let cleaned = draft.text.replacingOccurrences(of: "\0", with: "")
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setBanner(.emptyConversationDraft, isError: true)
            return false
        }
        let host = activeConversationHost ?? requestedHost ?? draft.targetHost ?? conversationHost
        onCopyText(cleaned)
        conversationDraft = nil
        stashedEditedDraft = nil
        let wokeHost: Bool
        if let onActivateHostApp {
            wokeHost = onActivateHostApp(host)
        } else if let onWakeHost {
            onWakeHost(host)
            wokeHost = true
        } else {
            wokeHost = false
        }
        setBanner(
            wokeHost ? .copiedDraftAndWokeHost(host) : .copiedDraftHostUnavailable(host),
            isError: !wokeHost
        )
        return wokeHost
    }

    @discardableResult
    public func sendConversationDraft(
        in requestedHost: ConversationHost? = nil,
        waitSeconds: TimeInterval = 40
    ) async -> ConversationLaunchResult? {
        guard let draft = conversationDraft else { return nil }
        return await launchChecked(
            in: requestedHost ?? draft.targetHost,
            customPrompt: draft.text,
            waitSeconds: waitSeconds
        )
    }

    @discardableResult
    public func launchChecked(
        in requestedHost: ConversationHost? = nil,
        customPrompt: String? = nil,
        waitSeconds: TimeInterval = 40
    ) async -> ConversationLaunchResult? {
        guard !isLaunchingConversation, !isMutatingCards else { return nil }
        pendingDeleteConfirmation = nil
        isLaunchingConversation = true
        canEndUnconfirmedConversation = false
        canEndUnarchivedConversation = false
        defer { isLaunchingConversation = false }
        do {
            let current: CurrentConversation
            let host: ConversationHost
            let channel: ConversationHostChannel
            if let (existingHost, _, existing, _) = try activeConversation() {
                host = existingHost
                channel = hostChannel(for: existingHost)
                current = existing
            } else {
                host = requestedHost ?? conversationDraft?.targetHost ?? conversationHost
                channel = hostChannel(for: host)
                let allCards = resolvableCardsForHandoff()
                let promptToSend: String
                let targetCardIDs: [String]
                if let customPrompt {
                    let sanitized = customPrompt.replacingOccurrences(of: "\0", with: "")
                    guard !sanitized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        setBanner(.emptyConversationDraft, isError: true)
                        return nil
                    }
                    let liveIDSet = Set(allCards.map(\.id))
                    if let draft = conversationDraft {
                        targetCardIDs = draft.cardIDs.filter { liveIDSet.contains($0) }
                        guard !targetCardIDs.isEmpty || draft.isEdited else {
                            conversationDraft = nil
                            setBanner(.selectAtLeastOneCard, isError: true)
                            return nil
                        }
                    } else {
                        targetCardIDs = allCards.filter { checkedCardIDs.contains($0.id) }.map(\.id)
                        guard !targetCardIDs.isEmpty else {
                            setBanner(.selectAtLeastOneCard, isError: true)
                            return nil
                        }
                    }
                    promptToSend = sanitized
                } else {
                    let selected = allCards.filter { checkedCardIDs.contains($0.id) }
                    guard !selected.isEmpty else {
                        setBanner(.selectAtLeastOneCard, isError: true)
                        return nil
                    }
                    let effectiveAIAccessMode = paths.resolveAIAccessMode(environment: environment)
                    aiAccessMode = effectiveAIAccessMode
                    promptToSend = ConversationPrompt.buildPrompt(
                        for: selected,
                        language: language,
                        aiAccessMode: effectiveAIAccessMode
                    )
                    targetCardIDs = selected.map(\.id)
                }
                if let failureBanner = channel.readinessFailure() {
                    setBanner(failureBanner, isError: true)
                    return nil
                }
                current = try channel.store.submit(
                    prompt: promptToSend,
                    cardIDs: targetCardIDs,
                    markSynthesized: markSynthesizedOnLaunch && !targetCardIDs.isEmpty
                )
                conversationDraft = nil
                stashedEditedDraft = nil
            }
            let store = channel.store
            activeConversationHost = host
            lockedConversationCardIDs = Set(current.cardIDs)
            setBanner(.waitingForHostConfirmation(host), isError: false)
            onWakeHost?(host)
            try await channel.dispatch(store)
            let deadline = Date().addingTimeInterval(max(0, waitSeconds))
            repeat {
                if let receipt = try store.receipt(for: current.requestId), receipt.state != .dispatching {
                    switch receipt.state {
                    case .succeeded:
                        guard let conversationID = receipt.conversationId else {
                            throw RewindError.ioError(L10n.missingReceiptConversationIDDetail(in: language))
                        }
                        let reference = ConversationReference(host: host, id: conversationID)
                        confirmedConversation = reference
                        let opened = !channel.requiresExplicitConversationOpen || onOpenConversation?(reference) == true
                        if current.markSynthesized && !current.archiveCardIDs.isEmpty {
                            canEndUnarchivedConversation = true
                            let remainingIDs = Set(current.archiveCardIDs)
                            let selected = resolvableCardsForHandoff().filter { remainingIDs.contains($0.id) }
                            guard let repository = configuredArchiveRepository() else {
                                lockedConversationCardIDs = remainingIDs
                                setBanner(.sentArchiveBlockedUnconfigured, isError: true)
                                return .succeeded(reference)
                            }
                            var failed = selected.count != remainingIDs.count
                            for card in selected {
                                do {
                                    let archived = try await archiveRemoteCard(
                                        id: card.id, using: repository, pendingCapture: inFlightCaptureEntries[card.id]
                                    )
                                    let archivedIDs: Set<String> = [card.id, archived.id]
                                    try store.recordArchivedCard(card.id, requestId: current.requestId)
                                    checkedCardIDs.subtract(archivedIDs)
                                    updateLocalCards { $0.removeAll { archivedIDs.contains($0.id) } }
                                    storeArchivedSnippet(archived, matchingID: card.id)
                                    reconcileLibraryFocusAfterVisibilityChange()
                                } catch { failed = true }
                            }
                            if failed {
                                lockedConversationCardIDs = Set((try? store.current()?.archiveCardIDs) ?? current.archiveCardIDs)
                                setBanner(.sentPartialArchiveFailure, isError: true)
                                return .succeeded(reference)
                            }
                        }
                        canEndUnarchivedConversation = false
                        checkedCardIDs.subtract(current.cardIDs)
                        if opened {
                            try store.clearCurrent(requestId: current.requestId)
                            activeConversationHost = nil
                            lockedConversationCardIDs = []
                        }
                        setBanner(
                            opened
                                ? .sentToNewConversation(count: max(1, current.cardIDs.count), host: host)
                                : .sentOpenConversationFailed(host),
                            isError: !opened
                        )
                        return .succeeded(reference)
                    case .rejected, .expired:
                        try store.clearCurrent(requestId: current.requestId)
                        activeConversationHost = nil
                        lockedConversationCardIDs = []
                        setBanner(
                            receipt.state == .expired ? .requestExpired(host) : .hostRejected(host),
                            isError: true
                        )
                        return .failed(state: receipt.state)
                    case .unknown:
                        canEndUnconfirmedConversation = true
                        setBanner(.deliveryUnconfirmed(host), isError: true)
                        return .failed(state: .unknown)
                    case .dispatching: break
                    }
                }
                if Date() >= deadline { break }
                try await Task.sleep(for: .milliseconds(250))
            } while !Task.isCancelled
            setBanner(.stillWaitingForReceipt, isError: true)
            return .failed(state: .unknown)
        } catch {
            setErrorBanner(error)
            return nil
        }
    }

    public func endUnconfirmedConversation() {
        guard !isLaunchingConversation else { return }
        do {
            guard let (_, store, current, receipt) = try activeConversation(clearingTerminalFailures: true),
                  receipt?.state == .unknown else { return }
            checkedCardIDs.subtract(current.cardIDs)
            try store.clearCurrent(requestId: current.requestId)
            activeConversationHost = nil
            lockedConversationCardIDs = []
            canEndUnconfirmedConversation = false
            setBanner(.clearedUnconfirmedRequest, isError: false)
        } catch { setErrorBanner(error) }
    }

    public func endUnarchivedConversation() {
        guard !isLaunchingConversation else { return }
        do {
            guard let (_, store, current, receipt) = try activeConversation(clearingTerminalFailures: true), current.markSynthesized,
                  receipt?.state == .succeeded else { return }
            checkedCardIDs.subtract(current.cardIDs)
            try store.clearCurrent(requestId: current.requestId)
            activeConversationHost = nil
            lockedConversationCardIDs = []
            canEndUnarchivedConversation = false
            setBanner(.retainedUnarchivedCards, isError: false)
        } catch { setErrorBanner(error) }
    }

    public func reopenConfirmedConversation() {
        guard let reference = confirmedConversation else { return }
        guard onOpenConversation?(reference) == true else {
            setBanner(.reopenConversationFailed, isError: true)
            return
        }
        do {
            if let (host, store, current, receipt) = try activeConversation(clearingTerminalFailures: true), host == reference.host,
               (!current.markSynthesized || current.archiveCardIDs.isEmpty),
               receipt?.conversationId == reference.id {
                try store.clearCurrent(requestId: current.requestId)
                activeConversationHost = nil
                lockedConversationCardIDs = []
            }
            setBanner(.openedConversation(reference.host), isError: false)
        } catch { setErrorBanner(error) }
    }

    public func handoffStore(for host: ConversationHost) -> ConversationHandoffStore {
        hostChannel(for: host).store
    }

    func activeConversation(
        clearingTerminalFailures: Bool = false
    ) throws -> (ConversationHost, ConversationHandoffStore, CurrentConversation, ConversationReceipt?)? {
        var live: [(ConversationHost, ConversationHandoffStore, CurrentConversation, ConversationReceipt?)] = []
        var terminal: [(ConversationHost, ConversationHandoffStore, CurrentConversation, ConversationReceipt?)] = []
        for host in ConversationHost.allCases {
            let store = handoffStore(for: host)
            guard let current = try store.current() else { continue }
            let receipt = try store.receipt(for: current.requestId)
            if receipt?.state.isTerminalFailure == true {
                terminal.append((host, store, current, receipt))
            } else {
                live.append((host, store, current, receipt))
            }
        }
        if clearingTerminalFailures || !live.isEmpty {
            for (_, store, current, _) in terminal {
                try store.clearCurrent(requestId: current.requestId)
            }
            return live.min { $0.2.expiresAt < $1.2.expiresAt }
        }
        return terminal.min { $0.2.expiresAt < $1.2.expiresAt }
    }

    func reconcileConversationDraftState() {
        let allCards = resolvableCardsForHandoff()
        let liveIDSet = Set(allCards.map(\.id))
        if var stashed = stashedEditedDraft {
            let mapped = stashed.cardIDs
                .filter { liveIDSet.contains($0) }
            if mapped.isEmpty {
                stashedEditedDraft = nil
            } else {
                stashed.cardIDs = mapped
                stashedEditedDraft = stashed
            }
        }
        guard var draft = conversationDraft else { return }
        let liveIDs = draft.cardIDs.filter { liveIDSet.contains($0) }
        if draft.isEdited {
            draft.cardIDs = liveIDs
            conversationDraft = draft
            if !liveIDs.isEmpty {
                stashedEditedDraft = draft
            } else {
                stashedEditedDraft = nil
            }
            return
        }
        let targetIDSet = Set(liveIDs)
        let targetCards = allCards.filter { targetIDSet.contains($0.id) }
        guard !targetCards.isEmpty else {
            conversationDraft = nil
            return
        }
        let effectiveAIAccessMode = paths.resolveAIAccessMode(environment: environment)
        aiAccessMode = effectiveAIAccessMode
        let prompt = ConversationPrompt.buildPrompt(
            for: targetCards,
            language: language,
            aiAccessMode: effectiveAIAccessMode,
            mode: draft.mode
        )
        conversationDraft = ConversationDraft(
            cardIDs: targetCards.map(\.id),
            text: prompt,
            isEdited: false,
            targetHost: draft.targetHost,
            mode: draft.mode
        )
    }

    func refreshUneditedConversationDraftIfNeeded() {
        guard let draft = conversationDraft, !draft.isEdited else { return }
        reconcileConversationDraftState()
    }
}
