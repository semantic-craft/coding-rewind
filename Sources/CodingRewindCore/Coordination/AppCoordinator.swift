// SPDX-License-Identifier: MIT

import Foundation
import Observation

@MainActor
@Observable
public final class AppCoordinator {
    struct ConversationHostChannel {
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
    public internal(set) var aiAccessMode: AIAccessMode
    public internal(set) var cliPathStatus: CLIPathInstallStatus
    public internal(set) var cliPathInstallFailure: CLIPathInstallError?
    public var cliPathTargetDirectory: URL? {
        didSet {
            refreshCLIPathStatus()
        }
    }
    var mcpBinaryStateRevision = 0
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
    public internal(set) var activeConversationHost: ConversationHost?
    public internal(set) var confirmedConversation: ConversationReference?
    public internal(set) var conversationDraft: ConversationDraft?
    @ObservationIgnored var stashedEditedDraft: ConversationDraft?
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
    public internal(set) var isLaunchingConversation = false
    public internal(set) var canEndUnconfirmedConversation = false
    public internal(set) var canEndUnarchivedConversation = false
    public internal(set) var pendingDeleteConfirmation: PendingDeleteConfirmation?
    public internal(set) var isMutatingCards = false
    public internal(set) var lockedConversationCardIDs: Set<String> = []
    var deletedClipIDs: Set<String> = [] {
        didSet { deletedIDsRevision &+= 1 }
    }
    @ObservationIgnored var deletedIDsRevision: UInt64 = 0
    var archivedClipIDs: Set<String> = [] {
        didSet { archivedClipIDsProjectionRevision &+= 1 }
    }
    var inFlightDeleteCreatedRemoteIDs: [String: Set<String>] = [:]
    var inFlightCaptureEntries: [String: OutboxEntry] = [:]
    let pendingRemoteDeletes: PendingRemoteDeleteStore
    let antigravityContext: AntigravityCaptureContext
    let capturePreferences: @MainActor () -> CapturePreferences
    let dshBinaryURLProvider: @Sendable () -> URL?
    let dshActionRunner: @Sendable (String) async -> Bool
    let antigravityActionRunner: @Sendable (AntigravityActionRequest) async -> AntigravityActionReceipt.State
    let antigravityDiagnosticsProvider: (@Sendable ([String: String]) -> AntigravityRuntimeDiagnostics)?
    public var capturer: any SelectionCapturing

    public internal(set) var isCapturingSelection = false
    private var activeExternalCaptureCount = 0
    private var latestRefreshRequest = 0
    @ObservationIgnored var localCardsRevision = 0
    public var markSynthesizedOnLaunch = false
    struct RefreshTicket {
        let request: Int
        let localRevision: Int
    }
    public internal(set) var cards: [RewindCard] = [] {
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
    @ObservationIgnored var hudCacheNeedsRemoteRefresh = false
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
    @ObservationIgnored package private(set) var libraryRecordsProjectionRevision: UInt64 = 0
    @ObservationIgnored var placesProjectionRevision: UInt64 = 0
    @ObservationIgnored var cardDetailsProjectionRevision: UInt64 = 0
    @ObservationIgnored var cardDetailStatesProjectionRevision: UInt64 = 0
    @ObservationIgnored var archivedClipIDsProjectionRevision: UInt64 = 0
    @ObservationIgnored var compareBenchProjectionRevision: UInt64 = 0
    @ObservationIgnored var cachedBase: (key: LibraryBaseKey, value: LibraryProjector.Corpus, details: [String: CardDetail])?
    @ObservationIgnored var cachedScope: (key: LibraryScopedKey, value: LibraryProjector.Scoped)?
    @ObservationIgnored package var libraryBaseProjectionComputeCount = 0
    @ObservationIgnored package var libraryScopedVersion = 0
    @ObservationIgnored var hudCache = HUDProjectionCache()
    @ObservationIgnored var cachedLibraryProjectionEntry: (key: LibraryProjectionCacheKey, projection: LibraryWorkspaceProjection)?
    @ObservationIgnored package var libraryProjectionComputeCount = 0
    let detailTasks = CardDetailTasks()
    @ObservationIgnored var backgroundOptimisticFlushTask: Task<Void, Never>?
    private var activeBannerNotice: BannerNotice?
    private var isUpdatingBannerFromNotice = false
    var lastPluginInstallFailureNotice: BannerNotice?
    var lastDSHPluginInstallFailureNotice: BannerNotice?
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
    @ObservationIgnored var isExportingOriginal = false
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

    func hostChannel(for host: ConversationHost) -> ConversationHostChannel {
        guard let channel = hostChannels[host] else {
            preconditionFailure("Missing host channel for \(host)")
        }
        return channel
    }

    // Re-check both the request order and local activity at publication time.
    func beginRefresh() -> RefreshTicket {
        latestRefreshRequest += 1
        return RefreshTicket(request: latestRefreshRequest, localRevision: localCardsRevision)
    }

    func beginExternalCapture() {
        activeExternalCaptureCount += 1
    }

    func finishExternalCapture() {
        localCardsRevision += 1
        activeExternalCaptureCount -= 1
    }

    func canPublishLocalCards(matchingRevision revision: Int) -> Bool {
        revision == localCardsRevision
            && !isCapturingSelection
            && activeExternalCaptureCount == 0
    }

    func canPublishRefresh(_ ticket: RefreshTicket) -> Bool {
        ticket.request == latestRefreshRequest
            && canPublishLocalCards(matchingRevision: ticket.localRevision)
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

    package func dismissBanner() {
        bannerMessage = nil
    }

    public func recordStartupWarning(_ message: String) {
        setBanner(.custom(message), isError: true)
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
