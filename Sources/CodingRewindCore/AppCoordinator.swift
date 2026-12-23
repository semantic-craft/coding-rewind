// SPDX-License-Identifier: MIT

import Foundation
import Observation
import os

public protocol SelectionCapturing: Sendable {
    func captureFrontmostSelection() async throws -> CapturedSelection
}

public enum SelectionCaptureOutcome: Equatable, Sendable {
    case ignoredBusy
    case saved(cardID: String, sourceTitle: String)
    case queuedOffline(cardID: String)
    case failed(RewindError)
}

public enum StatusFilter: String, CaseIterable, Equatable, Sendable {
    case all
    case ready
    case pending

    public func label(in language: AppLanguage) -> String {
        L10n.statusFilterLabel(self, in: language)
    }

    public var label: String {
        label(in: .zhHans)
    }
}

public struct MenuStatusSnapshot: Equatable, Sendable {
    public enum ConnectionState: Equatable, Sendable {
        case configured(hostSummary: String, baseURL: URL)
        case unconfigured
    }

    public enum AttentionIssue: Equatable, Hashable, Sendable {
        case accessibilityPermission
        case activeHostPlugin(ConversationHost)
    }

    public struct RecentCardItem: Equatable, Sendable, Identifiable {
        public let id: String
        public let titlePreview: String
        public let sourcePlatform: String
        public let isChecked: Bool

        public init(id: String, titlePreview: String, sourcePlatform: String, isChecked: Bool) {
            self.id = id
            self.titlePreview = titlePreview
            self.sourcePlatform = sourcePlatform
            self.isChecked = isChecked
        }
    }

    public let isHUDVisible: Bool
    public let hotCardCount: Int
    public let checkedCardCount: Int
    public let pendingOutboxCount: Int
    public let connection: ConnectionState
    public let isPluginReady: Bool
    public let isDSHPluginReady: Bool
    public let pluginSummary: String
    public let isAccessibilityTrusted: Bool
    public let recentCards: [RecentCardItem]
    public let conversationHost: ConversationHost
    public let language: AppLanguage

    public init(
        isHUDVisible: Bool,
        hotCardCount: Int,
        checkedCardCount: Int,
        pendingOutboxCount: Int,
        connection: ConnectionState,
        isPluginReady: Bool,
        isDSHPluginReady: Bool = false,
        pluginSummary: String,
        isAccessibilityTrusted: Bool,
        recentCards: [RecentCardItem],
        conversationHost: ConversationHost = .antigravity,
        language: AppLanguage = .zhHans
    ) {
        self.isHUDVisible = isHUDVisible
        self.hotCardCount = hotCardCount
        self.checkedCardCount = checkedCardCount
        self.pendingOutboxCount = pendingOutboxCount
        self.connection = connection
        self.isPluginReady = isPluginReady
        self.isDSHPluginReady = isDSHPluginReady
        self.pluginSummary = pluginSummary
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.recentCards = recentCards
        self.conversationHost = conversationHost
        self.language = language
    }

    public var headerTitle: String {
        L10n.menuHeaderTitle(hotCardCount: hotCardCount, pendingOutboxCount: pendingOutboxCount, in: language)
    }

    public var headerSubtitle: String {
        L10n.menuHeaderSubtitle(connection: connection, in: language)
    }

    public var toggleHUDTitle: String {
        L10n.menuToggleHUDTitle(isHUDVisible: isHUDVisible, in: language)
    }

    public var attentionIssues: [AttentionIssue] {
        var issues: [AttentionIssue] = []
        if !isAccessibilityTrusted {
            issues.append(.accessibilityPermission)
        }
        switch conversationHost {
        case .antigravity where !isPluginReady:
            issues.append(.activeHostPlugin(.antigravity))
        case .dsh where !isDSHPluginReady:
            issues.append(.activeHostPlugin(.dsh))
        case .antigravity, .dsh:
            break
        }
        return issues
    }

    public var attentionTitle: String? {
        L10n.menuAttentionTitle(issues: attentionIssues, in: language)
    }
}

public enum ConnectionCheckOutcome: Equatable, Sendable {
    case localOnly
    case missingToken
    case verified
    case failed(RewindError)
}

public struct PendingDeleteConfirmation: Equatable, Sendable {
    public let cardIDs: [String]
    public let allOfflinePending: Bool

    public init(cardIDs: [String], allOfflinePending: Bool) {
        self.cardIDs = cardIDs
        self.allOfflinePending = allOfflinePending
    }
}

public struct CardDetail: Equatable, Sendable {
    public let context: CaptureContext?
    public let notes: [SnippetNote]
    public let isCompleteFromServer: Bool

    public init(
        context: CaptureContext? = nil,
        notes: [SnippetNote] = [],
        isCompleteFromServer: Bool
    ) {
        self.context = context
        self.notes = notes
        self.isCompleteFromServer = isCompleteFromServer
    }
}

public enum CardDetailLoadState: Equatable, Sendable {
    case idle
    case loading(partial: CardDetail?)
    case loaded(CardDetail)
    case failed(partial: CardDetail?, message: String)
}

public struct ConversationDraft: Equatable, Sendable {
    public var cardIDs: [String]
    public var text: String
    public var isEdited: Bool
    public var targetHost: ConversationHost?
    public var mode: ConversationPromptMode

    public init(
        cardIDs: [String],
        text: String,
        isEdited: Bool = false,
        targetHost: ConversationHost? = nil,
        mode: ConversationPromptMode = .standard
    ) {
        self.cardIDs = cardIDs
        self.text = text
        self.isEdited = isEdited
        self.targetHost = targetHost
        self.mode = mode
    }
}

@MainActor
@Observable
public final class AppCoordinator {
    private struct ConversationHostChannel {
        let store: ConversationHandoffStore
        let requiresExplicitConversationOpen: Bool
        let readinessFailure: @MainActor () -> BannerNotice?
        let dispatch: @MainActor (ConversationHandoffStore) async throws -> Void
    }

    public let paths: StoragePaths
    public var environment: [String: String] {
        didSet {
            aiAccessMode = paths.resolveAIAccessMode(environment: environment)
            refreshCLIPathStatus()
        }
    }
    public let memosClient: MemosClient
    public let outbox: OfflineOutbox
    public let hotCache: HotCache
    public private(set) var language: AppLanguage
    public private(set) var aiAccessMode: AIAccessMode
    public private(set) var cliPathStatus: CLIPathInstallStatus
    public private(set) var cliPathInstallFailure: CLIPathInstallError?
    public var cliPathTargetDirectory: URL? {
        didSet {
            refreshCLIPathStatus()
        }
    }
    private var mcpBinaryStateRevision = 0
    private let hostChannels: [ConversationHost: ConversationHostChannel]
    public var conversationHost: ConversationHost = .antigravity {
        didSet {
            do {
                try SidecarFileLock.withFileLock(at: conversationHostURL) {
                    try SidecarFile.write(JSONEncoder().encode(conversationHost), to: conversationHostURL)
                }
            } catch { setErrorBanner(error) }
        }
    }
    private let conversationHostURL: URL
    public private(set) var activeConversationHost: ConversationHost?
    public private(set) var confirmedConversation: ConversationReference?
    public private(set) var conversationDraft: ConversationDraft?
    @ObservationIgnored private var stashedEditedDraft: ConversationDraft?
    public var effectiveConversationHost: ConversationHost {
        activeConversationHost ?? conversationDraft?.targetHost ?? conversationHost
    }
    public var hasActiveHandoffConversation: Bool {
        if activeConversationHost != nil || canEndUnarchivedConversation || canEndUnconfirmedConversation {
            return true
        }
        return (try? activeConversation()) != nil
    }
    public var conversationActionTitle: String {
        L10n.conversationActionTitle(
            isLaunching: isLaunchingConversation,
            canEndUnarchived: canEndUnarchivedConversation,
            hasActiveConversation: activeConversationHost != nil,
            hasConfirmedConversation: confirmedConversation != nil,
            in: language
        )
    }
    public private(set) var isLaunchingConversation = false
    public private(set) var canEndUnconfirmedConversation = false
    public private(set) var canEndUnarchivedConversation = false
    public internal(set) var pendingDeleteConfirmation: PendingDeleteConfirmation?
    public private(set) var isMutatingCards = false
    public private(set) var lockedConversationCardIDs: Set<String> = []
    var deletedClipIDs: Set<String> = []
    var archivedClipIDs: Set<String> = [] {
        didSet { archivedClipIDsProjectionRevision &+= 1 }
    }
    private var inFlightDeleteCreatedRemoteIDs: [String: Set<String>] = [:]
    private var inFlightCaptureEntries: [String: OutboxEntry] = [:]
    private let pendingRemoteDeletes: PendingRemoteDeleteStore
    private let antigravityContext: AntigravityCaptureContext
    private let capturePreferences: @MainActor () -> CapturePreferences
    private let dshBinaryURLProvider: @Sendable () -> URL?
    private let dshActionRunner: @Sendable (String) async -> Bool
    private let antigravityActionRunner: @Sendable (AntigravityActionRequest) async -> AntigravityActionReceipt.State
    private let antigravityDiagnosticsProvider: (@Sendable ([String: String]) -> AntigravityRuntimeDiagnostics)?
    public var capturer: any SelectionCapturing

    public private(set) var isCapturingSelection = false
    private var activeExternalCaptureCount = 0
    private var latestRefreshRequest = 0
    @ObservationIgnored var localCardsRevision = 0
    public var markSynthesizedOnLaunch = false
    private struct RefreshTicket {
        let request: Int
        let localRevision: Int
    }
    public private(set) var cards: [RewindCard] = [] {
        didSet { cardsProjectionRevision &+= 1 }
    }
    public var searchText: String = "" {
        didSet {
            if oldValue != searchText {
                pendingDeleteConfirmation = nil
                reconcileInspectedCardVisibility()
            }
        }
    }
    public var statusFilter: StatusFilter = .all {
        didSet {
            if oldValue != statusFilter {
                pendingDeleteConfirmation = nil
                reconcileInspectedCardVisibility()
            }
        }
    }
    public var hudSection: HUDSection = .hot {
        didSet {
            if oldValue != hudSection {
                pendingDeleteConfirmation = nil
                placePicker = nil
                reconcileInspectedCardVisibility()
            }
        }
    }
    public internal(set) var places: [PlaceRecord] = [] {
        didSet { placesProjectionRevision &+= 1 }
    }
    public internal(set) var libraryRecords: [SnippetRecord]? {
        didSet { libraryRecordsProjectionRevision &+= 1 }
    }
    public internal(set) var placePicker: PlacePickerState?
    public var focusedRecordID: String?
    @ObservationIgnored var libraryRevision = 0
    @ObservationIgnored var pendingPlacePatchTasks: [String: Task<PlacePatchOutcome, Never>] = [:]
    @ObservationIgnored var remappedSnippetIDs: [String: String] = [:]
    public var libraryScope: LibraryScope = .all {
        didSet {
            if oldValue != libraryScope {
                pendingDeleteConfirmation = nil
            }
        }
    }
    public var libraryLayoutMode: LibraryLayoutMode = .bentoCards
    public var librarySearchText: String = "" {
        didSet {
            if oldValue != librarySearchText {
                pendingDeleteConfirmation = nil
            }
        }
    }
    public var libraryFocusedClipID: String?
    public var libraryCompareBenchClipIDs: [String] = [] {
        didSet { compareBenchProjectionRevision &+= 1 }
    }
    public var isLibraryInspectorPresented: Bool = true
    public internal(set) var triagedInSessionCount: Int = 0
    public var checkedCardIDs: Set<String> = []
    public var focusedCardID: String?
    public internal(set) var inspectedCardID: String?
    var cardDetailStates: [String: CardDetailLoadState] = [:] {
        didSet { cardDetailStatesProjectionRevision &+= 1 }
    }
    @ObservationIgnored var cachedCardDetails: [String: CardDetail] = [:] {
        didSet { cardDetailsProjectionRevision &+= 1 }
    }
    @ObservationIgnored var cardsProjectionRevision: UInt64 = 0
    @ObservationIgnored var libraryRecordsProjectionRevision: UInt64 = 0
    @ObservationIgnored var placesProjectionRevision: UInt64 = 0
    @ObservationIgnored var cardDetailsProjectionRevision: UInt64 = 0
    @ObservationIgnored var cardDetailStatesProjectionRevision: UInt64 = 0
    @ObservationIgnored var archivedClipIDsProjectionRevision: UInt64 = 0
    @ObservationIgnored var compareBenchProjectionRevision: UInt64 = 0
    @ObservationIgnored var cachedLibraryProjectionEntry: (key: LibraryProjectionCacheKey, projection: LibraryWorkspaceProjection)?
    @ObservationIgnored package var libraryProjectionComputeCount = 0
    @ObservationIgnored private var activeDetailTask: Task<Void, Never>?
    @ObservationIgnored private var activeDetailTaskGeneration: UInt64 = 0
    @ObservationIgnored private var benchDetailTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var backgroundOptimisticFlushTask: Task<Void, Never>?
    private var activeBannerNotice: BannerNotice?
    private var isUpdatingBannerFromNotice = false
    private var lastPluginInstallFailureNotice: BannerNotice?
    private var lastDSHPluginInstallFailureNotice: BannerNotice?
    public var bannerMessage: String? {
        didSet {
            if !isUpdatingBannerFromNotice && bannerMessage == nil {
                activeBannerNotice = nil
            }
        }
    }
    public var isErrorBanner: Bool = false
    public var pluginStatusText: String = ""
    public var dshPluginStatusText: String = ""
    public var antigravityDiagnostics: AntigravityRuntimeDiagnostics?

    public var onOpenURL: (@MainActor (URL) -> Bool)?
    @ObservationIgnored private var isExportingOriginal = false
    public var onExportOriginal: (@MainActor (ClipOriginal) async throws -> Void)?
    public var onCopyText: (@MainActor (String) -> Void) = { _ in }
    public var onWakeHost: (@MainActor (ConversationHost) -> Void)?
    public var onActivateHostApp: (@MainActor (ConversationHost) -> Bool)?
    public var onOpenConversation: (@MainActor (ConversationReference) -> Bool)?

    public init(
        paths: StoragePaths,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        memosClient: MemosClient = MemosClient(),
        capturer: any SelectionCapturing,
        antigravityContext: AntigravityCaptureContext = AntigravityCaptureContext(),
        language: AppLanguage = .zhHans,
        dshBinaryURLProvider: (@Sendable () -> URL?)? = nil,
        dshReadinessCheck: (@MainActor () -> Bool)? = nil,
        dshActionRunner: (@Sendable (String) async -> Bool)? = nil,
        antigravityActionRunner: (@Sendable (AntigravityActionRequest) async -> AntigravityActionReceipt.State)? = nil,
        antigravityDiagnosticsProvider: (@Sendable ([String: String]) -> AntigravityRuntimeDiagnostics)? = nil,
        capturePreferences: @escaping @MainActor () -> CapturePreferences = { CapturePreferences() }
    ) throws {
        let hostURL = paths.dataDirectoryURL.appendingPathComponent("conversation-host.json")
        self.conversationHostURL = hostURL
        self.conversationHost = try SidecarFileLock.withFileLock(at: hostURL) {
            guard let data = try SidecarFile.read(at: hostURL, maxBytes: 64 * 1024) else { return .antigravity }
            let host = try JSONDecoder().decode(ConversationHost.self, from: data)
            if (try? JSONDecoder().decode(String.self, from: data)) == "codex" {
                try SidecarFile.write(JSONEncoder().encode(host), to: hostURL)
            }
            return host
        }
        self.pendingRemoteDeletes = PendingRemoteDeleteStore(paths: paths)
        self.paths = paths
        self.environment = environment
        self.memosClient = memosClient
        self.outbox = OfflineOutbox(fileURL: paths.outboxFileURL)
        self.hotCache = HotCache(fileURL: paths.hotCacheFileURL)
        self.language = language
        self.aiAccessMode = paths.resolveAIAccessMode(environment: environment)
        self.cliPathStatus = CLIPathInstaller.status(
            targetDir: nil,
            allowedDataDirURL: paths.dataDirectoryURL,
            environment: environment
        )
        let resolvedBinaryProvider: @Sendable () -> URL? = dshBinaryURLProvider ?? {
            DSHIntegration.resolveDSHBinaryURL(environment: environment)
        }
        self.dshBinaryURLProvider = resolvedBinaryProvider
        self.dshActionRunner = dshActionRunner ?? { sessionID in
            guard let actionStore = try? DSHActionStore(dataDirectoryURL: paths.dataDirectoryURL) else {
                return false
            }
            return await actionStore.openSession(sessionID: sessionID)
        }
        let actionDataDirectoryURL = paths.dataDirectoryURL
        self.antigravityActionRunner = antigravityActionRunner ?? { request in
            let client = AntigravityActionClient(dataDirectoryURL: actionDataDirectoryURL)
            return await client.perform(request)
        }
        self.antigravityDiagnosticsProvider = antigravityDiagnosticsProvider
        let antigravityStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .antigravity)
        let dshStore = try ConversationHandoffStore(dataDirectoryURL: paths.dataDirectoryURL, host: .dsh)
        self.hostChannels = [
            .antigravity: ConversationHostChannel(
                store: antigravityStore,
                requiresExplicitConversationOpen: ConversationHost.antigravity.requiresExplicitConversationOpen,
                readinessFailure: {
                    if !AntigravityIntegration.repairReasons(
                        dataDirectoryURL: paths.dataDirectoryURL,
                        configDirectoryURL: paths.antigravityConfigDirectoryURL
                    ).isEmpty {
                        return .needsAntigravityPlugin
                    }
                    return nil
                },
                dispatch: { _ in }
            ),
            .dsh: ConversationHostChannel(
                store: dshStore,
                requiresExplicitConversationOpen: ConversationHost.dsh.requiresExplicitConversationOpen,
                readinessFailure: {
                    if let dshReadinessCheck {
                        return dshReadinessCheck() ? nil : .needsDSHPlugin
                    }
                    let reasons = DSHIntegration.repairReasons(
                        dataDirectoryURL: paths.dataDirectoryURL,
                        dshHomeURL: paths.dshHomeDirectoryURL,
                        dshBinaryURL: resolvedBinaryProvider()
                    )
                    return reasons.isEmpty ? nil : .needsDSHPlugin
                },
                dispatch: { _ in }
            )
        ]
        self.antigravityContext = antigravityContext
        self.capturePreferences = capturePreferences
        self.capturer = capturer
        deletedClipIDs.formUnion((try? pendingRemoteDeletes.load()) ?? [])
        self.cards = Self.mergeCards(
            cached: hotCache.loadCards().filter { !deletedClipIDs.contains($0.id) },
            pendingOutbox: activeOutboxEntries()
        )
        self.focusedCardID = self.cards.first?.id
        self.places = PlacesCache(fileURL: paths.placesCacheFileURL).load()
        if let (host, _, current, receipt) = try activeConversation(clearingTerminalFailures: true) {
            activeConversationHost = host
            checkedCardIDs = Set(current.cardIDs)
            if receipt?.state == .succeeded, let id = receipt?.conversationId {
                confirmedConversation = ConversationReference(host: host, id: id)
            }
            canEndUnconfirmedConversation = receipt?.state == .unknown
            canEndUnarchivedConversation = receipt?.state == .succeeded && current.markSynthesized && !current.archiveCardIDs.isEmpty
            lockedConversationCardIDs = canEndUnarchivedConversation ? Set(current.archiveCardIDs) : Set(current.cardIDs)
            setBanner(
                canEndUnarchivedConversation ? .resumeUnarchivedStartup : .resumePendingStartup,
                isError: false
            )
        }
        refreshPluginStatus()
        refreshDSHPluginStatus()
    }

    public func setLanguage(_ language: AppLanguage) {
        self.language = language
        aiAccessMode = paths.resolveAIAccessMode(environment: environment)
        try? AntigravityPluginInstaller(paths: paths).refreshLocalizedMetadataIfInstalled(language: language)
        if let failureNotice = lastPluginInstallFailureNotice {
            pluginStatusText = L10n.banner(failureNotice, in: language)
        } else {
            refreshPluginStatus()
        }
        if let dshFailureNotice = lastDSHPluginInstallFailureNotice {
            dshPluginStatusText = L10n.banner(dshFailureNotice, in: language)
        } else {
            refreshDSHPluginStatus()
        }
        if let activeBannerNotice {
            isUpdatingBannerFromNotice = true
            bannerMessage = L10n.banner(activeBannerNotice, in: language)
            isUpdatingBannerFromNotice = false
        }
        refreshUneditedConversationDraftIfNeeded()
    }

    public func recordStartupWarning(_ message: String) {
        setBanner(.custom(message), isError: true)
    }

    private func matchesStatusFilter(_ card: RewindCard) -> Bool {
        switch statusFilter {
        case .all: return true
        case .ready: return card.status == .ready
        case .pending: return card.status == .pending
        }
    }

    private func allSearchableCards() -> [RewindCard] {
        var result = cards
        var seen = Set(cards.map(\.id))
        for record in libraryRecords ?? [] {
            guard !deletedClipIDs.contains(record.id),
                  seen.insert(record.id).inserted else {
                continue
            }
            result.append(LibraryProjector.synthesizeRewindCard(from: record))
        }
        return result.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }

    private func cardMatchesSearch(_ card: RewindCard, query: String) -> Bool {
        let haystack = [
            card.title ?? "",
            card.sessionTopic ?? "",
            card.contextSummary ?? "",
            card.keywords.joined(separator: " "),
            card.customTags.joined(separator: " "),
            card.sourceTitle,
            card.sourcePlatform,
            card.verbatimText
        ].joined(separator: "\n").lowercased()
        let stripped = query.hasPrefix("#") ? String(query.dropFirst()) : query
        if haystack.contains(query)
            || placesMatch(card.places, query: query)
            || (!stripped.isEmpty && stripped != query && (haystack.contains(stripped) || placesMatch(card.places, query: stripped))) {
            return true
        }
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count > 1 else { return false }
        return tokens.allSatisfy { token in
            let cleanToken = token.hasPrefix("#") ? String(token.dropFirst()) : token
            guard !cleanToken.isEmpty else { return true }
            return haystack.contains(token)
                || haystack.contains(cleanToken)
                || placesMatch(card.places, query: cleanToken)
        }
    }

    public var filteredCards: [RewindCard] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            return allSearchableCards().filter { card in
                matchesStatusFilter(card) && cardMatchesSearch(card, query: query)
            }
        }
        switch hudSection {
        case .hot:
            return cards.filter(matchesStatusFilter)
        case .allHistory:
            return allSearchableCards().filter(matchesStatusFilter)
        case .unplaced, .map, .place:
            return []
        }
    }

    public func toggleCheck(for cardID: String) {
        pendingDeleteConfirmation = nil
        if checkedCardIDs.contains(cardID) {
            checkedCardIDs.remove(cardID)
        } else {
            checkedCardIDs.insert(cardID)
        }
    }

    public func toggleFocusedCardCheck() {
        if let targetID = hudFocusedCard?.id {
            toggleCheck(for: targetID)
        }
    }

    public func focusAndCheckCard(id: String) {
        guard cards.contains(where: { $0.id == id }) else { return }
        pendingDeleteConfirmation = nil
        dismissConversationDraft()
        focusedCardID = id
        checkedCardIDs.insert(id)
    }

    public func isCardLocked(_ cardID: String) -> Bool {
        lockedConversationCardIDs.contains(cardID)
    }

    func resolvableCardsForHandoff() -> [RewindCard] {
        var result = cards
        var seen = Set(cards.map(\.id))
        for record in libraryRecords ?? [] {
            guard !deletedClipIDs.contains(record.id),
                  seen.insert(record.id).inserted else {
                continue
            }
            result.append(LibraryProjector.synthesizeRewindCard(from: record))
        }
        return result
    }

    public var checkedActionableCardIDs: [String] {
        resolvableCardsForHandoff().map(\.id).filter { checkedCardIDs.contains($0) }
    }

    public var targetActionCardIDs: [String] {
        let checked = checkedActionableCardIDs
        if !checked.isEmpty {
            return checked
        }
        if let inspected = inspectedCardID, filteredCards.contains(where: { $0.id == inspected }) {
            return [inspected]
        }
        if let focused = focusedCardID, filteredCards.contains(where: { $0.id == focused }) {
            return [focused]
        }
        if let first = filteredCards.first {
            return [first.id]
        }
        return hudFocusedCard.map { [$0.id] } ?? []
    }

    public func cancelDeleteConfirmation() {
        pendingDeleteConfirmation = nil
    }

    func reconcilePendingDeleteConfirmation() {
        guard let current = pendingDeleteConfirmation else { return }
        var visibleByID = Dictionary(uniqueKeysWithValues: filteredCards.map { ($0.id, $0) })
        if libraryRecords != nil {
            let libraryVisibleIDs = Set(libraryProjection.visibleItems.map(\.id))
            let hotIDs = Set(cards.map(\.id))
            for card in resolvableCardsForHandoff() where libraryVisibleIDs.contains(card.id) {
                if !hotIDs.contains(card.id) || hudSection != .hot || libraryFocusedClipID != nil {
                    visibleByID[card.id] = visibleByID[card.id] ?? card
                }
            }
        }
        var seen: Set<String> = []
        var updatedCards: [RewindCard] = []
        for resolvedID in current.cardIDs {
            guard let card = visibleByID[resolvedID],
                  seen.insert(resolvedID).inserted else {
                continue
            }
            updatedCards.append(card)
        }
        if updatedCards.isEmpty {
            pendingDeleteConfirmation = nil
        } else {
            pendingDeleteConfirmation = PendingDeleteConfirmation(
                cardIDs: updatedCards.map(\.id),
                allOfflinePending: updatedCards.allSatisfy(\.isOfflinePending)
            )
        }
    }

    public func menuStatusSnapshot(isHUDVisible: Bool, isAccessibilityTrusted: Bool) -> MenuStatusSnapshot {
        let connection: MenuStatusSnapshot.ConnectionState
        if let baseURL = paths.resolveMemosBaseURL(environment: environment),
           let host = baseURL.host,
           !host.isEmpty {
            let scheme = baseURL.scheme?.lowercased()
            let defaultPort: Int? = (scheme == "https") ? 443 : (scheme == "http" ? 80 : nil)
            let hostSummary: String
            if let port = baseURL.port, port != defaultPort {
                hostSummary = "\(host):\(port)"
            } else {
                hostSummary = host
            }
            connection = .configured(hostSummary: hostSummary, baseURL: baseURL)
        } else {
            connection = .unconfigured
        }

        let reasons = AntigravityIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
        let isPluginReady = reasons.isEmpty
        let isDSHPluginReady = DSHIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            dshHomeURL: paths.dshHomeDirectoryURL,
            dshBinaryURL: dshBinaryURLProvider()
        ).isEmpty
        let pluginSummary = isPluginReady
            ? L10n.pluginInstalledSummary(in: language)
            : L10n.pluginNeedsRepairSummary(firstReason: reasons.first, in: language)

        let checkedCount = cards.reduce(into: 0) { count, card in
            if checkedCardIDs.contains(card.id) {
                count += 1
            }
        }
        let pendingCount = outbox.loadEntries().count
        let recent = cards.prefix(5).map { card in
            MenuStatusSnapshot.RecentCardItem(
                id: card.id,
                titlePreview: Self.makeMenuPreviewText(for: card),
                sourcePlatform: card.sourcePlatform,
                isChecked: checkedCardIDs.contains(card.id)
            )
        }

        return MenuStatusSnapshot(
            isHUDVisible: isHUDVisible,
            hotCardCount: cards.count,
            checkedCardCount: checkedCount,
            pendingOutboxCount: pendingCount,
            connection: connection,
            isPluginReady: isPluginReady,
            isDSHPluginReady: isDSHPluginReady,
            pluginSummary: pluginSummary,
            isAccessibilityTrusted: isAccessibilityTrusted,
            recentCards: recent,
            conversationHost: effectiveConversationHost,
            language: language
        )
    }

    private static func makeMenuPreviewText(for card: RewindCard, maxCharacters: Int = 36) -> String {
        let rawSource: String
        if let title = card.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            rawSource = title
        } else {
            rawSource = card.verbatimText
        }
        let collapsed = rawSource
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxCharacters else {
            return collapsed
        }
        let prefix = String(collapsed.prefix(maxCharacters)).trimmingCharacters(in: .whitespaces)
        return "\(prefix)…"
    }

    @discardableResult
    public func captureSelection(optimisticRemoteSync: Bool = false) async -> SelectionCaptureOutcome {
        guard !isCapturingSelection else { return .ignoredBusy }
        isCapturingSelection = true
        let preferences = resolvedCapturePreferences()
        defer {
            localCardsRevision += 1
            isCapturingSelection = false
        }
        do {
            let selection = try await capturer.captureFrontmostSelection()
            let (platform, sourceTitle, sourceURL, context) = await buildProvenance(
                from: selection,
                includeContext: preferences.includeContext
            )
            return await ingestClip(
                verbatimText: selection.text,
                platform: platform,
                sourceTitle: sourceTitle,
                sourceURL: sourceURL,
                context: context,
                capturedAt: selection.capturedAt,
                preferences: preferences,
                optimisticRemoteSync: optimisticRemoteSync
            )
        } catch {
            let rewindError = (error as? RewindError) ?? .ioError(error.localizedDescription)
            setBanner(.rewindError(rewindError), isError: true)
            return .failed(rewindError)
        }
    }

    public func captureQuickClip(
        _ text: String,
        original: ClipOriginal? = nil,
        preferences: CapturePreferences? = nil
    ) async -> SelectionCaptureOutcome {
        guard !isCapturingSelection else { return .ignoredBusy }
        isCapturingSelection = true
        let preferences = resolvedCapturePreferences(preferences)
        defer {
            localCardsRevision += 1
            isCapturingSelection = false
        }

        if let original {
            return await ingestClip(
                verbatimText: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? original.filename : text,
                platform: "macos", sourceTitle: original.filename, sourceURL: nil,
                context: nil, capturedAt: Date(), original: original, preferences: preferences
            )
        }

        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = URLComponents(string: candidate).flatMap { components -> URL? in
            guard candidate.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil else { return nil }
            return components.url
        }
        return await ingestClip(
            verbatimText: text,
            platform: link == nil ? "macos" : "web",
            sourceTitle: link?.host ?? "Coding Rewind",
            sourceURL: link?.absoluteString,
            context: nil,
            capturedAt: Date(),
            preferences: preferences
        )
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

    public func captureExternalDSHRequest(_ request: DSHCaptureBridgeRequest) async -> DSHCaptureBridgeReceipt {
        let preferences = resolvedCapturePreferences()
        let nowMs: () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) }
        let cleanedText = request.text.replacingOccurrences(of: "\0", with: "")
        guard !cleanedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .failed,
                clipId: nil,
                error: RewindError.emptySelection.localizedDescription(in: language),
                updatedAtMs: nowMs()
            )
        }

        activeExternalCaptureCount += 1
        defer {
            localCardsRevision += 1
            activeExternalCaptureCount -= 1
        }

        let cleanedSessionID = DSHCaptureContext.sanitizeSessionID(request.sessionId)
        let cleanedTitle = request.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceTitle = (cleanedTitle?.isEmpty == false) ? cleanedTitle! : "DSH"
        let sourceURL = cleanedSessionID.map { "dsh-session://\($0)" }
        let context: CaptureContext?
        if preferences.includeContext, let messages = request.messages, !messages.isEmpty {
            context = DSHCaptureContext.sliceContext(
                selectedText: cleanedText,
                messages: messages,
                sessionTitle: sourceTitle,
                sessionID: cleanedSessionID
            )
        } else {
            context = nil
        }
        let capturedAt = request.createdAtMs > 0
            ? Date(timeIntervalSince1970: Double(request.createdAtMs) / 1000.0)
            : Date()

        let outcome = await ingestClip(
            verbatimText: cleanedText,
            platform: "dsh",
            sourceTitle: sourceTitle,
            sourceURL: sourceURL,
            context: context,
            capturedAt: capturedAt,
            preferences: preferences
        )
        switch outcome {
        case .saved(let cardID, _):
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .saved,
                clipId: cardID,
                error: nil,
                updatedAtMs: nowMs()
            )
        case .queuedOffline(let cardID):
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .queuedOffline,
                clipId: cardID,
                error: nil,
                updatedAtMs: nowMs()
            )
        case .failed(let rewindError):
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .failed,
                clipId: nil,
                error: rewindError.localizedDescription(in: language),
                updatedAtMs: nowMs()
            )
        case .ignoredBusy:
            return DSHCaptureBridgeReceipt(
                captureId: request.captureId,
                state: .failed,
                clipId: nil,
                error: "busy",
                updatedAtMs: nowMs()
            )
        }
    }

    public func resolvedCapturePreferences(_ override: CapturePreferences? = nil) -> CapturePreferences {
        let preferences = override ?? capturePreferences()
        guard let ref = preferences.defaultPlace,
              places.contains(where: { $0.ref == ref && $0.archived }) else {
            return preferences
        }
        return CapturePreferences(
            defaultTags: preferences.defaultTags,
            includeContext: preferences.includeContext,
            enrichWithAI: preferences.enrichWithAI
        )
    }

    private func ingestClip(
        verbatimText: String,
        platform: String,
        sourceTitle: String,
        sourceURL: String?,
        context: CaptureContext?,
        capturedAt: Date,
        original: ClipOriginal? = nil,
        preferences: CapturePreferences,
        optimisticRemoteSync: Bool = false
    ) async -> SelectionCaptureOutcome {
        var provisionalCardID: String?
        let previousFocusedCardID = focusedCardID
        do {
            let hasContext = preferences.includeContext && context?.isEmpty == false
            let clientClipId = MemosWireFormat.makeClientClipID(now: capturedAt)
            let originalLease = try original.map { _ in try outbox.beginOriginalOperation(clipID: clientClipId) }
            defer { originalLease?.release() }
            deletedClipIDs.remove(clientClipId)
            archivedClipIDs.remove(clientClipId)
            let rawContent = try MemosWireFormat.formatRawMemoContent(
                verbatimText: verbatimText,
                sourcePlatform: platform,
                sourceTitle: sourceTitle,
                sourceURL: sourceURL,
                capturedAt: capturedAt,
                hasContext: hasContext,
                hasOriginal: original != nil,
                preferences: preferences,
                messageAnchor: context?.messageAnchor
            )
            let commentContent = hasContext ? context?.formattedCommentMarkdown() : nil
            let entry = OutboxEntry(
                clientClipId: clientClipId,
                memoContent: rawContent,
                commentContent: commentContent,
                createdAt: capturedAt,
                original: original
            )
            if original != nil || optimisticRemoteSync {
                try outbox.enqueue(entry)
            }
            inFlightCaptureEntries[clientClipId] = entry
            defer { inFlightCaptureEntries.removeValue(forKey: clientClipId) }

            if let localCard = MemosWireFormat.parseMemo(
                id: clientClipId,
                rawContent: rawContent,
                createdAt: capturedAt,
                now: max(Date(), capturedAt),
                isOfflinePending: true
            ) {
                provisionalCardID = localCard.id
                updateLocalCards { cards in
                    cards.removeAll { $0.id == localCard.id }
                    cards.insert(localCard, at: 0)
                }
                checkedCardIDs.insert(localCard.id)
                focusedCardID = localCard.id
            }

            guard let baseURL = paths.resolveMemosBaseURL(environment: environment),
                  let token = KeychainTokenStore.resolveToken(environment: environment) else {
                if original == nil && !optimisticRemoteSync { try outbox.enqueue(entry) }
                setBanner(.savedOfflineNeedsConfig, isError: false)
                return .queuedOffline(cardID: clientClipId)
            }

            if optimisticRemoteSync && original == nil {
                setBanner(.savedClip(sourceTitle: sourceTitle), isError: false)
                scheduleOptimisticOutboxFlush(baseURL: baseURL, token: token)
                return .queuedOffline(cardID: clientClipId)
            }

            let createdRemoteIDBox = OSAllocatedUnfairLock<String?>(initialState: nil)
            do {
                if original == nil,
                   let flushResult = try? await outbox.flushDetailed(using: memosClient, baseURL: baseURL, token: token) {
                    if !flushResult.quarantined.isEmpty {
                        applyQuarantinedOutboxItems(flushResult.quarantined)
                    }
                    if !flushResult.flushed.isEmpty {
                        let liveFlushed = await reconcileFlushedOutboxItems(flushResult.flushed, baseURL: baseURL, token: token)
                        applyFlushedOutboxItems(liveFlushed)
                    }
                }
                if deletedClipIDs.contains(clientClipId) {
                    return .failed(.emptySelection)
                }
                if archivedClipIDs.contains(clientClipId) {
                    return .saved(cardID: clientClipId, sourceTitle: sourceTitle)
                }
                let deletedBeforeCreate = deletedClipIDs
                let archivedBeforeCreate = archivedClipIDs
                let sending: OutboxEntry
                if original != nil {
                    guard let queued = outbox.loadEntries().first(where: { $0.clientClipId == clientClipId }) else {
                        let error = RewindError.snippetNotFound(clientClipId)
                        setErrorBanner(error)
                        return .failed(error)
                    }
                    sending = queued
                } else {
                    sending = entry
                }
                let delivered = try await outbox.deliver(
                    sending, using: memosClient, baseURL: baseURL, token: token, originalLease: originalLease,
                    onRemoteMemoCreated: { serverID in
                        createdRemoteIDBox.withLock { $0 = serverID }
                    }
                )
                let saved = delivered.card
                if original != nil { try outbox.removeEntry(matching: delivered.entry) }
                let deletedDuringCreate = deletedClipIDs.contains(clientClipId)
                    || (!deletedBeforeCreate.contains(saved.id) && deletedClipIDs.contains(saved.id))
                if deletedDuringCreate {
                    deletedClipIDs.insert(saved.id)
                    removeSupersededProvisionalCard(clientClipId: clientClipId, savedID: saved.id)
                    await deleteMemoOrQueuePending(id: saved.id, baseURL: baseURL, token: token)
                    return .failed(.emptySelection)
                }
                if inFlightDeleteCreatedRemoteIDs[clientClipId] != nil {
                    inFlightDeleteCreatedRemoteIDs[clientClipId]?.insert(saved.id)
                }
                let archivedDuringCreate = archivedClipIDs.contains(clientClipId)
                    || (!archivedBeforeCreate.contains(saved.id) && archivedClipIDs.contains(saved.id))
                if archivedDuringCreate {
                    archivedClipIDs.insert(saved.id)
                    removeSupersededProvisionalCard(clientClipId: clientClipId, savedID: saved.id)
                    return .saved(cardID: saved.id, sourceTitle: sourceTitle)
                }
                inFlightCaptureEntries.removeValue(forKey: clientClipId)
                deletedClipIDs.remove(saved.id)
                archivedClipIDs.remove(saved.id)
                updateLocalCards { cards in
                    cards.removeAll { $0.id == clientClipId || $0.id == saved.id }
                    cards.insert(saved, at: 0)
                }
                reconcileIDRemap(from: clientClipId, to: saved.id)
                removeObsoleteLocalRecordID(clientClipId, replacedBy: saved.id)
                checkedCardIDs.insert(saved.id)
                focusedCardID = saved.id
                reconcilePublishedCardActions()
                reconcileInspectedCardVisibility()
                if inspectedCardID == saved.id, cachedCardDetails[saved.id]?.isCompleteFromServer != true {
                    reloadCardDetail(id: saved.id)
                }
                try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale()
                setBanner(.savedClip(sourceTitle: sourceTitle), isError: false)
                return .saved(cardID: saved.id, sourceTitle: sourceTitle)
            } catch {
                let createdRemoteID = createdRemoteIDBox.withLock { $0 }
                if deletedClipIDs.contains(clientClipId) {
                    if let createdRemoteID {
                        deletedClipIDs.insert(createdRemoteID)
                        removeSupersededProvisionalCard(clientClipId: clientClipId, savedID: createdRemoteID)
                        await deleteMemoOrQueuePending(id: createdRemoteID, baseURL: baseURL, token: token)
                    }
                    return .failed(.emptySelection)
                }
                if archivedClipIDs.contains(clientClipId) {
                    return .saved(cardID: clientClipId, sourceTitle: sourceTitle)
                }
                if let createdRemoteID, inFlightDeleteCreatedRemoteIDs[clientClipId] != nil {
                    inFlightDeleteCreatedRemoteIDs[clientClipId]?.insert(createdRemoteID)
                }
                if let failure = OfflineOutbox.nonRetryableFailure(for: error) {
                    let failedEntry = createdRemoteID.map { entry.markingRemoteMemoCreated(id: $0) } ?? entry
                    try? outbox.quarantine(failedEntry, statusCode: failure.statusCode, reason: failure.reason)
                    if original != nil {
                        _ = try? outbox.removeEntry(clientClipId: clientClipId)
                    }
                    throw error
                }
                if original == nil {
                    let failedEntry = createdRemoteID.map { entry.markingRemoteMemoCreated(id: $0) } ?? entry
                    try outbox.enqueue(failedEntry)
                }
                setBanner(.savedOfflineTemporaryFailure, isError: false)
                return .queuedOffline(cardID: clientClipId)
            }
        } catch {
            if let provisionalCardID {
                checkedCardIDs.remove(provisionalCardID)
                updateLocalCards { cards in
                    cards.removeAll { $0.id == provisionalCardID }
                }
                if focusedCardID == provisionalCardID {
                    focusedCardID = cards.contains(where: { $0.id == previousFocusedCardID })
                        ? previousFocusedCardID
                        : cards.first?.id
                }
                reconcilePendingDeleteConfirmation()
                reconcileConversationDraftState()
            }
            let rewindError = (error as? RewindError) ?? .ioError(error.localizedDescription)
            setBanner(.rewindError(rewindError), isError: true)
            return .failed(rewindError)
        }
    }

    private func scheduleOptimisticOutboxFlush(baseURL: URL, token: String) {
        let prior = backgroundOptimisticFlushTask
        let task = Task<Void, Never> { @MainActor [weak self] in
            if let prior {
                await prior.value
            }
            guard let self, !Task.isCancelled else { return }
            self.activeExternalCaptureCount += 1
            defer {
                self.localCardsRevision += 1
                self.activeExternalCaptureCount -= 1
            }
            guard let flushResult = try? await self.outbox.flushDetailed(
                using: self.memosClient,
                baseURL: baseURL,
                token: token
            ) else {
                return
            }
            if !flushResult.quarantined.isEmpty {
                self.applyQuarantinedOutboxItems(flushResult.quarantined)
            }
            if !flushResult.flushed.isEmpty {
                let liveFlushed = await self.reconcileFlushedOutboxItems(
                    flushResult.flushed,
                    baseURL: baseURL,
                    token: token
                )
                self.applyFlushedOutboxItems(liveFlushed)
            }
        }
        backgroundOptimisticFlushTask = task
    }

    public func refresh() async {
        await refresh(includeLibrary: false)
    }

    public func refresh(includeLibrary: Bool) async {
        latestRefreshRequest += 1
        let ticket = RefreshTicket(request: latestRefreshRequest, localRevision: localCardsRevision)
        var hotCacheBaseline = hotCache.loadSnapshot()
        guard let baseURL = paths.resolveMemosBaseURL(environment: environment),
              let token = KeychainTokenStore.resolveToken(environment: environment) else {
            if includeLibrary { await refreshPlaceLibrary() }
            guard canPublishRefresh(ticket) else { return }
            mergeLocalCardsAfterRefresh()
            if focusedCardID == nil {
                focusedCardID = cards.first?.id
            }
            reconcilePendingDeleteConfirmation()
            reconcileConversationDraftState()
            reconcileInspectedCardVisibility()
            pruneRemovedCardDetails()
            if let currentInspected = inspectedCardID {
                reloadCardDetail(id: currentInspected)
            }
            return
        }
        do {
            let flushResult = try await outbox.flushDetailed(using: memosClient, baseURL: baseURL, token: token)
            if !flushResult.quarantined.isEmpty {
                applyQuarantinedOutboxItems(flushResult.quarantined)
                hotCacheBaseline = hotCache.loadSnapshot()
            }
            if !flushResult.flushed.isEmpty {
                let liveFlushed = await reconcileFlushedOutboxItems(flushResult.flushed, baseURL: baseURL, token: token)
                if !liveFlushed.isEmpty {
                    applyFlushedOutboxItems(liveFlushed)
                    hotCacheBaseline = hotCache.loadSnapshot()
                }
            }
            let pending = try pendingRemoteDeletes.load()
            deletedClipIDs.formUnion(pending)
            try await pendingRemoteDeletes.drain(pending, using: memosClient, baseURL: baseURL, token: token)
            let fetchedCards: [RewindCard]
            if includeLibrary {
                let repository = SnippetRepository(
                    provider: MemosCredentialProvider(paths: paths, environment: environment)
                        .fixed(MemosCredentialContext(baseURL: baseURL, resolution: .resolved(token))),
                    client: memosClient
                )
                guard let snapshot = try await refreshLibrarySnapshot(using: repository, updateHotCache: false) else { return }
                if case .offlineFallback(let reason) = snapshot.resolution {
                    throw RewindError.networkFailure(reason)
                }
                fetchedCards = snapshot.hotCards
            } else {
                fetchedCards = try await memosClient.listHotClips(baseURL: baseURL, token: token)
            }
            guard canPublishRefresh(ticket) else { return }
            cards = try commitRemoteHotCacheRefresh(fetchedCards, replacing: hotCacheBaseline)
            if focusedCardID == nil {
                focusedCardID = cards.first?.id
            }
            reconcilePendingDeleteConfirmation()
            reconcileConversationDraftState()
            invalidateAndReconcileCardDetailsAfterRefresh()
        } catch {
            guard canPublishRefresh(ticket) else { return }
            mergeLocalCardsAfterRefresh()
            reconcilePendingDeleteConfirmation()
            reconcileConversationDraftState()
            reconcileInspectedCardVisibility()
            pruneRemovedCardDetails()
            setBanner(.syncFailedShowingLocal, isError: true)
        }
    }

    @discardableResult
    func commitRemoteHotCacheRefresh(
        _ fetchedCards: [RewindCard],
        replacing baseline: HotCache.Snapshot
    ) throws -> [RewindCard] {
        deletedClipIDs.formUnion(try pendingRemoteDeletes.load())
        let removedIDs = deletedClipIDs.union(archivedClipIDs)
        let remoteCards = fetchedCards.filter { !removedIDs.contains($0.id) }
        let refreshedCards = Self.mergeCards(cached: remoteCards, pendingOutbox: activeOutboxEntries())
        return (try? hotCache.mergeSnapshot(
            refreshedCards,
            replacing: baseline,
            removing: removedIDs,
            preferIncomingOnConflict: false
        )) ?? refreshedCards
    }

    private func mergeLocalCardsAfterRefresh() {
        deletedClipIDs.formUnion((try? pendingRemoteDeletes.load()) ?? [])
        cards = Self.mergeCards(
            cached: cards.filter { !deletedClipIDs.contains($0.id) },
            pendingOutbox: activeOutboxEntries()
        )
    }

    private func activeOutboxEntries() -> [OutboxEntry] {
        outbox.loadEntries().filter {
            !deletedClipIDs.contains($0.clientClipId) && !archivedClipIDs.contains($0.clientClipId)
        }
    }

    private func removeSupersededProvisionalCard(clientClipId: String, savedID: String) {
        let ids: Set<String> = [clientClipId, savedID]
        guard cards.contains(where: { ids.contains($0.id) })
            || !checkedCardIDs.isDisjoint(with: ids) else {
            return
        }
        removeCardsFromCoordinatorState(ids)
    }

    private func deleteMemoOrQueuePending(id: String, baseURL: URL, token: String) async {
        do {
            try await pendingRemoteDeletes.compensate(id: id, using: memosClient, baseURL: baseURL, token: token)
        } catch { setErrorBanner(error) }
    }

    private func reconcileFlushedOutboxItems(
        _ flushed: [(clientClipId: String, card: RewindCard)],
        baseURL: URL,
        token: String
    ) async -> [(clientClipId: String, card: RewindCard)] {
        var remaining = flushed
        while true {
            var nextLive: [(clientClipId: String, card: RewindCard)] = []
            var staleDeleted: [(clientClipId: String, card: RewindCard)] = []
            for item in remaining {
                if archivedClipIDs.contains(item.clientClipId) || archivedClipIDs.contains(item.card.id) {
                    continue
                }
                if deletedClipIDs.contains(item.clientClipId) || deletedClipIDs.contains(item.card.id) {
                    staleDeleted.append(item)
                } else {
                    nextLive.append(item)
                }
            }
            guard !staleDeleted.isEmpty else {
                return nextLive
            }
            for item in staleDeleted {
                deletedClipIDs.insert(item.card.id)
                await deleteMemoOrQueuePending(id: item.card.id, baseURL: baseURL, token: token)
            }
            remaining = nextLive
        }
    }

    private func applyQuarantinedOutboxItems(_ quarantined: [OutboxDeadLetterEntry]) {
        let quarantinedIDs = Set(quarantined.map(\.entry.clientClipId))
        guard !quarantinedIDs.isEmpty else { return }
        let offlinePendingIDs = Set(cards.filter { $0.isOfflinePending && quarantinedIDs.contains($0.id) }.map(\.id))
        for id in quarantinedIDs {
            if let cachedCard = hotCache.loadCards().first(where: { $0.id == id && $0.isOfflinePending }) {
                _ = try? hotCache.removeCard(id: cachedCard.id)
            }
        }
        if !offlinePendingIDs.isEmpty {
            removeCardsFromCoordinatorState(offlinePendingIDs)
        }
    }

    private func applyFlushedOutboxItems(_ flushed: [(clientClipId: String, card: RewindCard)]) {
        let activeFlushed = flushed.filter {
            !deletedClipIDs.contains($0.clientClipId)
            && !deletedClipIDs.contains($0.card.id)
            && !archivedClipIDs.contains($0.clientClipId)
            && !archivedClipIDs.contains($0.card.id)
        }
        guard !activeFlushed.isEmpty else {
            reconcilePendingDeleteConfirmation()
            return
        }
        let flushedTargetIDs = Set(activeFlushed.map(\.card.id))
        for item in activeFlushed {
            if inFlightDeleteCreatedRemoteIDs[item.clientClipId] != nil {
                inFlightDeleteCreatedRemoteIDs[item.clientClipId]?.insert(item.card.id)
            }
            reconcileIDRemap(from: item.clientClipId, to: item.card.id)
            removeObsoleteLocalRecordID(item.clientClipId, replacedBy: item.card.id)
        }
        let previousCards = cards
        let pendingEntries = activeOutboxEntries()
        let flushedIDs = Set(activeFlushed.flatMap { [$0.clientClipId, $0.card.id] })
        let remappedOldIDs = Set(activeFlushed.compactMap { $0.clientClipId != $0.card.id ? $0.clientClipId : nil })
        let updated = cards.filter {
            !flushedIDs.contains($0.id)
            && !deletedClipIDs.contains($0.id)
            && !archivedClipIDs.contains($0.id)
        } + activeFlushed.map(\.card)
        cards = Self.mergeCards(cached: updated, pendingOutbox: pendingEntries)
        _ = try? hotCache.mergeSnapshot(
            cards,
            replacingCards: previousCards,
            removing: remappedOldIDs.union(deletedClipIDs).union(archivedClipIDs),
            preferIncomingOnConflict: true
        )
        try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale(removingSnippetIDs: remappedOldIDs.union(deletedClipIDs))
        if focusedCardID == nil {
            focusedCardID = cards.first?.id
        }
        reconcilePublishedCardActions()
        reconcileInspectedCardVisibility()
        if let currentInspected = inspectedCardID,
           flushedTargetIDs.contains(currentInspected),
           cachedCardDetails[currentInspected]?.isCompleteFromServer != true {
            reloadCardDetail(id: currentInspected)
        }
    }

    func syncPendingRemoteDeletesFromDisk() {
        deletedClipIDs.formUnion((try? pendingRemoteDeletes.load()) ?? [])
    }

    func canPublishLocalCards(matchingRevision revision: Int) -> Bool {
        revision == localCardsRevision
            && !isCapturingSelection
            && activeExternalCaptureCount == 0
    }

    private func canPublishRefresh(_ ticket: RefreshTicket) -> Bool {
        ticket.request == latestRefreshRequest
            && canPublishLocalCards(matchingRevision: ticket.localRevision)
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

    private func hostChannel(for host: ConversationHost) -> ConversationHostChannel {
        guard let channel = hostChannels[host] else {
            preconditionFailure("Missing host channel for \(host)")
        }
        return channel
    }

    private func activeConversation(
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

    public func requestDeleteCards(ids: [String], bypassConfirmation: Bool = false) async {
        guard let targets = prepareCardMutationTargets(ids: ids) else { return }
        if !bypassConfirmation {
            pendingDeleteConfirmation = PendingDeleteConfirmation(
                cardIDs: targets.map(\.id),
                allOfflinePending: targets.allSatisfy(\.isOfflinePending)
            )
            return
        }

        pendingDeleteConfirmation = nil
        isMutatingCards = true
        defer { isMutatingCards = false }

        let repository = placeRepository()
        var deletedCount = 0
        var failedCount = 0
        var lastError: (any Error)?

        for card in targets {
            inFlightDeleteCreatedRemoteIDs[card.id] = []
            do {
                _ = try await repository.deleteSnippet(id: card.id, isOfflinePending: card.isOfflinePending)
                var lateRemoteIDs = inFlightDeleteCreatedRemoteIDs.removeValue(forKey: card.id) ?? []
                let baseRemovedIDs: Set<String> = [card.id, canonicalSnippetID(for: card.id)]
                for entry in outbox.loadEntries() where baseRemovedIDs.contains(entry.clientClipId) {
                    if let remoteMemoID = entry.remoteMemoID {
                        lateRemoteIDs.insert(remoteMemoID)
                    }
                }
                let removedIDs = baseRemovedIDs.union(lateRemoteIDs)
                deletedClipIDs.formUnion(removedIDs)
                let localNotes = LocalNotesStore(fileURL: paths.localNotesFileURL)
                for removedID in removedIDs {
                    _ = try? outbox.removeEntry(clientClipId: removedID)
                    _ = try? hotCache.removeCard(id: removedID)
                    _ = try? localNotes.removeNotes(for: removedID)
                }
                try? LibraryCache(fileURL: paths.libraryCacheFileURL).markStale(removingSnippetIDs: removedIDs)
                removeCardsFromCoordinatorState(removedIDs)
                if !lateRemoteIDs.isEmpty {
                    if let baseURL = paths.resolveMemosBaseURL(environment: environment),
                       let token = KeychainTokenStore.resolveToken(environment: environment) {
                        for remoteID in lateRemoteIDs.sorted() {
                            await deleteMemoOrQueuePending(id: remoteID, baseURL: baseURL, token: token)
                        }
                    } else {
                        for remoteID in lateRemoteIDs.sorted() {
                            try? pendingRemoteDeletes.record(remoteID)
                        }
                    }
                }
                deletedCount += 1
            } catch RewindError.missingCredentials where !card.isOfflinePending {
                inFlightDeleteCreatedRemoteIDs.removeValue(forKey: card.id)
                failedCount += 1
            } catch {
                inFlightDeleteCreatedRemoteIDs.removeValue(forKey: card.id)
                lastError = error
                failedCount += 1
            }
        }

        if failedCount == 0 {
            setBanner(.deletedClips(count: deletedCount), isError: false)
        } else if deletedCount > 0 {
            setBanner(.partialDeleteClipsFailure(succeeded: deletedCount, failed: failedCount), isError: true)
        } else if let lastError {
            setErrorBanner(lastError)
        } else {
            setBanner(.deleteCardBlockedOfflineOrUnconfigured, isError: true)
        }
    }

    public func requestDeleteTargetCards(bypassConfirmation: Bool = false) async {
        await requestDeleteCards(ids: targetActionCardIDs, bypassConfirmation: bypassConfirmation)
    }

    public func confirmPendingDelete() async {
        guard let pending = pendingDeleteConfirmation else { return }
        await requestDeleteCards(ids: pending.cardIDs, bypassConfirmation: true)
    }

    private func configuredArchiveRepository() -> SnippetRepository? {
        guard paths.resolveMemosBaseURL(environment: environment) != nil else { return nil }
        let repository = placeRepository()
        return repository.hasRemoteCredentials ? repository : nil
    }

    private func archiveRemoteCard(
        id: String, using repository: SnippetRepository, pendingCapture: OutboxEntry?
    ) async throws -> SnippetRecord {
        let targetID = canonicalSnippetID(for: id)
        let (archived, deliveredCapture) = try await repository.archiveSnippet(id: targetID, pendingCapture: pendingCapture)
        reconcileIDRemap(from: id, to: archived.id)
        archivedClipIDs.formUnion([id, archived.id])
        if let deliveredCapture { try? outbox.removeEntry(matching: deliveredCapture) }
        return archived
    }

    public func archiveCards(ids: [String]) async {
        guard let targets = prepareCardMutationTargets(ids: ids) else { return }
        pendingDeleteConfirmation = nil

        guard let repository = configuredArchiveRepository() else {
            setBanner(.archiveCardBlockedOfflineOrUnconfigured, isError: true)
            return
        }

        isMutatingCards = true
        defer { isMutatingCards = false }

        var archivedCount = 0
        var failedCount = 0
        var lastError: (any Error)?

        for card in targets {
            do {
                let pendingCapture = inFlightCaptureEntries[card.id] ?? (card.isOfflinePending && !card.rawContent.isEmpty ? OutboxEntry(
                    clientClipId: card.id, memoContent: card.rawContent, commentContent: nil, createdAt: card.createdAt
                ) : nil)
                let archived = try await archiveRemoteCard(id: card.id, using: repository, pendingCapture: pendingCapture)
                let removedIDs: Set<String> = [card.id, archived.id]
                _ = try? hotCache.removeCard(id: card.id)
                storeArchivedSnippet(archived, matchingID: card.id)
                if archived.id != card.id {
                    _ = try? hotCache.removeCard(id: archived.id)
                    removeObsoleteLocalRecordID(card.id, replacedBy: archived.id)
                }
                removeCardsFromCoordinatorState(removedIDs)
                archivedCount += 1
            } catch {
                lastError = error
                failedCount += 1
            }
        }

        if failedCount == 0 {
            setBanner(.archivedClips(count: archivedCount), isError: false)
        } else if archivedCount > 0 {
            setBanner(.partialArchiveClipsFailure(succeeded: archivedCount, failed: failedCount), isError: true)
        } else if let lastError {
            setErrorBanner(lastError)
        }
    }

    public func archiveTargetCards() async {
        await archiveCards(ids: targetActionCardIDs)
    }

    public func markCardSynthesized(_ card: RewindCard) async {
        await archiveCards(ids: [card.id])
    }

    func prepareCardMutationTargets(ids: [String]) -> [RewindCard]? {
        guard !isMutatingCards else { return nil }
        let requested = Set(ids)
        var seen: Set<String> = []
        let targets = resolvableCardsForHandoff().filter { requested.contains($0.id) && seen.insert($0.id).inserted }
        guard !targets.isEmpty else {
            pendingDeleteConfirmation = nil
            return nil
        }
        if targets.contains(where: { lockedConversationCardIDs.contains($0.id) }) {
            pendingDeleteConfirmation = nil
            setBanner(.cardsLockedByActiveConversation, isError: true)
            return nil
        }
        return targets
    }

    func removeCardsFromCoordinatorState(_ removedIDs: Set<String>) {
        let previousFilteredIDs = filteredCards.map(\.id)
        checkedCardIDs.subtract(removedIDs)
        for removedID in removedIDs {
            cachedCardDetails.removeValue(forKey: removedID)
            if cardDetailStates[removedID] != nil {
                cardDetailStates.removeValue(forKey: removedID)
            }
        }
        if let currentInspected = inspectedCardID, removedIDs.contains(currentInspected) {
            closeCardPreview()
        }
        let updateRecords: ([SnippetRecord]) -> [SnippetRecord] = { records in
            records.compactMap { record in
                if self.deletedClipIDs.contains(record.id) {
                    return nil
                }
                if removedIDs.contains(record.id) && !self.archivedClipIDs.contains(record.id) {
                    return nil
                }
                return record
            }
        }
        mutateLibrarySnapshots { library in
            library = library.map(updateRecords)
        }
        updateLocalCards { $0.removeAll { removedIDs.contains($0.id) } }
        focusedCardID = nextFocusedCardID(afterRemoving: removedIDs, previousFilteredIDs: previousFilteredIDs)
        if let currentLibraryFocused = libraryFocusedClipID, removedIDs.contains(currentLibraryFocused) {
            let visibleIDs = libraryProjection.visibleItems.map(\.id)
            libraryFocusedClipID = visibleIDs.first(where: { !removedIDs.contains($0) }) ?? visibleIDs.first
        }
        reconcileCompareBenchClipIDs()
        reconcilePendingDeleteConfirmation()
        reconcileConversationDraftState()
    }

    private func nextFocusedCardID(
        afterRemoving removedIDs: Set<String>,
        previousFilteredIDs: [String]
    ) -> String? {
        guard let currentFocused = focusedCardID else { return nil }
        guard removedIDs.contains(currentFocused) else {
            return cards.contains(where: { $0.id == currentFocused }) ? currentFocused : filteredCards.first?.id
        }
        let currentFilteredSet = Set(filteredCards.map(\.id))
        if let oldIndex = previousFilteredIDs.firstIndex(of: currentFocused) {
            if let after = previousFilteredIDs[(oldIndex + 1)...].first(where: { !removedIDs.contains($0) && currentFilteredSet.contains($0) }) {
                return after
            }
            if let before = previousFilteredIDs[..<oldIndex].last(where: { !removedIDs.contains($0) && currentFilteredSet.contains($0) }) {
                return before
            }
        }
        return filteredCards.first?.id
    }

    public var connectionSettings: ConnectionSettingsState {
        ConnectionSettingsState(paths: paths, environment: environment)
    }

    public func saveCredentials(memosURL: String, token: String) throws {
        let settings = connectionSettings
        if !settings.isURLManaged {
            try paths.saveMemosURLString(memosURL)
        }
        if !settings.isTokenManaged && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try KeychainTokenStore.saveToken(token, environment: environment)
            try? KeychainTokenStore.bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
            environment.removeValue(forKey: KeychainTokenStore.disableKeychainFallbackEnvironmentKey)
        }
        setBanner(.savedConnectionSettings, isError: false)
    }

    /// Saves the settings first, then probes the server only when both a URL and an access token exist.
    public func saveAndVerifyConnection(memosURL: String, token: String) async throws -> ConnectionCheckOutcome {
        try saveCredentials(memosURL: memosURL, token: token)
        guard let baseURL = paths.resolveMemosBaseURL(environment: environment) else {
            return .localOnly
        }
        guard let accessToken = KeychainTokenStore.resolveToken(environment: environment) else {
            return .missingToken
        }
        do {
            try await memosClient.verifyConnection(baseURL: baseURL, token: accessToken)
        } catch {
            return .failed((error as? RewindError) ?? .networkFailure(error.localizedDescription))
        }
        await refresh()
        return .verified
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

    public var inspectedCard: RewindCard? {
        guard let inspectedCardID else { return nil }
        return filteredCards.first(where: { $0.id == inspectedCardID })
            ?? hudVisibleCards.first(where: { $0.id == inspectedCardID })
    }

    public func cardDetailState(for id: String) -> CardDetailLoadState {
        cardDetailStates[id] ?? .idle
    }

    public func ensureHUDCardDetailLoaded(id: String) {
        if let cached = cachedCardDetails[id], cached.isCompleteFromServer {
            if case .loaded = cardDetailStates[id] {
                return
            }
            cardDetailStates[id] = .loaded(cached)
            return
        }
        switch cardDetailStates[id] {
        case .loading, .loaded:
            return
        case .none, .idle, .failed:
            reloadCardDetail(id: id)
        }
    }

    public func toggleCardPreview(id: String) {
        if inspectedCardID == id {
            closeCardPreview()
            return
        }
        guard hudVisibleCards.contains(where: { $0.id == id }) else { return }
        dismissConversationDraft()
        if isHUDSearching || hudSection == .hot || hudSection == .allHistory {
            focusedCardID = id
        } else {
            focusedRecordID = id
        }
        inspectedCardID = id
        if let cached = cachedCardDetails[id], cached.isCompleteFromServer {
            cancelActiveDetailTask()
            cardDetailStates[id] = .loaded(cached)
            return
        }
        reloadCardDetail(id: id)
    }

    public func toggleFocusedCardPreview() {
        if inspectedCardID != nil {
            closeCardPreview()
            return
        }
        guard let targetID = hudFocusedCard?.id else { return }
        toggleCardPreview(id: targetID)
    }

    private func prepareCardDetail(
        for id: String,
        repository: inout SnippetRepository?
    ) -> (repository: SnippetRepository, plan: SnippetRepository.CardDetailPlan)? {
        let matchedRecord = (libraryRecords ?? []).first(where: { $0.id == id })
        let isOfflinePending: Bool
        if let card = cards.first(where: { $0.id == id }) {
            isOfflinePending = card.isOfflinePending
        } else if let matchedRecord {
            isOfflinePending = matchedRecord.dataOrigin == .offlinePending
        } else {
            return nil
        }
        let repo = repository ?? {
            let created = placeRepository()
            repository = created
            return created
        }()
        let plan = repo.prepareCardDetail(
            id: id, isOfflinePending: isOfflinePending, inFlightEntry: inFlightCaptureEntries[id],
            recordContext: matchedRecord?.conversationContext, recordNotes: matchedRecord?.notes ?? [],
            existingCached: cachedCardDetails[id]
        )
        return (repo, plan)
    }

    private func isCardDetailVisible(_ id: String) -> Bool {
        inspectedCardID == id || hudFocusedCard?.id == id || libraryFocusedClipID == id
            || libraryProjection.inspectedItem?.id == id || libraryCompareBenchClipIDs.contains(id)
    }

    public func reloadCardDetail(id: String) {
        var repository: SnippetRepository?
        guard let prepared = prepareCardDetail(for: id, repository: &repository) else { return }
        cancelActiveDetailTask()

        let plan = prepared.plan
        guard plan.needsRemoteFetch else {
            cachedCardDetails[id] = plan.localDetail
            cardDetailStates[id] = .loaded(plan.localDetail)
            return
        }

        cardDetailStates[id] = .loading(partial: plan.partial)
        activeDetailTaskGeneration &+= 1
        let generation = activeDetailTaskGeneration
        activeDetailTask = Task { @MainActor [weak self] in
            do {
                let detail = try await prepared.repository.loadCardDetail(id: id, plan: plan)
                guard let self, !Task.isCancelled, self.activeDetailTaskGeneration == generation,
                      self.isCardDetailVisible(id) else { return }
                self.cachedCardDetails[id] = detail
                self.cardDetailStates[id] = .loaded(detail)
                self.activeDetailTask = nil
            } catch {
                guard let self, !Task.isCancelled, self.activeDetailTaskGeneration == generation,
                      self.isCardDetailVisible(id) else { return }
                let message = (error as? RewindError)?.localizedDescription(in: self.language) ?? error.localizedDescription
                self.cardDetailStates[id] = .failed(partial: plan.partial, message: message)
                self.activeDetailTask = nil
            }
        }
    }

    func preloadBenchCardDetails(ids: [String]) {
        let activeIDSet = Set(ids)
        for (existingID, task) in benchDetailTasks where !activeIDSet.contains(existingID) {
            task.cancel()
            benchDetailTasks.removeValue(forKey: existingID)
        }
        guard !ids.isEmpty else { return }
        var repository: SnippetRepository?

        for id in ids {
            if cachedCardDetails[id]?.isCompleteFromServer == true || benchDetailTasks[id] != nil { continue }
            guard let prepared = prepareCardDetail(for: id, repository: &repository) else { continue }
            guard prepared.plan.needsRemoteFetch else {
                cachedCardDetails[id] = prepared.plan.localDetail
                cardDetailStates[id] = .loaded(prepared.plan.localDetail)
                continue
            }
            benchDetailTasks[id] = Task { @MainActor [weak self] in
                defer { self?.benchDetailTasks.removeValue(forKey: id) }
                guard let detail = try? await prepared.repository.loadCardDetail(id: id, plan: prepared.plan),
                      let self, !Task.isCancelled, self.libraryCompareBenchClipIDs.contains(id) else { return }
                self.cachedCardDetails[id] = detail
                self.cardDetailStates[id] = .loaded(detail)
            }
        }
    }

    public func closeCardPreview() {
        cancelActiveDetailTask()
        if inspectedCardID != nil {
            inspectedCardID = nil
        }
    }

    public func dismissTransientHUDState() {
        cancelActiveDetailTask()
        if pendingDeleteConfirmation != nil {
            pendingDeleteConfirmation = nil
        }
        dismissConversationDraft()
        if inspectedCardID != nil {
            inspectedCardID = nil
        }
        placePicker = nil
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

    private func refreshUneditedConversationDraftIfNeeded() {
        guard let draft = conversationDraft, !draft.isEdited else { return }
        reconcileConversationDraftState()
    }

    private func cancelActiveDetailTask() {
        activeDetailTaskGeneration &+= 1
        activeDetailTask?.cancel()
        activeDetailTask = nil
        for (id, state) in cardDetailStates {
            if case .loading(let partial) = state {
                cardDetailStates[id] = partial.map { .loaded($0) } ?? .idle
            }
        }
    }

    private func reconcileInspectedCardVisibility() {
        guard let currentInspected = inspectedCardID else { return }
        if !hudVisibleCards.contains(where: { $0.id == currentInspected }) {
            closeCardPreview()
        }
    }

    private func pruneRemovedCardDetails() {
        var validIDs = Set(cards.map(\.id))
        validIDs.formUnion((libraryRecords ?? []).map(\.id))
        for key in Array(cachedCardDetails.keys) where !validIDs.contains(key) {
            cachedCardDetails.removeValue(forKey: key)
        }
        for key in Array(cardDetailStates.keys) where !validIDs.contains(key) {
            cardDetailStates.removeValue(forKey: key)
        }
    }

    private func invalidateAndReconcileCardDetailsAfterRefresh() {
        reconcileInspectedCardVisibility()
        reconcileCompareBenchClipIDs()
        pruneRemovedCardDetails()
        let preservedIDs = Set([inspectedCardID, libraryFocusedClipID].compactMap { $0 } + libraryCompareBenchClipIDs)
        guard !preservedIDs.isEmpty else {
            cachedCardDetails.removeAll()
            cardDetailStates.removeAll()
            return
        }
        for key in Array(cachedCardDetails.keys) where !preservedIDs.contains(key) {
            cachedCardDetails.removeValue(forKey: key)
        }
        for key in Array(cardDetailStates.keys) where !preservedIDs.contains(key) {
            cardDetailStates.removeValue(forKey: key)
        }
        if let currentInspected = inspectedCardID {
            reloadCardDetail(id: currentInspected)
        } else if let focused = libraryFocusedClipID {
            reloadCardDetail(id: focused)
        }
    }

    public var isAIAccessManagedByEnvironment: Bool {
        paths.isAIAccessManagedByEnvironment(environment: environment)
    }

    public var isMCPBinaryInstalled: Bool {
        _ = mcpBinaryStateRevision
        return FileManager.default.isExecutableFile(
            atPath: AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL).path
        )
    }

    public var mcpServiceStatusText: String {
        L10n.mcpServiceStatusSummary(
            isInstalled: isMCPBinaryInstalled,
            mode: aiAccessMode,
            in: language
        )
    }

    public func setAIAccessMode(_ mode: AIAccessMode) {
        guard !isAIAccessManagedByEnvironment else {
            aiAccessMode = paths.resolveAIAccessMode(environment: environment)
            setBanner(.aiAccessManagedByEnvironment, isError: false)
            return
        }
        do {
            try paths.saveAIAccessMode(mode)
            aiAccessMode = mode
            refreshUneditedConversationDraftIfNeeded()
            setBanner(.savedAIAccessMode(mode), isError: false)
        } catch {
            setErrorBanner(error)
        }
    }

    public func mcpClientConfigurationJSON() -> String {
        StoragePaths.standardMCPConfigurationJSON(
            executablePath: AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL).path
        )
    }

    public var isAntigravityPluginInstalled: Bool {
        _ = mcpBinaryStateRevision
        return AntigravityIntegration.hasInstalledArtifacts(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
    }

    public func refreshAntigravityDiagnostics() {
        if let provider = antigravityDiagnosticsProvider {
            antigravityDiagnostics = provider(environment)
        } else {
            antigravityDiagnostics = AntigravityIntegration.inspectRuntimeDiagnostics(environment: environment)
        }
    }

    public func refreshCLIPathStatus() {
        cliPathStatus = CLIPathInstaller.status(
            targetDir: cliPathTargetDirectory,
            allowedDataDirURL: paths.dataDirectoryURL,
            environment: environment
        )
        if !cliPathStatus.conflict {
            cliPathInstallFailure = nil
        }
    }

    @discardableResult
    public func installCLIOnPath(sourceBinary: URL? = nil) -> CLIPathInstallResult? {
        defer { mcpBinaryStateRevision &+= 1 }
        do {
            let resolvedSource: URL?
            if let sourceBinary {
                resolvedSource = sourceBinary
            } else {
                let stableBin = AntigravityIntegration.stableCLIBinaryURL(in: paths.dataDirectoryURL)
                if FileManager.default.isExecutableFile(atPath: stableBin.path) {
                    resolvedSource = stableBin
                } else {
                    let bundleURL = Bundle.main.bundleURL
                    let bundledCLI = bundleURL
                        .appendingPathComponent("Contents/Helpers", isDirectory: true)
                        .appendingPathComponent(CLIPathInstaller.commandName, isDirectory: false)
                    if bundleURL.pathExtension.lowercased() == "app",
                       FileManager.default.isExecutableFile(atPath: bundledCLI.path) {
                        try AntigravityIntegration.stageCLIBinary(
                            sourceCLIBinaryURL: bundledCLI,
                            in: paths.dataDirectoryURL
                        )
                        resolvedSource = stableBin
                    } else {
                        resolvedSource = nil
                    }
                }
            }
            let result = try CLIPathInstaller.install(
                targetDir: cliPathTargetDirectory,
                sourceBinary: resolvedSource,
                allowedDataDirURL: paths.dataDirectoryURL,
                environment: environment
            )
            cliPathInstallFailure = nil
            refreshCLIPathStatus()
            return result
        } catch let installError as CLIPathInstallError {
            cliPathStatus = CLIPathInstaller.status(
                targetDir: cliPathTargetDirectory,
                allowedDataDirURL: paths.dataDirectoryURL,
                environment: environment
            )
            cliPathInstallFailure = installError
            return nil
        } catch {
            cliPathStatus = CLIPathInstaller.status(
                targetDir: cliPathTargetDirectory,
                allowedDataDirURL: paths.dataDirectoryURL,
                environment: environment
            )
            cliPathInstallFailure = .ioError(error.localizedDescription)
            return nil
        }
    }

    public func refreshAllSettingsState() {
        aiAccessMode = paths.resolveAIAccessMode(environment: environment)
        refreshCLIPathStatus()
        refreshPluginStatus()
        refreshDSHPluginStatus()
        refreshAntigravityDiagnostics()
    }

    public func refreshDSHPluginStatus() {
        lastDSHPluginInstallFailureNotice = nil
        let reasons = DSHIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            dshHomeURL: paths.dshHomeDirectoryURL,
            dshBinaryURL: dshBinaryURLProvider()
        )
        if reasons.isEmpty {
            dshPluginStatusText = L10n.dshPluginInstalledSummary(in: language)
        } else {
            dshPluginStatusText = L10n.dshPluginNeedsRepairSummary(firstReason: reasons.first, in: language)
        }
    }

    public func recordDSHPluginInstallResult(success: Bool, detail: String? = nil) {
        if success {
            lastDSHPluginInstallFailureNotice = nil
            let reasons = DSHIntegration.repairReasons(
                dataDirectoryURL: paths.dataDirectoryURL,
                dshHomeURL: paths.dshHomeDirectoryURL,
                dshBinaryURL: dshBinaryURLProvider()
            )
            if reasons.isEmpty {
                dshPluginStatusText = L10n.dshPluginInstallRestartHint(in: language)
                setBanner(.dshPluginInstalled, isError: false)
            } else {
                dshPluginStatusText = L10n.dshPluginNeedsRepairSummary(firstReason: reasons.first, in: language)
                setBanner(.dshPluginNeedsRepair(reasons.first), isError: false)
            }
        } else {
            let notice: BannerNotice = .dshPluginInstallFailedMessage(detail ?? "")
            lastDSHPluginInstallFailureNotice = notice
            dshPluginStatusText = L10n.banner(notice, in: language)
            setBanner(notice, isError: true)
        }
    }

    public func recordDSHPluginInstallFailure(_ error: any Error) {
        let notice: BannerNotice
        if let rewindError = error as? RewindError {
            notice = .dshPluginInstallFailedRewind(rewindError)
        } else {
            notice = .dshPluginInstallFailedMessage(error.localizedDescription)
        }
        lastDSHPluginInstallFailureNotice = notice
        dshPluginStatusText = L10n.banner(notice, in: language)
        setBanner(notice, isError: true)
    }

    public func installOrRepairPlugin(
        sourceCLIBinaryURL: URL? = nil,
        sourceSidecarURL: URL? = nil,
        sourcePaneDirectoryURL: URL? = nil
    ) {
        defer { mcpBinaryStateRevision &+= 1 }
        do {
            try AntigravityIntegration.installOrRepair(
                dataDirectoryURL: paths.dataDirectoryURL,
                configDirectoryURL: paths.antigravityConfigDirectoryURL,
                sourceCLIBinaryURL: sourceCLIBinaryURL,
                sourceSidecarBinaryURL: sourceSidecarURL,
                sourcePaneDirectoryURL: sourcePaneDirectoryURL,
                language: language
            )
            lastPluginInstallFailureNotice = nil
            let reasons = AntigravityIntegration.repairReasons(
                dataDirectoryURL: paths.dataDirectoryURL,
                configDirectoryURL: paths.antigravityConfigDirectoryURL
            )
            if reasons.isEmpty {
                pluginStatusText = L10n.pluginInstalledSummary(in: language)
                setBanner(.pluginInstalled, isError: false)
            } else {
                pluginStatusText = L10n.pluginNeedsRepairSummary(firstReason: reasons.first, in: language)
                setBanner(.pluginNeedsRepair(reasons.first), isError: false)
            }
            refreshAntigravityDiagnostics()
            refreshCLIPathStatus()
        } catch {
            let notice: BannerNotice
            if let rewindError = error as? RewindError {
                notice = .pluginInstallFailedRewind(rewindError)
            } else {
                notice = .pluginInstallFailedMessage(error.localizedDescription)
            }
            lastPluginInstallFailureNotice = notice
            pluginStatusText = L10n.banner(notice, in: language)
            setBanner(notice, isError: true)
        }
    }

    public func uninstallAntigravityPlugin(purgeData: Bool = false) {
        defer { mcpBinaryStateRevision &+= 1 }
        do {
            try AntigravityIntegration.uninstall(
                dataDirectoryURL: paths.dataDirectoryURL,
                configDirectoryURL: paths.antigravityConfigDirectoryURL,
                purgeData: purgeData
            )
            lastPluginInstallFailureNotice = nil
            refreshPluginStatus()
            refreshAntigravityDiagnostics()
            setBanner(.pluginUninstalled, isError: false)
        } catch {
            let notice: BannerNotice
            if let rewindError = error as? RewindError {
                notice = .pluginUninstallFailedRewind(rewindError)
            } else {
                notice = .pluginUninstallFailedMessage(error.localizedDescription)
            }
            lastPluginInstallFailureNotice = notice
            pluginStatusText = L10n.banner(notice, in: language)
            setBanner(notice, isError: true)
        }
    }

    public func refreshPluginStatus() {
        mcpBinaryStateRevision &+= 1
        aiAccessMode = paths.resolveAIAccessMode(environment: environment)
        lastPluginInstallFailureNotice = nil
        let reasons = AntigravityIntegration.repairReasons(
            dataDirectoryURL: paths.dataDirectoryURL,
            configDirectoryURL: paths.antigravityConfigDirectoryURL
        )
        if reasons.isEmpty {
            pluginStatusText = L10n.pluginInstalledSummary(in: language)
        } else {
            pluginStatusText = L10n.pluginNeedsRepairSummary(firstReason: reasons.first, in: language)
        }
    }

    private func buildProvenance(
        from selection: CapturedSelection,
        includeContext: Bool
    ) async -> (platform: String, title: String, url: String?, context: CaptureContext?) {
        if let native = selection.nativeChat {
            let context = includeContext ? native.snapshot.flatMap {
                NativeConversationContext.resolve(
                    selectedText: native.renderedSelection ?? selection.text,
                    snapshot: $0,
                    sessionTitle: native.title,
                    backlink: native.backlink
                )
            } : nil
            return (native.host.rawValue, native.title, native.backlink?.absoluteString, context)
        }
        if selection.bundleIdentifier == CapturedSelection.antigravityBundleIdentifier {
            let windowTitle = selection.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = windowTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Antigravity"
            guard let conversationID = selection.antigravityConversationID else {
                return ("antigravity", title, nil, nil)
            }
            let context: CaptureContext? = if includeContext {
                await antigravityContext.resolve(
                    conversationID: conversationID,
                    selectedText: selection.text,
                    sessionTitle: title
                )
            } else {
                nil
            }
            return ("antigravity", title, conversationID.backlink, context)
        }
        if selection.bundleIdentifier == CapturedSelection.dshBundleIdentifier {
            let resolution = DSHCaptureContext.resolve(
                selectedText: selection.text,
                fallbackTitle: selection.windowTitle,
                dataDirectoryURL: paths.dataDirectoryURL,
                now: selection.capturedAt
            )
            let sourceURL = resolution.sessionID.map { "dsh-session://\($0)" }
            return ("dsh", resolution.sourceTitle, sourceURL, includeContext ? resolution.context : nil)
        }
        let browserPrefixes = [
            "com.apple.Safari",
            "com.google.Chrome",
            "company.thebrowser.Browser",
            "com.brave.Browser"
        ]
        if browserPrefixes.contains(where: { selection.bundleIdentifier.hasPrefix($0) }) {
            let platform = MemosWireFormat.inferWebPlatform(urlString: selection.documentURL, title: selection.windowTitle)
            let cleanTitle = Self.stripBrowserSuffix(selection.windowTitle) ?? selection.appName
            return (platform, cleanTitle, selection.documentURL, nil)
        }
        let title = selection.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ("macos", (title?.isEmpty == false) ? (title ?? selection.appName) : selection.appName, nil, nil)
    }

    private static func stripBrowserSuffix(_ raw: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        for suffix in [" - ChatGPT", " - Claude", " - Google Chrome", " - Brave", " — Mozilla Firefox"] {
            if title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return title.isEmpty ? nil : title
    }

    func mutateLibrarySnapshots(_ transform: (inout [SnippetRecord]?) -> Void) {
        libraryRevision += 1
        transform(&libraryRecords)
    }

    func canonicalSnippetID(for snippetID: String) -> String {
        var current = snippetID
        var visited: Set<String> = [current]
        while let next = remappedSnippetIDs[current], visited.insert(next).inserted {
            current = next
        }
        return current
    }

    // Visibility and generated prompt text depend on the published cards.
    // A flush must finish remapping the whole batch before filtering its IDs.
    func reconcilePublishedCardActions() {
        reconcilePendingDeleteConfirmation()
        if conversationDraft != nil || stashedEditedDraft != nil {
            reconcileConversationDraftState()
        }
    }

    @MainActor
    func reconcileIDRemap(from originalID: String, to newID: String) {
        let oldID = canonicalSnippetID(for: originalID)
        guard oldID != newID, canonicalSnippetID(for: newID) == newID else { return }
        remappedSnippetIDs[oldID] = newID
        if let tail = pendingPlacePatchTasks.removeValue(forKey: oldID), pendingPlacePatchTasks[newID] == nil {
            pendingPlacePatchTasks[newID] = tail
        }
        if checkedCardIDs.remove(oldID) != nil { checkedCardIDs.insert(newID) }
        if lockedConversationCardIDs.contains(oldID) { lockedConversationCardIDs.insert(newID) }
        if focusedCardID == oldID { focusedCardID = newID }
        if focusedRecordID == oldID { focusedRecordID = newID }
        if inspectedCardID == oldID { inspectedCardID = newID }
        if libraryFocusedClipID == oldID { libraryFocusedClipID = newID }

        if case .loading = cardDetailStates[oldID] { cancelActiveDetailTask() }
        benchDetailTasks.removeValue(forKey: oldID)?.cancel()
        if let cached = cachedCardDetails.removeValue(forKey: oldID) {
            cachedCardDetails[newID] = cached
        }
        if let state = cardDetailStates.removeValue(forKey: oldID) {
            cardDetailStates[newID] = state
        }

        func mapped(_ ids: [String]) -> [String] {
            var seen: Set<String> = []
            return ids.map { $0 == oldID ? newID : $0 }.filter { seen.insert($0).inserted }
        }
        if libraryCompareBenchClipIDs.contains(oldID) {
            let bench = mapped(libraryCompareBenchClipIDs)
            libraryCompareBenchClipIDs = bench.count >= 2 ? Array(bench.prefix(4)) : []
        }
        if let picker = placePicker, picker.targetIDs.contains(oldID) {
            placePicker = PlacePickerState(targetIDs: mapped(picker.targetIDs), query: picker.query)
        }
        if let pending = pendingDeleteConfirmation, pending.cardIDs.contains(oldID) {
            pendingDeleteConfirmation = PendingDeleteConfirmation(cardIDs: mapped(pending.cardIDs), allOfflinePending: false)
        }
        if let draft = conversationDraft { conversationDraft?.cardIDs = mapped(draft.cardIDs) }
        if let draft = stashedEditedDraft { stashedEditedDraft?.cardIDs = mapped(draft.cardIDs) }
        try? LocalNotesStore(fileURL: paths.localNotesFileURL).remapCardID(from: oldID, to: newID)
    }

    func updateLocalCards(_ change: (inout [RewindCard]) -> Void) {
        localCardsRevision += 1
        let previousCards = cards
        change(&cards)
        let currentIDs = Set(cards.map(\.id))
        let removedIDs = Set(previousCards.map(\.id))
            .subtracting(currentIDs)
            .union(deletedClipIDs)
            .union(archivedClipIDs)
        _ = try? hotCache.mergeSnapshot(
            cards,
            replacingCards: previousCards,
            removing: removedIDs,
            preferIncomingOnConflict: true
        )
    }

    static func mergeCards(cached: [RewindCard], pendingOutbox: [OutboxEntry]) -> [RewindCard] {
        var byID: [String: RewindCard] = [:]
        for card in cached {
            byID[card.id] = card
        }
        for entry in pendingOutbox where byID[entry.clientClipId] == nil {
            if let parsed = MemosWireFormat.parseMemo(
                id: entry.clientClipId,
                rawContent: entry.memoContent,
                createdAt: entry.createdAt,
                now: max(Date(), entry.createdAt),
                isOfflinePending: true
            ) {
                byID[parsed.id] = parsed
            }
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }

    func setBanner(_ notice: BannerNotice, isError: Bool) {
        activeBannerNotice = notice
        isUpdatingBannerFromNotice = true
        bannerMessage = L10n.banner(notice, in: language)
        isUpdatingBannerFromNotice = false
        isErrorBanner = isError
    }

    func setErrorBanner(_ error: any Error) {
        if let rewindError = error as? RewindError {
            setBanner(.rewindError(rewindError), isError: true)
        } else {
            setBanner(.custom(error.localizedDescription), isError: true)
        }
    }
}
