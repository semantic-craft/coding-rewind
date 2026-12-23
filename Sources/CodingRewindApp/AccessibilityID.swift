// SPDX-License-Identifier: MIT

import CodingRewindCore

package enum AXID {
    package enum PlaceChipNamespace: String, CaseIterable, Sendable {
        case hud = "hud.card.place"
        case libraryCard = "library.card.place"
        case libraryInspector = "library.inspector.place"

        package func chip(snippetID: String, tag: String, scopeID: String? = nil) -> String {
            if let scopeID {
                return "\(rawValue).\(scopeID).\(snippetID).\(tag)"
            }
            return "\(rawValue).\(snippetID).\(tag)"
        }

        package func remove(snippetID: String, tag: String, scopeID: String? = nil) -> String {
            if let scopeID {
                return "\(rawValue).\(scopeID).remove.\(snippetID).\(tag)"
            }
            return "\(rawValue).remove.\(snippetID).\(tag)"
        }
    }

    package enum MetadataEditor: String, CaseIterable, Sendable {
        case hudInspector = "hud.inspector.metadata"
        case libraryInspector = "library.inspector.metadata"

        package var container: String { rawValue }
        package var title: String { "\(rawValue).title" }
        package var session: String { "\(rawValue).session" }
        package var context: String { "\(rawValue).context" }
        package var keywords: String { "\(rawValue).keywords" }
        package var tags: String { "\(rawValue).tags" }
        package var error: String { "\(rawValue).error" }
        package var cancel: String { "\(rawValue).cancel" }
        package var save: String { "\(rawValue).save" }
        package var clearColor: String { "\(rawValue).color.clear" }
        package var clearRole: String { "\(rawValue).role.clear" }

        package func color(_ color: SnippetColor) -> String {
            "\(rawValue).color.\(color.rawValue)"
        }

        package func role(_ role: SnippetRole) -> String {
            "\(rawValue).role.\(role.rawValue)"
        }
    }

    package enum ProvenanceNamespace: CaseIterable, Sendable {
        case hudInspector
        case libraryInspector

        package var loading: String {
            switch self {
            case .hudInspector: return HUD.Inspector.loading
            case .libraryInspector: return Library.Inspector.loading
            }
        }

        package var retry: String {
            switch self {
            case .hudInspector: return HUD.Inspector.retry
            case .libraryInspector: return Library.Inspector.retry
            }
        }

        package var copySessionID: String {
            switch self {
            case .hudInspector: return HUD.Inspector.copySessionID
            case .libraryInspector: return Library.Inspector.provenanceCopySessionID
            }
        }

        package var toggleTurns: String {
            switch self {
            case .hudInspector: return HUD.Inspector.toggleTurns
            case .libraryInspector: return Library.Inspector.toggleTurns
            }
        }
    }

    package enum HUD {
        package static let root = "hud.root"
        package static let capture = "hud.capture"
        package static let refresh = "hud.refresh"
        package static let settings = "hud.settings"
        package static let close = "hud.close"
        package static let restartToUpdate = "hud.restartToUpdate"
        package static let bannerDismiss = "hud.banner.dismiss"
        package static let search = "hud.search"
        package static let searchClear = "hud.search.clear"
        package static let createPlace = "hud.place.create"
        package static let shortcutBar = "hud.shortcutBar"
        package static let handoffSkipArchive = "hud.handoff.skipArchive"
        package static let handoffClearUnconfirmed = "hud.handoff.clearUnconfirmed"
        package static let confirmDeleteBar = "hud.confirmDelete.bar"
        package static let confirmDeleteCancel = "hud.confirmDelete.cancel"
        package static let confirmDeleteConfirm = "hud.confirmDelete.confirm"
        package static let archiveOnLaunch = "hud.archiveOnLaunch"
        package static let archiveSelected = "hud.archiveSelected"
        package static let deleteSelected = "hud.deleteSelected"
        package static let conversationHost = "hud.conversationHost"
        package static let launch = "hud.launch"
        package static let placeBack = "hud.place.back"
        package static let emptySettings = "hud.empty.settings"
        package static let emptyClearFilters = "hud.empty.clearFilters"

        package static func section(_ section: HUDSection) -> String {
            switch section {
            case .allHistory: return "hud.section.allHistory"
            case .hot: return "hud.section.hot"
            case .unplaced: return "hud.section.unplaced"
            case .map, .place: return "hud.section.map"
            }
        }

        package static func scopePlace(_ tag: String) -> String {
            "hud.scope.place.\(tag)"
        }

        package static func filter(_ filter: StatusFilter) -> String {
            "hud.filter.\(filter.rawValue)"
        }

        package static func card(_ id: String) -> String {
            "hud.card.\(id)"
        }

        package static func cardPreview(_ id: String) -> String {
            "hud.card.preview.\(id)"
        }

        package static func cardSource(_ id: String) -> String {
            "hud.card.source.\(id)"
        }

        package static func cardArchive(_ id: String) -> String {
            "hud.card.archive.\(id)"
        }

        package static func cardDelete(_ id: String) -> String {
            "hud.card.delete.\(id)"
        }

        package static func record(_ id: String) -> String {
            "hud.record.\(id)"
        }

        package static func mapPlace(_ tag: String) -> String {
            "hud.map.place.\(tag)"
        }

        package static func mapColumn(_ kind: PlaceKind) -> String {
            "hud.map.column.\(kind.rawValue)"
        }

        package enum Inspector {
            package static let container = "hud.inspector"
            package static let editMetadata = "hud.inspector.editMetadata"
            package static let copyText = "hud.inspector.copyText"
            package static let exportOriginal = "hud.inspector.exportOriginal"
            package static let sourceAction = "hud.inspector.sourceAction"
            package static let wakeAntigravity = "hud.inspector.wakeAntigravity"
            package static let wakeDSH = "hud.inspector.wakeDSH"
            package static let close = "hud.inspector.close"
            package static let loading = "hud.inspector.loading"
            package static let retry = "hud.inspector.retry"
            package static let copySessionID = "hud.inspector.copySessionID"
            package static let toggleTurns = "hud.inspector.toggleTurns"
            package static let toggleNotes = "hud.inspector.toggleNotes"
        }

        package enum CreatePlace {
            package static let container = "hud.createPlace"
            package static let title = "hud.createPlace.title"
            package static let aliases = "hud.createPlace.aliases"
            package static let externalRef = "hud.createPlace.externalRef"
            package static let submit = "hud.createPlace.submit"
            package static let cancel = "hud.createPlace.cancel"
            package static let error = "hud.createPlace.error"
        }
    }

    package enum PlacePicker {
        package static let container = "hud.placePicker"
        package static let field = "hud.placePicker.field"
        package static let create = "hud.placePicker.create"
        package static let toggleOptions = "hud.placePicker.toggleOptions"
        package static let aliases = "hud.placePicker.aliases"
        package static let externalRef = "hud.placePicker.externalRef"
        package static let error = "hud.placePicker.error"

        package static func option(_ tag: String) -> String {
            "hud.placePicker.option.\(tag)"
        }
    }

    package enum Draft {
        package static let container = "hud.draft.container"
        package static let editor = "hud.draft.editor"
        package static let reset = "hud.draft.reset"
        package static let close = "hud.draft.close"
        package static let host = "hud.draft.host"
        package static let archiveOnLaunch = "hud.draft.archiveOnLaunch"
        package static let cancel = "hud.draft.cancel"
        package static let copyAndWake = "hud.draft.copyAndWake"
        package static let sendDirect = "hud.draft.sendDirect"

        package static func mode(_ mode: ConversationPromptMode) -> String {
            "hud.draft.mode.\(mode.rawValue)"
        }
    }

    package enum Library {
        package static let root = "library.root"
        package static let sidebar = "library.sidebar"
        package static let searchField = "library.search.field"
        package static let searchClear = "library.search.clear"
        package static let bannerDismiss = "library.banner.dismiss"
        package static let toolbarRefresh = "library.toolbar.refresh"
        package static let toolbarInspectorToggle = "library.toolbar.inspectorToggle"
        package static let deleteConfirm = "library.deleteConfirm"
        package static let deleteConfirmCancel = "library.deleteConfirm.cancel"
        package static let deleteConfirmConfirm = "library.deleteConfirm.confirm"
        package static let handoffDock = "library.handoffDock"
        package static let handoffDockClear = "library.handoffDock.clear"
        package static let handoffDockPlace = "library.handoffDock.place"
        package static let handoffDockCompare = "library.handoffDock.compare"
        package static let handoffDockLaunch = "library.handoffDock.launch"

        package static let scopeAll = "library.scope.all"
        package static let scopeUnplaced = "library.scope.unplaced"
        package static let scopeTensions = "library.scope.tensions"
        package static let scopeHot = "library.scope.hot"
        package static let scopeArchived = "library.scope.archived"

        package static let triageBanner = "library.triageBanner"
        package static let triageAcceptNext = "library.triage.acceptNext"
        package static let triageOpenPicker = "library.triage.openPicker"
        package static let tensionsBanner = "library.tensionsBanner"

        package static let sessionTimeline = "library.sessionTimeline"

        package static let readingStrip = "library.readingStrip"
        package static let readingStripExpandAll = "library.readingStrip.expandAll"
        package static let readingStripCollapseAll = "library.readingStrip.collapseAll"

        package static func layout(_ mode: LibraryLayoutMode) -> String {
            "library.layout.\(mode.rawValue)"
        }

        package static func scope(_ scope: LibraryScope) -> String {
            switch scope {
            case .all: return scopeAll
            case .unplacedInbox: return scopeUnplaced
            case .tensions: return scopeTensions
            case .hot72Hours: return scopeHot
            case .archived: return scopeArchived
            case .source(let kind): return scopeSource(kind)
            case .place(let ref): return scopePlace(ref.tag)
            }
        }

        package static func scopeSource(_ kind: CaptureSourceKind) -> String {
            "library.scope.source.\(kind.rawValue)"
        }

        package static func scopePlace(_ tag: String) -> String {
            "library.scope.place.\(tag)"
        }

        package static func triageSuggest(_ index: Int) -> String {
            "library.triage.suggest.\(index)"
        }

        package static func tensionFocus(_ id: String) -> String {
            "library.tension.focus.\(id)"
        }

        package static func tensionCompare(_ id: String) -> String {
            "library.tension.compare.\(id)"
        }

        package static func tensionArchive(_ id: String) -> String {
            "library.tension.archive.\(id)"
        }

        package static func tensionChat(_ id: String) -> String {
            "library.tension.chat.\(id)"
        }

        package static func card(_ id: String) -> String {
            "library.card.\(id)"
        }

        package static func cardCheck(_ id: String) -> String {
            "library.card.check.\(id)"
        }

        package static func cardRole(_ id: String) -> String {
            "library.card.role.\(id)"
        }

        package static func cardSuggest(_ id: String, tag: String) -> String {
            "library.card.suggest.\(id).\(tag)"
        }

        package static func cardChoosePlace(_ id: String) -> String {
            "library.card.choosePlace.\(id)"
        }

        package static func cardArchive(_ id: String) -> String {
            "library.card.archive.\(id)"
        }

        package static func sessionRow(_ keyRawValue: String) -> String {
            "library.session.row.\(keyRawValue)"
        }

        package static func sessionCheck(_ id: String) -> String {
            "library.session.check.\(id)"
        }

        package static func sessionCard(_ id: String) -> String {
            "library.session.card.\(id)"
        }

        package static func readingStripTension(_ id: String) -> String {
            "library.readingStrip.tension.\(id)"
        }

        package static func readingStripTensionCompare(_ id: String) -> String {
            "library.readingStrip.tension.compare.\(id)"
        }

        package static func readingStripTensionArchive(_ id: String) -> String {
            "library.readingStrip.tension.archive.\(id)"
        }

        package static func readingStripTensionChat(_ id: String) -> String {
            "library.readingStrip.tension.chat.\(id)"
        }

        private static func readingStripPrefix(scopeID: String?) -> String {
            if let scopeID {
                return "library.readingStrip.\(scopeID)"
            }
            return "library.readingStrip"
        }

        package static func readingStripRow(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).row.\(id)"
        }

        package static func readingStripCheck(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).check.\(id)"
        }

        package static func readingStripRole(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).role.\(id)"
        }

        package static func readingStripToggle(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).toggle.\(id)"
        }

        package static func readingStripExpanded(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).expanded.\(id)"
        }

        package static func readingStripFocus(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).focus.\(id)"
        }

        package static func readingStripCompare(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).compare.\(id)"
        }

        package static func readingStripCompareWithFocused(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).compareWithFocused.\(id)"
        }

        package static func readingStripSource(_ id: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).source.\(id)"
        }

        package static func readingStripLink(_ id: String, linkID: String, scopeID: String? = nil) -> String {
            "\(readingStripPrefix(scopeID: scopeID)).link.\(id).\(linkID)"
        }

        package enum CompareBench {
            package static let container = "library.compareBench"
            package static let handoff = "library.compareBench.handoff"
            package static let close = "library.compareBench.close"
            package static let tabSynthesis = "library.compareBench.tab.synthesis"
            package static let tabLinks = "library.compareBench.tab.links"
            package static let synthCreate = "library.compareBench.synth.create"
            package static let synthTitle = "library.compareBench.synth.title"
            package static let synthBody = "library.compareBench.synth.body"
            package static let linkSource = "library.compareBench.link.source"
            package static let linkKind = "library.compareBench.link.kind"
            package static let linkTarget = "library.compareBench.link.target"
            package static let linkRationale = "library.compareBench.link.rationale"
            package static let linkAdd = "library.compareBench.link.add"

            package static func column(_ id: String) -> String {
                "library.compareBench.column.\(id)"
            }

            package static func focus(_ id: String) -> String {
                "library.compareBench.focus.\(id)"
            }

            package static func source(_ id: String) -> String {
                "library.compareBench.source.\(id)"
            }

            package static func remove(_ id: String) -> String {
                "library.compareBench.remove.\(id)"
            }

            package static func linkRemove(id: String, isOutgoing: Bool) -> String {
                isOutgoing
                    ? "library.compareBench.link.remove.\(id)"
                    : "library.compareBench.link.in.remove.\(id)"
            }

            package static func synthRole(_ role: SnippetRole) -> String {
                "library.compareBench.synth.role.\(role.rawValue)"
            }

            package static func drawerLinkRemove(_ id: String) -> String {
                "library.compareBench.drawer.link.remove.\(id)"
            }
        }

        package enum Inspector {
            package static let container = "library.inspector"
            package static let editMetadata = "library.inspector.editMetadata"
            package static let rolePill = "library.inspector.rolePill"
            package static let colorPill = "library.inspector.colorPill"
            package static let choosePlace = "library.inspector.choosePlace"
            package static let exportOriginal = "library.inspector.exportOriginal"
            package static let sourceAction = "library.inspector.sourceAction"
            package static let wakeAntigravity = "library.inspector.wakeAntigravity"
            package static let wakeDSH = "library.inspector.wakeDSH"
            package static let copySessionID = "library.inspector.copySessionID"
            package static let loading = "library.inspector.loading"
            package static let retry = "library.inspector.retry"
            package static let provenanceCopySessionID = "library.inspector.provenance.copySessionID"
            package static let toggleTurns = "library.inspector.toggleTurns"
            package static let copyExcerpt = "library.inspector.copyExcerpt"
            package static let noteField = "library.inspector.noteField"
            package static let addNote = "library.inspector.addNote"
            package static let supersededBanner = "library.inspector.supersededBanner"
            package static let supersededView = "library.inspector.superseded.view"
            package static let supersededArchive = "library.inspector.superseded.archive"
            package static let knowledgeLinks = "library.inspector.knowledgeLinks"
            package static let linksStartChat = "library.inspector.linksStartChat"
            package static let mergeStartChat = "library.inspector.mergeStartChat"
            package static let archive = "library.inspector.archive"
            package static let delete = "library.inspector.delete"

            package static func linkFocus(_ id: String) -> String {
                "library.inspector.link.focus.\(id)"
            }

            package static func linkCompare(_ id: String) -> String {
                "library.inspector.link.compare.\(id)"
            }

            package static func linkRemove(_ id: String) -> String {
                "library.inspector.link.remove.\(id)"
            }

            package static func related(_ id: String) -> String {
                "library.inspector.related.\(id)"
            }
        }
    }

    package enum QuickCapture {
        package static let panel = "quickCapture.panel"
        package static let editor = "quickCapture.editor"
        package static let save = "quickCapture.save"
        package static let close = "quickCapture.close"
        package static let chooseFile = "quickCapture.chooseFile"
        package static let pasteImage = "quickCapture.pasteImage"
        package static let removeFile = "quickCapture.removeFile"
        package static let status = "quickCapture.status"
        package static let fileLabel = "quickCapture.fileLabel"
        package static let place = "quickCapture.place"
        package static let tags = "quickCapture.tags"
        package static let ai = "quickCapture.ai"
    }

    package enum Settings {
        package static let language = "settings.language"
        package static let openLoginItems = "settings.openLoginItems"
        package static let launchAtLogin = "settings.launchAtLogin"
        package static let dock = "settings.dock"
        package static let menuBarRecentClips = "settings.menuBar.recentClips"
        package static let openMenuBarSettings = "settings.openMenuBarSettings"
        package static let selectionPopup = "settings.selectionPopup"
        package static let deploymentGuide = "settings.deploymentGuide"
        package static let memosURL = "settings.memosURL"
        package static let openMemosConsole = "settings.openMemosConsole"
        package static let memosToken = "settings.memosToken"
        package static let saveConnection = "settings.saveConnection"
        package static let connectionSaveMessage = "settings.connection.saveMessage"
        package static let syncNow = "settings.syncNow"
        package static let banner = "settings.banner"
        package static let antigravityUninstall = "settings.antigravityUninstall"
        package static let antigravityInstallOrRepair = "settings.antigravityInstallOrRepair"
        package static let antigravityCopyLaunchCommand = "settings.antigravityCopyLaunchCommand"
        package static let antigravityRecheckDiagnostics = "settings.antigravityRecheckDiagnostics"
        package static let antigravityNodeStatus = "settings.antigravityNodeStatus"
        package static let antigravityCDPStatus = "settings.antigravityCDPStatus"
        package static let dshInstallOrRepair = "settings.dshInstallOrRepair"
        package static let recheckPermission = "settings.recheckPermission"
        package static let openSystemSettings = "settings.openSystemSettings"
        package static let resetAccessibility = "settings.resetAccessibility"
        package static let mcpInstallOrRepair = "settings.mcpInstallOrRepair"
        package static let copyMCPConfig = "settings.copyMCPConfig"
        package static let aiAccessMode = "settings.aiAccessMode"
        package static let aiAccessStatus = "settings.aiAccessStatus"
        package static let cliPathStatus = "settings.cliPathStatus"
        package static let cliPathInstall = "settings.cliPathInstall"
        package static let cliPathError = "settings.cliPathError"
        package static let aboutVersion = "settings.about.version"
        package static let aboutGitHub = "settings.about.github"
        package static let aboutReleases = "settings.about.releases"
        package static let restartToUpdate = "settings.restartToUpdate"
        package static let viewReleaseOnGitHub = "settings.viewReleaseOnGitHub"
        package static let checkForUpdates = "settings.checkForUpdates"
        package static let autoUpdate = "settings.autoUpdate"
        package static let capturePlace = "settings.capture.place"
        package static let captureTags = "settings.capture.tags"
        package static let captureContext = "settings.capture.context"
        package static let captureAI = "settings.capture.ai"
        package static let captureSave = "settings.capture.save"

        package static func navigation(_ page: SettingsPage) -> String {
            "settings.navigation.\(page.rawValue)"
        }

        package static func shortcutRecorder(_ action: ShortcutAction) -> String {
            "settings.shortcut.\(action.rawValue).recorder"
        }

        package static func shortcutRestoreDefault(_ action: ShortcutAction) -> String {
            "settings.shortcut.\(action.rawValue).restoreDefault"
        }

        package static func shortcutRetry(_ action: ShortcutAction) -> String {
            "settings.shortcut.\(action.rawValue).retry"
        }
    }

    package enum StatusTray {
        package static let panel = "tray.panel"
        package static let openLibrary = "tray.openLibrary"
        package static let more = "tray.more"
        package static let captureSelection = "tray.captureSelection"
        package static let quickCapture = "tray.quickCapture"
        package static let dropWell = "tray.dropWell"
        package static let toggleHUD = "tray.toggleHUD"
        package static let attention = "tray.attention"
        package static let pendingSync = "tray.pendingSync"
        package static let savingStatus = "tray.savingStatus"
        package static let retrySave = "tray.retrySave"
        package static let discardDrop = "tray.discardDrop"
        package static let retryStatus = "tray.retryStatus"

        package static func card(_ id: String) -> String {
            "tray.card.\(id)"
        }
    }

    package enum SelectionPopup {
        package static let stash = "selectionPopup.stash"
    }

    package enum SemanticValue {
        package static func hudSectionToken(_ section: HUDSection) -> String {
            switch section {
            case .allHistory: return "allHistory"
            case .hot: return "hot"
            case .unplaced: return "unplaced"
            case .map: return "map"
            case .place(let ref): return "place:\(ref.tag)"
            }
        }

        package static func libraryScopeToken(_ scope: LibraryScope) -> String {
            switch scope {
            case .all: return "all"
            case .unplacedInbox: return "unplaced"
            case .tensions: return "tensions"
            case .hot72Hours: return "hot"
            case .archived: return "archived"
            case .source(let kind): return "source.\(kind.rawValue)"
            case .place(let ref): return "place.\(ref.tag)"
            }
        }

        package static func hudRoot(
            section: HUDSection,
            filter: StatusFilter,
            selectedCount: Int,
            host: ConversationHost,
            cardCount: Int
        ) -> String {
            "section=\(hudSectionToken(section));filter=\(filter.rawValue);selected=\(selectedCount);host=\(host.rawValue);cards=\(cardCount)"
        }

        package static func hudLaunch(
            enabled: Bool,
            selectedCount: Int,
            host: ConversationHost
        ) -> String {
            "enabled=\(enabled);selected=\(selectedCount);host=\(host.rawValue)"
        }

        package static func libraryRoot(
            scope: LibraryScope,
            layout: LibraryLayoutMode,
            itemCount: Int,
            selectedCount: Int,
            compareCount: Int,
            tensionCount: Int,
            inspectorOpen: Bool
        ) -> String {
            let inspector = inspectorOpen ? "open" : "closed"
            return "scope=\(libraryScopeToken(scope));layout=\(layout.rawValue);items=\(itemCount);selected=\(selectedCount);compare=\(compareCount);tensions=\(tensionCount);inspector=\(inspector)"
        }

        package static func libraryHandoffDock(
            selectedCount: Int,
            compareEnabled: Bool
        ) -> String {
            "selected=\(selectedCount);compareEnabled=\(compareEnabled)"
        }

        package static func libraryCompareBench(
            itemCount: Int,
            tab: String
        ) -> String {
            "items=\(itemCount);tab=\(tab)"
        }

        package static func statusBar(pendingCount: Int, online: Bool) -> String {
            "pending=\(pendingCount);online=\(online)"
        }

        package static func statusTray(pendingCount: Int, cardCount: Int) -> String {
            "pending=\(pendingCount);cards=\(cardCount)"
        }

        package static func settingsAIAccessMode(mode: AIAccessMode, envManaged: Bool) -> String {
            "mode=\(mode.rawValue);envManaged=\(envManaged)"
        }

        package static func settingsCLIPathStatus(
            installed: Bool,
            onPath: Bool,
            conflict: Bool
        ) -> String {
            "installed=\(installed);onPath=\(onPath);conflict=\(conflict)"
        }

        package static func quickCapturePanel(hasOriginal: Bool, aiEnabled: Bool) -> String {
            "hasOriginal=\(hasOriginal);ai=\(aiEnabled)"
        }
    }

    package static let allStaticIdentifiers: [String] = [
        HUD.root,
        HUD.capture,
        HUD.refresh,
        HUD.settings,
        HUD.close,
        HUD.restartToUpdate,
        HUD.bannerDismiss,
        HUD.search,
        HUD.searchClear,
        HUD.createPlace,
        HUD.shortcutBar,
        HUD.handoffSkipArchive,
        HUD.handoffClearUnconfirmed,
        HUD.confirmDeleteBar,
        HUD.confirmDeleteCancel,
        HUD.confirmDeleteConfirm,
        HUD.archiveOnLaunch,
        HUD.archiveSelected,
        HUD.deleteSelected,
        HUD.conversationHost,
        HUD.launch,
        HUD.placeBack,
        HUD.emptySettings,
        HUD.emptyClearFilters,
        HUD.Inspector.container,
        HUD.Inspector.editMetadata,
        HUD.Inspector.copyText,
        HUD.Inspector.exportOriginal,
        HUD.Inspector.sourceAction,
        HUD.Inspector.wakeAntigravity,
        HUD.Inspector.wakeDSH,
        HUD.Inspector.close,
        HUD.Inspector.loading,
        HUD.Inspector.retry,
        HUD.Inspector.copySessionID,
        HUD.Inspector.toggleTurns,
        HUD.Inspector.toggleNotes,
        HUD.CreatePlace.container,
        HUD.CreatePlace.title,
        HUD.CreatePlace.aliases,
        HUD.CreatePlace.externalRef,
        HUD.CreatePlace.submit,
        HUD.CreatePlace.cancel,
        HUD.CreatePlace.error,
        PlacePicker.container,
        PlacePicker.field,
        PlacePicker.create,
        PlacePicker.toggleOptions,
        PlacePicker.aliases,
        PlacePicker.externalRef,
        PlacePicker.error,
        Draft.container,
        Draft.editor,
        Draft.reset,
        Draft.close,
        Draft.host,
        Draft.archiveOnLaunch,
        Draft.cancel,
        Draft.copyAndWake,
        Draft.sendDirect,
        Library.root,
        Library.sidebar,
        Library.searchField,
        Library.searchClear,
        Library.bannerDismiss,
        Library.toolbarRefresh,
        Library.toolbarInspectorToggle,
        Library.deleteConfirm,
        Library.deleteConfirmCancel,
        Library.deleteConfirmConfirm,
        Library.handoffDock,
        Library.handoffDockClear,
        Library.handoffDockPlace,
        Library.handoffDockCompare,
        Library.handoffDockLaunch,
        Library.scopeAll,
        Library.scopeUnplaced,
        Library.scopeTensions,
        Library.scopeHot,
        Library.scopeArchived,
        Library.triageBanner,
        Library.triageAcceptNext,
        Library.triageOpenPicker,
        Library.tensionsBanner,
        Library.sessionTimeline,
        Library.readingStrip,
        Library.readingStripExpandAll,
        Library.readingStripCollapseAll,
        Library.CompareBench.container,
        Library.CompareBench.handoff,
        Library.CompareBench.close,
        Library.CompareBench.tabSynthesis,
        Library.CompareBench.tabLinks,
        Library.CompareBench.synthCreate,
        Library.CompareBench.synthTitle,
        Library.CompareBench.synthBody,
        Library.CompareBench.linkSource,
        Library.CompareBench.linkKind,
        Library.CompareBench.linkTarget,
        Library.CompareBench.linkRationale,
        Library.CompareBench.linkAdd,
        Library.Inspector.container,
        Library.Inspector.editMetadata,
        Library.Inspector.rolePill,
        Library.Inspector.colorPill,
        Library.Inspector.choosePlace,
        Library.Inspector.exportOriginal,
        Library.Inspector.sourceAction,
        Library.Inspector.wakeAntigravity,
        Library.Inspector.wakeDSH,
        Library.Inspector.copySessionID,
        Library.Inspector.loading,
        Library.Inspector.retry,
        Library.Inspector.provenanceCopySessionID,
        Library.Inspector.toggleTurns,
        Library.Inspector.copyExcerpt,
        Library.Inspector.noteField,
        Library.Inspector.addNote,
        Library.Inspector.supersededBanner,
        Library.Inspector.supersededView,
        Library.Inspector.supersededArchive,
        Library.Inspector.knowledgeLinks,
        Library.Inspector.linksStartChat,
        Library.Inspector.mergeStartChat,
        Library.Inspector.archive,
        Library.Inspector.delete,
        QuickCapture.panel,
        QuickCapture.editor,
        QuickCapture.save,
        QuickCapture.close,
        QuickCapture.chooseFile,
        QuickCapture.pasteImage,
        QuickCapture.removeFile,
        QuickCapture.status,
        QuickCapture.fileLabel,
        QuickCapture.place,
        QuickCapture.tags,
        QuickCapture.ai,
        Settings.language,
        Settings.openLoginItems,
        Settings.launchAtLogin,
        Settings.dock,
        Settings.menuBarRecentClips,
        Settings.openMenuBarSettings,
        Settings.selectionPopup,
        Settings.selectionPopupScope,
        Settings.chatGPTWebBacklink,
        Settings.deploymentGuide,
        Settings.memosURL,
        Settings.openMemosConsole,
        Settings.memosToken,
        Settings.saveConnection,
        Settings.connectionSaveMessage,
        Settings.syncNow,
        Settings.banner,
        Settings.antigravityUninstall,
        Settings.antigravityInstallOrRepair,
        Settings.antigravityCopyLaunchCommand,
        Settings.antigravityRecheckDiagnostics,
        Settings.antigravityNodeStatus,
        Settings.antigravityCDPStatus,
        Settings.dshInstallOrRepair,
        Settings.recheckPermission,
        Settings.openSystemSettings,
        Settings.resetAccessibility,
        Settings.mcpInstallOrRepair,
        Settings.copyMCPConfig,
        Settings.aiAccessMode,
        Settings.aiAccessStatus,
        Settings.cliPathStatus,
        Settings.cliPathInstall,
        Settings.cliPathError,
        Settings.aboutVersion,
        Settings.aboutGitHub,
        Settings.aboutReleases,
        Settings.restartToUpdate,
        Settings.viewReleaseOnGitHub,
        Settings.checkForUpdates,
        Settings.autoUpdate,
        Settings.capturePlace,
        Settings.captureTags,
        Settings.captureContext,
        Settings.captureAI,
        Settings.captureSave,
        StatusTray.panel,
        StatusTray.openLibrary,
        StatusTray.more,
        StatusTray.captureSelection,
        StatusTray.quickCapture,
        StatusTray.dropWell,
        StatusTray.toggleHUD,
        StatusTray.attention,
        StatusTray.pendingSync,
        StatusTray.savingStatus,
        StatusTray.retrySave,
        StatusTray.discardDrop,
        StatusTray.retryStatus,
        SelectionPopup.stash,
        SelectionPopup.placeBadge,
        SelectionPopup.placePopover,
        SelectionPopup.placeSearch,
        SelectionPopup.placeAuto,
        SelectionPopup.placeCreate
    ] + MetadataEditor.allCases.map(\.container)
}
